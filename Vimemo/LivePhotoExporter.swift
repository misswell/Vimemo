import AVFoundation
import Photos
import CoreImage
import ImageIO
import CoreLocation
import UniformTypeIdentifiers

struct ExportedMedia {
    let directory: URL
    let urls: [URL]
    let thumbnailURL: URL
    let format: OutputFormat
    let duration: Double
    var details: ExportDetails? = nil
}

actor LivePhotoExporter {
    func export(source: URL, project: VideoProject, clip: Clip, directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> ExportedMedia {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: directory) } }
        let settings = project.settings
        var clip = clip
        clip.normalize(sourceDuration: project.duration, speed: settings.speed, maxOutputDuration: settings.maxOutputDuration)
        let operation = UUID().uuidString
        var stage = "读取封面"
        DiagnosticLog.shared.record("export.begin", "op=\(operation) format=\(settings.format.rawValue) start=\(clip.start) end=\(clip.end) cover=\(clip.cover) speed=\(settings.speed) muted=\(settings.muted) rotation=\(settings.rotation) mirror=\(settings.mirrored) zoom=\(settings.effectiveCropZoom) crop=\(settings.cropX),\(settings.cropY)")
        let sourceBytes = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
        DiagnosticLog.shared.record("export.source", "op=\(operation) exists=\(FileManager.default.fileExists(atPath: source.path)) bytes=\(sourceBytes)")
        await DiagnosticLog.shared.asset(AVURLAsset(url: source), operation: operation)
        do {
            let thumbnail = directory.appendingPathComponent("cover.jpg")
            let identifier = UUID().uuidString
            // Cover photos live alongside the project's source, including in restored drafts.
            let photo = clip.coverPhotoFilename.map { source.deletingLastPathComponent().appendingPathComponent(URL(fileURLWithPath: $0).lastPathComponent) }
            let coverImage = try await MediaProcessor.cover(source: source, project: project, clip: clip, photo: photo, maxSize: CGSize(width: 4096, height: 4096))
            stage = "保存封面"
            try writeJPEG(coverImage, to: thumbnail, identifier: settings.format == .livePhoto ? identifier : nil, date: settings.preserveDate ? project.originalDate : nil, location: settings.preserveLocation ? project.locationISO6709 : nil)
            progress(0.05)
            if settings.format == .photo {
                completed = true
                DiagnosticLog.shared.record("export.completed", "op=\(operation) photo")
                progress(1)
                return ExportedMedia(directory: directory, urls: [thumbnail], thumbnailURL: thumbnail, format: .photo, duration: 0,
                                     details: ExportDetails(width: coverImage.width, height: coverImage.height))
            }
            let duration = clip.duration / settings.speed
            let details: ExportDetails
            var urls: [URL]
            if settings.format == .gif {
                stage = "编码 GIF"
                let gif = directory.appendingPathComponent("animation.gif")
                DiagnosticLog.shared.record("export.stage", "op=\(operation) gif")
                try await writeGIF(source: source, clip: clip, settings: settings, url: gif, duration: duration, progress: progress)
                try Task.checkCancellation()
                // Read only the header and index. Do not decode the frames again.
                let options = [kCGImageSourceShouldCache: false] as CFDictionary
                guard let result = CGImageSourceCreateWithURL(gif as CFURL, options),
                      CGImageSourceGetCount(result) == settings.effectiveGIFFrameRate.frameCount(duration: duration),
                      let properties = CGImageSourceCopyPropertiesAtIndex(result, 0, options) as? [String: Any],
                      let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
                      let height = properties[kCGImagePropertyPixelHeight as String] as? Int else {
                    throw StudioError.message("GIF 帧数或尺寸校验失败，请重试。")
                }
                details = ExportDetails(width: width, height: height, targetFPS: settings.effectiveGIFFrameRate.rawValue,
                                        frameCount: CGImageSourceGetCount(result))
                urls = [gif]
            } else {
                let asset = AVURLAsset(url: source)
                stage = "准备视频轨道"
                DiagnosticLog.shared.record("export.stage", "op=\(operation) composition")
                let (composition, geometry) = try await MediaProcessor.composition(for: asset, clip: clip, settings: settings)
                let movie = directory.appendingPathComponent("motion.mov")
                stage = "转换视频"
                DiagnosticLog.shared.record("export.stage", "op=\(operation) movie")
                geometry.frameDuration = CMTime(value: 1, timescale: CMTimeScale(settings.effectiveVideoFrameRate.rawValue))
                details = try await writeMovie(composition: composition, geometry: geometry, url: movie, settings: settings, identifier: settings.format == .livePhoto ? identifier : nil, coverTime: (clip.cover - clip.start) / settings.speed, duration: duration, project: project, progress: progress)
                try Task.checkCancellation()
                urls = settings.format == .livePhoto ? [thumbnail, movie] : [movie]
            }
            completed = true
            DiagnosticLog.shared.record("export.completed", "op=\(operation)")
            progress(1)
            return ExportedMedia(directory: directory, urls: urls, thumbnailURL: thumbnail, format: settings.format, duration: duration, details: details)
        } catch is CancellationError {
            DiagnosticLog.shared.record("export.cancelled", "op=\(operation) stage=\(stage)")
            throw CancellationError()
        } catch {
            DiagnosticLog.shared.record("export.failed", "op=\(operation) stage=\(stage)", error: error)
            throw MediaStageError(stage: stage, underlying: error)
        }
    }

    private func writeJPEG(_ image: CGImage, to url: URL, identifier: String?, date: Date?, location: String?) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw StudioError.message("无法写入封面照片，请检查剩余空间。") }
        var properties: [String: Any] = [kCGImageDestinationLossyCompressionQuality as String: 0.96]
        if let identifier { properties[kCGImagePropertyMakerAppleDictionary as String] = ["17": identifier] }
        if let date {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
            properties[kCGImagePropertyExifDictionary as String] = [kCGImagePropertyExifDateTimeOriginal as String: formatter.string(from: date)]
        }
        if let location, let coordinate = Self.parseLocation(location)?.coordinate {
            properties[kCGImagePropertyGPSDictionary as String] = [
                kCGImagePropertyGPSLatitude as String: abs(coordinate.latitude),
                kCGImagePropertyGPSLatitudeRef as String: coordinate.latitude < 0 ? "S" : "N",
                kCGImagePropertyGPSLongitude as String: abs(coordinate.longitude),
                kCGImagePropertyGPSLongitudeRef as String: coordinate.longitude < 0 ? "W" : "E"
            ]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw StudioError.message("封面照片写入失败。") }
    }

    private func writeMovie(composition: AVAsset, geometry: AVVideoComposition, url: URL, settings: EditSettings, identifier: String?, coverTime: Double, duration: Double, project: VideoProject, progress: @escaping @Sendable (Double) -> Void) async throws -> ExportDetails {
        let fps = settings.effectiveVideoFrameRate.rawValue
        let reader = try AVAssetReader(asset: composition)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let tracks = try await composition.loadTracks(withMediaType: .video)
        let videoOutput = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        videoOutput.videoComposition = geometry
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw StudioError.message("无法解码这个视频。") }
        reader.add(videoOutput)
        let size = geometry.renderSize
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: max(2_000_000, Int(size.width * size.height * 5)), AVVideoExpectedSourceFrameRateKey: fps, AVVideoMaxKeyFrameIntervalKey: fps]
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height), kCVPixelBufferIOSurfacePropertiesKey as String: [:]])
        guard writer.canAdd(videoInput) else { throw StudioError.message("无法编码这个视频。") }
        writer.add(videoInput)

        var audioOutput: AVAssetReaderAudioMixOutput?
        var audioInput: AVAssetWriterInput?
        let audioTracks = try await composition.loadTracks(withMediaType: .audio)
        if !audioTracks.isEmpty {
            let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128000])
            guard reader.canAdd(output), writer.canAdd(input) else { throw StudioError.message("这个视频的音频无法转换，请尝试开启静音。") }
            reader.add(output)
            writer.add(input)
            audioOutput = output
            audioInput = input
        }
        var metadata: [AVMetadataItem] = []
        if let identifier {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = "com.apple.quicktime.content.identifier" as NSString
            item.value = identifier as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            metadata.append(item)
        }
        if settings.preserveDate, let date = project.originalDate {
            let item = AVMutableMetadataItem()
            item.identifier = .quickTimeMetadataCreationDate
            item.value = ISO8601DateFormatter().string(from: date) as NSString
            metadata.append(item)
        }
        if settings.preserveLocation, let location = project.locationISO6709 {
            let item = AVMutableMetadataItem()
            item.identifier = .quickTimeMetadataLocationISO6709
            item.value = location as NSString
            metadata.append(item)
        }
        writer.metadata = metadata
        var metadataInput: AVAssetWriterInput?
        var metadataAdaptor: AVAssetWriterInputMetadataAdaptor?
        if identifier != nil {
            var description: CMFormatDescription?
            let specification: [String: Any] = [kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/com.apple.quicktime.still-image-time", kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_SInt8]
            let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed, metadataSpecifications: [specification] as CFArray, formatDescriptionOut: &description)
            guard status == noErr, let description else { throw StudioError.message("无法创建实况照片标记。") }
            let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: description)
            guard writer.canAdd(input) else { throw StudioError.message("无法写入实况照片标记。") }
            writer.add(input)
            metadataInput = input
            metadataAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
        }
        var success = false
        var frameCount = 0
        var phase = "start"
        defer {
            if !success {
                DiagnosticLog.shared.record("movie.failed", "phase=\(phase) frames=\(frameCount) reader=\(reader.status.rawValue) writer=\(writer.status.rawValue)", error: reader.error ?? writer.error)
                if reader.status == .reading { reader.cancelReading() }
                if writer.status == .writing { writer.cancelWriting() }
            }
        }
        guard writer.startWriting(), reader.startReading() else { throw writer.error ?? reader.error ?? StudioError.message("转换无法开始。") }
        DiagnosticLog.shared.record("movie.started", "size=\(size.width)x\(size.height) duration=\(duration)")
        writer.startSession(atSourceTime: .zero)
        phase = "metadata"
        if let metadataAdaptor {
            let stillTime = AVMutableMetadataItem()
            stillTime.keySpace = .quickTimeMetadata
            stillTime.key = "com.apple.quicktime.still-image-time" as NSString
            stillTime.value = NSNumber(value: Int8(0))
            stillTime.dataType = kCMMetadataBaseDataType_SInt8 as String
            let time = CMTime(seconds: min(max(0, coverTime), max(0, duration - 1.0 / 30)), preferredTimescale: 600)
            let group = AVTimedMetadataGroup(items: [stillTime], timeRange: CMTimeRange(start: time, duration: CMTime(value: 1, timescale: 30)))
            guard metadataAdaptor.append(group) else { throw writer.error ?? StudioError.message("实况照片标记写入失败。") }
            metadataInput?.markAsFinished()
        }
        // AVFoundation can skip identical composition frames when upsampling.
        // Schedule MOV samples on an explicit clock, retaining only one rendered
        // buffer and one lookahead. Live Photo keeps the original paired timing.
        let fixedRate = settings.format == .video
        let endTime = CMTime(seconds: duration, preferredTimescale: 600)
        var pending = videoOutput.copyNextSampleBuffer()
        var rendered: CVPixelBuffer?
        var videoDone = false, audioDone = audioInput == nil
        phase = "samples"
        var lastProgress = Date()
        // Drain both streams together so neither encoder can deadlock waiting for the other.
        while !videoDone || !audioDone {
            try Task.checkCancellation()
            if writer.status == .failed { throw writer.error ?? StudioError.message("视频编码失败。") }
            if reader.status == .failed { throw reader.error ?? StudioError.message("视频读取失败。") }
            if Date().timeIntervalSince(lastProgress) > 30 {
                DiagnosticLog.shared.record("movie.stalled", "frames=\(frameCount) reader=\(reader.status.rawValue) writer=\(writer.status.rawValue)")
                throw StudioError.message("视频转换等待超时，请重试并导出诊断日志。")
            }
            var madeProgress = false
            if !videoDone, videoInput.isReadyForMoreMediaData {
                let tick = CMTime(value: CMTimeValue(frameCount), timescale: CMTimeScale(fps))
                if fixedRate ? tick < endTime : pending != nil {
                    let time = fixedRate ? tick : pending.map { CMSampleBufferGetPresentationTimeStamp($0) } ?? tick
                    var sourceBuffer: CVPixelBuffer?
                    while let sample = pending {
                        if fixedRate, (rendered != nil || sourceBuffer != nil),
                           CMSampleBufferGetPresentationTimeStamp(sample) > tick { break }
                        if let image = CMSampleBufferGetImageBuffer(sample) { sourceBuffer = image }
                        pending = videoOutput.copyNextSampleBuffer()
                        if !fixedRate { break }
                    }
                    if let sourceBuffer {
                        guard let pool = adaptor.pixelBufferPool else { throw StudioError.message("无法分配视频缓存。") }
                        var next: CVPixelBuffer?
                        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &next) == kCVReturnSuccess, let next else { throw StudioError.message("可用内存不足，请降低导出尺寸。") }
                        let image = MediaProcessor.filtered(CIImage(cvPixelBuffer: sourceBuffer), settings: settings)
                        MediaProcessor.context.render(image, to: next, bounds: CGRect(origin: .zero, size: size), colorSpace: MediaProcessor.videoColorSpace)
                        rendered = next
                    }
                    guard let buffer = rendered else { throw reader.error ?? StudioError.message("无法读取视频画面。") }
                    guard adaptor.append(buffer, withPresentationTime: time) else { throw writer.error ?? StudioError.message("视频帧写入失败。") }
                    frameCount += 1
                    if frameCount == 1 { DiagnosticLog.shared.record("movie.first-frame", "time=\(time.seconds)") }
                    progress(0.05 + 0.8 * min(1, time.seconds / duration))
                } else { videoDone = true; videoInput.markAsFinished() }
                madeProgress = true
            }
            if !audioDone, let audioInput, let audioOutput, audioInput.isReadyForMoreMediaData {
                if let sample = audioOutput.copyNextSampleBuffer() {
                    guard audioInput.append(sample) else { throw writer.error ?? StudioError.message("音频写入失败。") }
                } else { audioDone = true; audioInput.markAsFinished() }
                madeProgress = true
            }
            if madeProgress { lastProgress = Date() }
            else { try await Task.sleep(for: .milliseconds(2)) }
        }
        guard reader.status != .failed else { throw reader.error ?? StudioError.message("视频读取失败。") }
        writer.endSession(atSourceTime: endTime)
        phase = "finish"
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? StudioError.message("视频保存失败。") }
        DiagnosticLog.shared.record("movie.completed", "frames=\(frameCount)")
        success = true
        return ExportDetails(width: Int(size.width), height: Int(size.height), targetFPS: fps, frameCount: frameCount)
    }

    private struct NativeGIFReadFailure: Error {
        let frameIndex: Int
        let underlying: Error
    }

    private func writeGIF(source: URL, clip: Clip, settings: EditSettings, url: URL, duration: Double, progress: @escaping @Sendable (Double) -> Void) async throws {
        let size = settings.effectiveGIFSize
        let frameRate = settings.effectiveGIFFrameRate
        let count = frameRate.frameCount(duration: duration)
        var gifSettings = settings
        gifSettings.muted = true
        let asset = AVURLAsset(url: source)
        let maxSize = CGSize(width: size.rawValue, height: size.rawValue)
        var layout: MediaProcessor.NativeFrameLayout?
        do {
            layout = try await MediaProcessor.nativeFrameLayout(asset: asset, settings: gifSettings, maxSize: maxSize)
        } catch {
            try Task.checkCancellation()
            DiagnosticLog.shared.record("gif.layout-fallback", error: error)
        }
        var completedFrames = 0
        if let layout {
            do {
                try await writeNativeGIF(asset: asset, clip: clip, settings: gifSettings, layout: layout, url: url, duration: duration, frameRate: frameRate, count: count, progress: progress)
                DiagnosticLog.shared.record("gif.completed", "frames=\(count) path=native")
                return
            } catch let failure as NativeGIFReadFailure {
                try Task.checkCancellation()
                completedFrames = failure.frameIndex
                DiagnosticLog.shared.record("gif.reader-fallback", "frame=\(failure.frameIndex)", error: failure.underlying)
                try? FileManager.default.removeItem(at: url)
            } catch is CancellationError {
                throw CancellationError()
            }
        }
        try Task.checkCancellation()
        try await writeComposedGIF(asset: asset, clip: clip, settings: gifSettings, targetSize: layout?.outputSize, maxDimension: size.rawValue, url: url, duration: duration, frameRate: frameRate, count: count, progress: progress, completedFrames: completedFrames)
        DiagnosticLog.shared.record("gif.completed", "frames=\(count) path=composition")
    }

    private func writeNativeGIF(asset: AVURLAsset, clip: Clip, settings: EditSettings, layout: MediaProcessor.NativeFrameLayout, url: URL, duration: Double, frameRate: GIFFrameRate, count: Int, progress: @escaping @Sendable (Double) -> Void) async throws {
        let fps = Double(frameRate.rawValue)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, count, nil) else { throw StudioError.message("无法创建 GIF 文件。") }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = false
        generator.maximumSize = layout.decodeSize
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for index in 0..<count {
            try Task.checkCancellation()
            let outputTime = Double(index) / fps
            let sourceTime = min(clip.end - 1.0 / 600, clip.start + outputTime * settings.speed)
            let decoded: CGImage
            do {
                decoded = try await MediaProcessor.decodedFrame(generator, at: CMTime(seconds: sourceTime, preferredTimescale: 600), trace: false)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                throw NativeGIFReadFailure(frameIndex: index, underlying: error)
            }
            try Task.checkCancellation()
            let frame = try autoreleasepool {
                try MediaProcessor.renderNativeFrame(decoded, settings: settings, outputSize: layout.outputSize, sourceTransform: layout.sourceTransform)
            }
            let delay = gifDelay(index: index, duration: duration, fps: fps)
            CGImageDestinationAddImage(destination, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary)
            progress(0.1 + 0.85 * Double(index + 1) / Double(count))
        }
        try Task.checkCancellation()
        guard CGImageDestinationFinalize(destination) else { throw StudioError.message("GIF 写入失败。") }
    }

    private func writeComposedGIF(asset: AVURLAsset, clip: Clip, settings: EditSettings, targetSize: CGSize?, maxDimension: Int, url: URL, duration: Double, frameRate: GIFFrameRate, count: Int, progress: @escaping @Sendable (Double) -> Void, completedFrames: Int) async throws {
        let fps = Double(frameRate.rawValue)
        let (composition, geometry) = try await MediaProcessor.composition(for: asset, clip: clip, settings: settings)
        geometry.frameDuration = CMTime(value: 1, timescale: CMTimeScale(frameRate.rawValue))
        let outputSize = targetSize ?? Self.scaledGIFSize(geometry.renderSize, maxDimension: maxDimension)
        let reader = try AVAssetReader(asset: composition)
        let tracks = try await composition.loadTracks(withMediaType: .video)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.videoComposition = geometry
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw StudioError.message("无法解码这个视频。") }
        reader.add(output)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, count, nil) else { throw StudioError.message("无法创建 GIF 文件。") }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        guard reader.startReading() else { throw reader.error ?? StudioError.message("无法解码这个视频。") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var pending = output.copyNextSampleBuffer()
        var currentBuffer: CVPixelBuffer?
        for index in 0..<count {
            try Task.checkCancellation()
            let targetTime = CMTime(seconds: Double(index) / fps, preferredTimescale: 600)
            while let sample = pending, CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), targetTime) <= 0 {
                if let buffer = CMSampleBufferGetImageBuffer(sample) { currentBuffer = buffer }
                pending = output.copyNextSampleBuffer()
            }
            if currentBuffer == nil {
                while let sample = pending {
                    pending = output.copyNextSampleBuffer()
                    if let buffer = CMSampleBufferGetImageBuffer(sample) {
                        currentBuffer = buffer
                        break
                    }
                }
            }
            if reader.status == .failed { throw reader.error ?? StudioError.message("视频读取失败。") }
            guard let buffer = currentBuffer else { throw reader.error ?? StudioError.message("无法读取 GIF 帧。") }
            let frame = try autoreleasepool {
                var image = MediaProcessor.filtered(CIImage(cvPixelBuffer: buffer), settings: settings)
                image = image.transformed(by: CGAffineTransform(scaleX: outputSize.width / geometry.renderSize.width, y: outputSize.height / geometry.renderSize.height))
                let bounds = CGRect(origin: .zero, size: outputSize)
                image = image.cropped(to: bounds)
                guard let rendered = MediaProcessor.context.createCGImage(image, from: bounds, format: .RGBA8, colorSpace: MediaProcessor.videoColorSpace) else {
                    throw StudioError.message("无法读取 GIF 帧。")
                }
                return rendered
            }
            let delay = gifDelay(index: index, duration: duration, fps: fps)
            CGImageDestinationAddImage(destination, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary)
            if index >= completedFrames { progress(0.1 + 0.85 * Double(index + 1) / Double(count)) }
        }
        try Task.checkCancellation()
        guard reader.status != .failed else { throw reader.error ?? StudioError.message("视频读取失败。") }
        guard CGImageDestinationFinalize(destination) else { throw StudioError.message("GIF 写入失败。") }
    }

    private func gifDelay(index: Int, duration: Double, fps: Double) -> Double {
        // GIF stores hundredths of a second. Round cumulative boundaries so
        // rates such as 12/24/30 fps retain the correct overall playback speed.
        let begin = (Double(index) / fps * 100).rounded()
        let end = (min(duration, Double(index + 1) / fps) * 100).rounded()
        return max(1, end - begin) / 100
    }

    nonisolated static func scaledGIFSize(_ renderSize: CGSize, maxDimension: Int) -> CGSize {
        let scale = min(1, CGFloat(maxDimension) / max(renderSize.width, renderSize.height))
        return CGSize(width: max(2, floor(renderSize.width * scale / 2) * 2), height: max(2, floor(renderSize.height * scale / 2) * 2))
    }

    func saveToPhotos(_ media: ExportedMedia, project: VideoProject) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw StudioError.message("无法保存到相册。请在「设置 → 实刻 → 照片」中允许添加照片，或使用「分享文件」。") }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            if project.settings.preserveDate, let date = project.originalDate { request.creationDate = date }
            if project.settings.preserveLocation, let location = project.locationISO6709 { request.location = Self.parseLocation(location) }
            if media.format == .livePhoto {
                request.addResource(with: .photo, fileURL: media.urls[0], options: nil)
                request.addResource(with: .pairedVideo, fileURL: media.urls[1], options: nil)
            } else {
                request.addResource(with: media.format == .video ? .video : .photo, fileURL: media.urls[0], options: nil)
            }
        }
    }

    nonisolated static func parseLocation(_ text: String) -> CLLocation? {
        guard let regex = try? NSRegularExpression(pattern: "^([+-][0-9]+(?:\\.[0-9]+)?)([+-][0-9]+(?:\\.[0-9]+)?)"),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let latRange = Range(match.range(at: 1), in: text), let lonRange = Range(match.range(at: 2), in: text),
              let latitude = Double(text[latRange]), let longitude = Double(text[lonRange]),
              abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        return CLLocation(latitude: latitude, longitude: longitude)
    }
}
