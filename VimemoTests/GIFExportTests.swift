import XCTest
import AVFoundation
import CoreImage
import ImageIO
@testable import Vimemo

final class GIFExportTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("GIFTests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func export(size: GIFSize, fps: GIFFrameRate, duration: Double = 0.7, square: Bool = false, speed: Double = 1) async throws -> CGImageSource {
        try await exportOutput(clipDuration: duration) { settings in
            settings.format = .gif
            settings.gifSize = size
            settings.gifFrameRate = fps
            settings.speed = speed
            if square { settings.ratio = .square; settings.rotation = 1; settings.mirrored = true }
        }.1
    }

    private func exportOutput(
        source: URL? = nil,
        sourceDuration: Double = 6,
        clipStart: Double = 1,
        clipDuration: Double = 0.7,
        width: Double = 960,
        height: Double = 1280,
        frameRate: Double = 30,
        directory: URL? = nil,
        progress: @escaping @Sendable (Double) -> Void = { _ in },
        configure: (inout EditSettings) -> Void
    ) async throws -> (ExportedMedia, CGImageSource) {
        let sourceURL: URL
        if let source { sourceURL = source }
        else { sourceURL = try XCTUnwrap(Bundle(for: ProjectStore.self).url(forResource: "Demo", withExtension: "mov")) }
        let cover = clipStart + min(0.2, clipDuration / 2)
        var project = VideoProject(title: "GIF", filename: sourceURL.lastPathComponent, thumbnailFilename: "cover.jpg", duration: sourceDuration, width: width, height: height, frameRate: frameRate, clips: [Clip(start: clipStart, end: clipStart + clipDuration, cover: cover)])
        configure(&project.settings)
        let outputDirectory = directory ?? folder.appendingPathComponent(UUID().uuidString)
        let output = try await LivePhotoExporter().export(source: sourceURL, project: project, clip: project.clips[0], directory: outputDirectory, progress: progress)
        XCTAssertEqual(output.urls.map(\.pathExtension), ["gif"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.directory.appendingPathComponent("motion.mov").path))
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(output.urls[0] as CFURL, nil))
        let details = try XCTUnwrap(output.details)
        XCTAssertEqual(details.targetFPS, project.settings.effectiveGIFFrameRate.rawValue)
        XCTAssertEqual(details.frameCount, CGImageSourceGetCount(gif))
        let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, 0, nil))
        XCTAssertEqual(details.width, frame.width)
        XCTAssertEqual(details.height, frame.height)
        return (output, gif)
    }

    private final class ProgressProbe: @unchecked Sendable {
        private let lock = NSLock()
        private let directory: URL
        private var values: [Double] = []
        private var observedMovie = false

        init(directory: URL) { self.directory = directory }

        func record(_ value: Double) {
            lock.lock()
            defer { lock.unlock() }
            values.append(value)
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("motion.mov").path) {
                observedMovie = true
            }
        }

        var recorded: [Double] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }

        var sawMovie: Bool {
            lock.lock()
            defer { lock.unlock() }
            return observedMovie
        }
    }

    func testGIFExportSamplesDirectlyWithoutIntermediateMovie() async throws {
        let source = try XCTUnwrap(Bundle(for: GIFExportTests.self).url(forResource: "AudioFixture", withExtension: "mov"))
        let directory = folder.appendingPathComponent("DirectGIF")
        let probe = ProgressProbe(directory: directory)
        let (output, gif) = try await exportOutput(source: source, clipStart: 0.5, clipDuration: 1.2, directory: directory, progress: { probe.record($0) }) { settings in
            settings.format = .gif
            settings.gifSize = .small
            settings.gifFrameRate = .ten
            settings.speed = 2
            settings.muted = false
        }
        XCTAssertFalse(probe.sawMovie, "GIF must not create an intermediate movie")
        let names = try FileManager.default.contentsOfDirectory(atPath: output.directory.path)
        XCTAssertFalse(names.contains { $0.hasSuffix(".mov") })
        XCTAssertEqual(CGImageSourceGetCount(gif), 6)
        XCTAssertEqual(output.duration, 0.6, accuracy: 0.001)
        let values = probe.recorded
        XCTAssertEqual(try XCTUnwrap(values.last), 1, accuracy: 0.001)
        XCTAssertTrue(zip(values, values.dropFirst()).allSatisfy { $0.0 <= $0.1 })
    }

    func testCancellationDuringGIFEncodingRemovesPartialFiles() async throws {
        let directory = folder.appendingPathComponent("InterruptedGIF")
        let job = Task {
            try await exportOutput(directory: directory, progress: { value in
                if value > 0.1 && value < 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }) { settings in
                settings.format = .gif
                settings.gifSize = .small
                settings.gifFrameRate = .thirty
            }
        }
        do {
            _ = try await job.value
            XCTFail("Encoding continued after cancellation")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testGIFSamplesSharedTransformColorAndSpeedAdjustedTimes() async throws {
        let source = try await makeColorSource()
        var settings = EditSettings()
        settings.format = .gif
        settings.gifSize = .small
        settings.gifFrameRate = .ten
        settings.speed = 2
        settings.ratio = .square
        settings.rotation = 1
        settings.mirrored = true
        settings.look = .mono
        let (_, gif) = try await exportOutput(source: source, sourceDuration: 1.2, clipStart: 0.2, clipDuration: 0.8, width: 320, height: 240) { $0 = settings }
        XCTAssertEqual(CGImageSourceGetCount(gif), 4)
        let maxSize = CGSize(width: GIFSize.small.rawValue, height: GIFSize.small.rawValue)
        let expectedTimes = [0.2, 0.4, 0.6, 0.8]
        for index in expectedTimes.indices {
            let actual = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, index, nil))
            let expected = try await MediaProcessor.frame(url: source, time: expectedTimes[index], settings: settings, maxSize: maxSize)
            XCTAssertEqual(actual.width, expected.width)
            XCTAssertEqual(actual.height, expected.height)
            let distance = quadrantDistance(quadrantAverages(actual), quadrantAverages(expected))
            XCTAssertLessThan(distance, 18, "GIF frame \(index) must match the shared transform and color pipeline")
        }
        let second = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, 1, nil))
        let wrongTime = try await MediaProcessor.frame(url: source, time: 0.3, settings: settings, maxSize: maxSize)
        XCTAssertGreaterThan(quadrantDistance(quadrantAverages(second), quadrantAverages(wrongTime)), 35, "GIF sampling must apply clip start and speed to source time")
    }

    func testAllSizesPreserveAspectRatioAndDoNotEnlargeSource() async throws {
        for size in GIFSize.allCases {
            let gif = try await export(size: size, fps: .five)
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, 0, nil))
            XCTAssertEqual(frame.height, size.rawValue)
            XCTAssertEqual(Double(frame.width) / Double(frame.height), 0.75, accuracy: 0.005)
        }
        let square = try await export(size: .medium, fps: .ten, square: true)
        let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(square, 0, nil))
        XCTAssertEqual(frame.width, 480); XCTAssertEqual(frame.height, 480)
        let originalSquare = try await export(size: .extraLarge, fps: .five, square: true)
        let originalFrame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(originalSquare, 0, nil))
        XCTAssertEqual(originalFrame.width, 960)
        XCTAssertEqual(originalFrame.height, 960, "1280 preset must not enlarge a 960-pixel crop")
    }

    func testEveryFrameRateHasCorrectFrameCountLoopAndPlaybackDuration() async throws {
        for fps in GIFFrameRate.allCases {
            // Non-integral last frame, plus speed scaling; duration must not drift.
            let duration = 1.46 / 2
            let gif = try await export(size: .small, fps: fps, duration: 1.46, speed: 2)
            XCTAssertEqual(CGImageSourceGetCount(gif), Int(ceil(duration * Double(fps.rawValue))))
            let properties = try XCTUnwrap(CGImageSourceCopyProperties(gif, nil) as? [String: Any])
            let dictionary = try XCTUnwrap(properties[kCGImagePropertyGIFDictionary as String] as? [String: Any])
            XCTAssertEqual(dictionary[kCGImagePropertyGIFLoopCount as String] as? Int, 0)
            var playbackDuration = 0.0
            for index in 0..<CGImageSourceGetCount(gif) {
                let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [String: Any])
                let frame = try XCTUnwrap(properties[kCGImagePropertyGIFDictionary as String] as? [String: Any])
                let delay = try XCTUnwrap(frame[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double)
                XCTAssertGreaterThanOrEqual(delay, 0.01)
                playbackDuration += delay
            }
            XCTAssertEqual(playbackDuration, duration, accuracy: 0.011)
        }
    }

    func testShortestClipDoesNotRequestAFramePastTheEnd() async throws {
        let gif = try await export(size: .small, fps: .thirty, duration: 0.1)
        XCTAssertEqual(CGImageSourceGetCount(gif), 3)
    }

    func testOldDraftDefaultsAndNewSelectionsRoundTrip() throws {
        let oldData = try JSONEncoder().encode(EditSettings())
        var dictionary = try XCTUnwrap(JSONSerialization.jsonObject(with: oldData) as? [String: Any])
        dictionary.removeValue(forKey: "gifSize"); dictionary.removeValue(forKey: "gifFrameRate")
        let restored = try JSONDecoder().decode(EditSettings.self, from: JSONSerialization.data(withJSONObject: dictionary))
        XCTAssertNil(restored.videoFrameRate)
        XCTAssertEqual(restored.effectiveVideoFrameRate, .thirty)
        XCTAssertEqual(restored.effectiveGIFSize, .standard)
        XCTAssertEqual(restored.effectiveGIFFrameRate, .twelve)
        for size in GIFSize.allCases {
            for fps in GIFFrameRate.allCases {
                var settings = restored; settings.gifSize = size; settings.gifFrameRate = fps
                XCTAssertEqual(try JSONDecoder().decode(EditSettings.self, from: JSONEncoder().encode(settings)), settings)
            }
        }
    }

    private func makeColorSource() async throws -> URL {
        let width = 320, height = 240, fps = 30, frameCount = 36
        let url = folder.appendingPathComponent("color-source.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        guard writer.canAdd(input) else { throw StudioError.message("无法创建测试视频。") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? StudioError.message("无法创建测试视频。") }
        writer.startSession(atSourceTime: .zero)
        let patterns: [[(CGFloat, CGFloat, CGFloat)]] = [
            [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 1)],
            [(1, 1, 0), (0, 1, 1), (1, 0, 1), (0, 0, 0)],
            [(1, 1, 1), (0, 0, 0), (1, 0, 0), (0, 1, 1)]
        ]
        let halfWidth = CGFloat(width / 2), halfHeight = CGFloat(height / 2)
        let rects = [
            CGRect(x: 0, y: halfHeight, width: halfWidth, height: halfHeight),
            CGRect(x: halfWidth, y: halfHeight, width: halfWidth, height: halfHeight),
            CGRect(x: 0, y: 0, width: halfWidth, height: halfHeight),
            CGRect(x: halfWidth, y: 0, width: halfWidth, height: halfHeight)
        ]
        let images = try patterns.map { colors in
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            for (color, rect) in zip(colors, rects) {
                context.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
                context.fill(rect)
            }
            return CIImage(cgImage: try XCTUnwrap(context.makeImage()))
        }
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? StudioError.message("无法创建测试视频。") }
                try await Task.sleep(for: .milliseconds(2))
            }
            guard let pool = adaptor.pixelBufferPool else { throw StudioError.message("无法创建测试视频。") }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess, let buffer else { throw StudioError.message("无法创建测试视频。") }
            let segment = frame < 11 ? 0 : frame < 23 ? 1 : 2
            MediaProcessor.context.render(images[segment], to: buffer, bounds: bounds, colorSpace: MediaProcessor.videoColorSpace)
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))) else {
                throw writer.error ?? StudioError.message("无法创建测试视频。")
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? StudioError.message("无法创建测试视频。") }
        return url
    }

    private func quadrantAverages(_ image: CGImage) -> [[Double]] {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        var result: [[Double]] = []
        for y in 0..<2 {
            for x in 0..<2 {
                var pixel = [UInt8](repeating: 0, count: 4)
                let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.interpolationQuality = .none
                context.translateBy(x: -CGFloat(x) * width / 2, y: -CGFloat(y) * height / 2)
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                result.append(pixel.prefix(3).map(Double.init))
            }
        }
        return result
    }

    private func quadrantDistance(_ lhs: [[Double]], _ rhs: [[Double]]) -> Double {
        var total = 0.0, count = 0
        for (left, right) in zip(lhs, rhs) {
            for (a, b) in zip(left, right) {
                total += abs(a - b)
                count += 1
            }
        }
        return total / Double(max(1, count))
    }
}
