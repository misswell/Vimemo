import SwiftUI
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers
import CoreTransferable
import ImageIO
import os

struct ImportedMovie: Transferable {
    let url: URL
    let name: String
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let operation = UUID().uuidString
            let sourceBytes = (try? received.file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
            DiagnosticLog.shared.record("import.transfer-received", "op=\(operation) bytes=\(sourceBytes)")
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VimemoImports", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)
            do {
                try await LocalVideoCopy.copy(received.file, to: target)
                let bytes = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
                DiagnosticLog.shared.record("import.transfer-copied", "op=\(operation) bytes=\(bytes)")
            } catch {
                DiagnosticLog.shared.record("import.transfer-copy-failed", "op=\(operation)", error: error)
                try? FileManager.default.removeItem(at: target); throw error
            }
            return ImportedMovie(url: target, name: received.file.deletingPathExtension().lastPathComponent)
        }
    }
}

// Serialise large image decodes without blocking gestures or accumulating pixel buffers.
private actor CoverPhotoWriter {
    static let shared = CoverPhotoWriter()
    func write(_ data: Data, to destination: URL) throws {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 4096
              ] as CFDictionary) else {
            throw StudioError.message("无法读取这张照片，请选择另一张图片。")
        }
        try Task.checkCancellation()
        guard let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.95) else {
            throw StudioError.message("无法编码封面照片。")
        }
        try Task.checkCancellation()
        try jpeg.write(to: destination, options: .atomic)
    }
}

@MainActor final class ProjectStore: ObservableObject {
    @Published var projects: [VideoProject] = []
    @Published var exports: [ExportRecord] = []
    @Published var importing = false
    @Published var importMessage = ""
    @Published var importFraction: Double?
    @Published private(set) var retrySelections: [PhotosPickerItem] = []
    private var pickerRequest: PickerMovieRequest?
    private var importCancelled = false
    @Published var errorMessage: String?
    let root: URL
    @Published private(set) var savesDrafts: Bool
    private let defaults: UserDefaults
    private var savedProjects: [VideoProject] = []
    private var editingIDs: Set<UUID> = []
    private var exportInputs: [UUID: [VideoProject]] = [:]
    private var exportFolders: Set<URL> = []
    private var cleanupAllowed = true
    private var activeImports = 0
    private var saveTask: Task<Void, Never>?
    private var readFailure: String?
    private var lastWritten: Library?
    private struct Library: Codable, Equatable { var projects: [VideoProject]; var exports: [ExportRecord] }

    init(root: URL? = nil, defaults: UserDefaults = .standard,
         backupIndex: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) {
        var draftDefaults = defaults
        var defaultRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Vimemo", isDirectory: true)
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--test-library"), arguments.count > index + 1,
           let id = UUID(uuidString: arguments[index + 1]) {
            if root == nil { draftDefaults = UserDefaults(suiteName: "VimemoUITests.\(id.uuidString)") ?? defaults }
            defaultRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("VimemoUITests/\(id.uuidString)", isDirectory: true)
        }
        #endif
        self.defaults = draftDefaults
        savesDrafts = draftDefaults.object(forKey: "saveDrafts") as? Bool ?? true
        self.root = root ?? defaultRoot
        do {
            try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
            let index = self.root.appendingPathComponent("library.json")
            // A failed directory lookup must not be mistaken for an empty library.
            let names = try FileManager.default.contentsOfDirectory(atPath: self.root.path)
            if names.contains(index.lastPathComponent) {
                let saved = try JSONDecoder().decode(Library.self, from: Data(contentsOf: index))
                lastWritten = saved
                savedProjects = saved.projects
                projects = saved.projects
                exports = saved.exports
                if !savesDrafts { applySessionDuration() }
            }
            if names.contains(where: { $0.hasPrefix("library-recovery-") }) { cleanupAllowed = false }
            if cleanupAllowed { recoverExports(names) }
        } catch {
            cleanupAllowed = false
            let index = self.root.appendingPathComponent("library.json")
            let backup = self.root.appendingPathComponent("library-recovery-\(UUID().uuidString).json")
            let copied = (try? backupIndex(index, backup)) != nil
            let detail = copied ? "已保留恢复副本。" : "未能创建恢复副本。"
            readFailure = "草稿库读取失败：\(error.localizedDescription)。\(detail)已暂停写入和清理，请检查可用空间并重新打开应用。"
            errorMessage = readFailure
        }
        cleanTemporaryFiles()
        if root == nil { cleanImportStaging() }
    }

    func url(for filename: String) -> URL { root.appendingPathComponent(filename) }
    func setUnlimitedDuration(_ enabled: Bool) {
        defaults.set(enabled, forKey: "unlimitedDuration")
        applySessionDuration()
        persist()
    }

    private func applySessionDuration() {
        guard let enabled = defaults.object(forKey: "unlimitedDuration") as? Bool else { return }
        projects = projects.map { sessionProject($0, unlimited: enabled) }
    }

    private func sessionProject(_ saved: VideoProject, unlimited: Bool) -> VideoProject {
        var project = saved
        project.settings.unlimitedDuration = unlimited
        for index in project.clips.indices {
            project.clips[index].normalize(sourceDuration: project.duration, speed: project.settings.speed,
                                           maxOutputDuration: project.settings.maxOutputDuration)
        }
        return project
    }

    func importCoverPhoto(_ data: Data, project: VideoProject) async throws -> String {
        if let readFailure { throw StudioError.message(readFailure) }
        let filename = "Projects/\(project.id.uuidString)/cover-\(UUID().uuidString).jpg"
        let destination = url(for: filename)
        try await CoverPhotoWriter.shared.write(data, to: destination)
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: destination)
            throw CancellationError()
        }
        return filename
    }

    @discardableResult func persist() -> Bool {
        guard readFailure == nil else { errorMessage = readFailure; return false }
        let drafts = savesDrafts ? projects : savedProjects
        let snapshot = Library(projects: drafts, exports: exports)
        guard snapshot != lastWritten else { return true }
        do {
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: root.appendingPathComponent("library.json"), options: .atomic)
            lastWritten = snapshot
            savedProjects = drafts
            return true
        } catch {
            cleanupAllowed = false
            errorMessage = "草稿保存失败：\(error.localizedDescription)"
            return false
        }
    }

    func setSavesDrafts(_ enabled: Bool) {
        guard enabled != savesDrafts else { return }
        // Finish the saved snapshot before disabling automatic saving.
        if savesDrafts, !persist() { return }
        savesDrafts = enabled
        defaults.set(enabled, forKey: "saveDrafts")
        if enabled, persist() {
            for project in projects { setTemporaryBackup(project, temporary: false) }
        }
    }
    var savedDraftCount: Int { savedProjects.count }
    func storageUsage() async throws -> LibraryStorage.Usage {
        try await LibraryStorage.usage(root: root, savedProjects: savedProjects)
    }
    func beginEditing(_ id: UUID) { editingIDs.insert(id) }
    func endEditing(_ id: UUID) {
        endEditing(ids: [id])
    }
    func endEditing(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        editingIDs.subtract(ids)
        discardUnsavedChanges(ids: ids)
        cleanTemporaryFiles(projectIDs: ids)
    }
    func endWorkspaceSession() {
        discardUnsavedChanges(ids: Set(projects.map(\.id)).subtracting(editingIDs))
        cleanTemporaryFiles()
    }
    private func discardUnsavedChanges(ids: Set<UUID>) {
        saveTask?.cancel()
        guard !savesDrafts else { persist(); return }
        let saved = Dictionary(savedProjects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        projects = projects.compactMap { project in
            guard ids.contains(project.id) else { return project }
            guard let original = saved[project.id] else { return nil }
            guard let unlimited = defaults.object(forKey: "unlimitedDuration") as? Bool else { return original }
            return sessionProject(original, unlimited: unlimited)
        }
        persist()
    }
    func retainExportInputs(_ projects: [VideoProject]) -> UUID {
        let token = UUID(); exportInputs[token] = projects; return token
    }
    func releaseExportInputs(_ token: UUID) {
        exportInputs.removeValue(forKey: token)
        cleanTemporaryFiles()
    }
    func protectExportFolder(_ folder: URL) { exportFolders.insert(folder) }
    func releaseExportFolder(_ folder: URL) { exportFolders.remove(folder) }
    func cleanTemporaryFiles(projectIDs: Set<UUID>? = nil) {
        guard cleanupAllowed, !importing, activeImports == 0 else { return }
        LibraryStorage.clean(root: root, projects: savedProjects + projects + exportInputs.values.flatMap { $0 },
                             exports: exports, editingIDs: editingIDs, exportFolders: exportFolders, projectIDs: projectIDs)
    }
    private func cleanImportStaging() {
        guard !importing, activeImports == 0 else { return }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("VimemoImports", isDirectory: true)
        try? FileManager.default.removeItem(at: staging)
    }
    func clearTemporaryCache() {
        cleanTemporaryFiles()
        if !importing { cleanImportStaging() }
    }
    private func setTemporaryBackup(_ project: VideoProject, temporary: Bool) {
        var folder = url(for: project.filename).deletingLastPathComponent()
        var values = URLResourceValues(); values.isExcludedFromBackup = temporary
        try? folder.setResourceValues(values)
    }
    func updateExportSettings(_ selection: [VideoProject]) {
        let settings = Dictionary(selection.map { ($0.id, $0.settings) }, uniquingKeysWith: { _, latest in latest })
        var updated = projects
        for index in updated.indices {
            if let value = settings[updated[index].id] { updated[index].settings = value }
        }
        saveTask?.cancel()
        projects = updated
        persist()
    }

    func update(_ project: VideoProject) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        guard projects[index] != project else { return }
        projects[index] = project
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.persist()
        }
    }
    func delete(_ project: VideoProject) { _ = deleteProjects(ids: [project.id]) }
    func delete(_ export: ExportRecord) { _ = deleteExports(ids: [export.id]) }

    @discardableResult func deleteProjects(ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty else { return true }
        saveTask?.cancel()
        let previous = projects
        let saved = savedProjects
        projects.removeAll { ids.contains($0.id) }
        savedProjects.removeAll { ids.contains($0.id) }
        guard persist() else {
            projects = previous; savedProjects = saved
            return false
        }
        cleanTemporaryFiles()
        return true
    }

    @discardableResult func deleteExports(ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty else { return true }
        saveTask?.cancel()
        let previous = exports
        exports.removeAll { ids.contains($0.id) }
        guard persist() else { exports = previous; return false }
        // Use reference-aware cleanup so shared output folders and active exports survive.
        cleanTemporaryFiles()
        return true
    }

    #if DEBUG
    func prepareBatchDeletionFixture() async {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--batch-delete-fixture"), let index = args.firstIndex(of: "--test-library"),
              args.count > index + 1, UUID(uuidString: args[index + 1]) != nil,
              projects.isEmpty, exports.isEmpty,
              let source = Bundle.main.url(forResource: "Demo", withExtension: "mov"),
              let poster = Bundle.main.url(forResource: "DemoPoster", withExtension: "jpg") else { return }
        do {
            for number in 1...3 {
                var project = try await importVideo(source, title: "批量草稿 \(number)")
                project.title = "批量作品 \(number)"
                let folder = root.appendingPathComponent("Exports/\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let thumbnail = folder.appendingPathComponent("thumbnail.jpg")
                try FileManager.default.copyItem(at: poster, to: thumbnail)
                let format: OutputFormat = number == 2 ? .video : .photo
                let output = folder.appendingPathComponent(format == .video ? "output.mov" : "output.jpg")
                try FileManager.default.copyItem(at: format == .video ? source : poster, to: output)
                _ = try record(ExportedMedia(directory: folder, urls: [output], thumbnailURL: thumbnail,
                                         format: format, duration: 1), project: project, saved: false)
            }
        } catch { errorMessage = error.localizedDescription }
    }
    #endif

    func importSelections(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty, !importing else { return }
        importing = true
        importCancelled = false
        retrySelections = []
        defer { importing = false; importFraction = nil; pickerRequest = nil }
        var failures: [String] = []
        for (index, item) in items.enumerated() {
            if importCancelled || Task.isCancelled { break }
            importMessage = "正在获取视频 \(index + 1) / \(items.count)…"
            let operation = UUID().uuidString
            DiagnosticLog.shared.record("import.picker-load-begin", "op=\(operation) index=\(index + 1)")
            var stage = "从系统照片选择器获取视频"
            let request = PickerMovieRequest()
            pickerRequest = request
            let progressTask = Task { @MainActor in
                while !Task.isCancelled {
                    importFraction = request.fractionCompleted
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                }
            }
            defer { progressTask.cancel(); importFraction = nil; pickerRequest = nil }
            do {
                guard let movie = try await request.load(start: { completion in
                    item.loadTransferable(type: ImportedMovie.self, completionHandler: completion)
                }) else { throw StudioError.message("系统未能提供视频文件。若素材保存在 iCloud，请确认网络可用后重试。") }
                DiagnosticLog.shared.record("import.picker-load-completed", "op=\(operation)")
                defer { try? FileManager.default.removeItem(at: movie.url) }
                progressTask.cancel(); importFraction = nil; pickerRequest = nil
                try Task.checkCancellation()
                if importCancelled { throw CancellationError() }
                importMessage = "正在校验本地视频 \(index + 1) / \(items.count)…"
                stage = "导入本地视频"
                _ = try await importVideo(movie.url, title: movie.name.isEmpty ? nil : movie.name)
            } catch is CancellationError {
                DiagnosticLog.shared.record("import.picker-cancelled", "op=\(operation)")
                break
            } catch {
                DiagnosticLog.shared.record("import.picker-failed", "op=\(operation) stage=\(stage)", error: error)
                let message = error is MediaStageError ? error.localizedDescription : MediaStageError(stage: stage, underlying: error).localizedDescription
                failures.append("第 \(index + 1) 个视频：\(message)")
                retrySelections.append(item)
            }
        }
        if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
    }

    func cancelPickerImport() {
        guard let pickerRequest else { return }
        importCancelled = true
        pickerRequest.cancel()
    }
    func dismissPickerRetry() { retrySelections = [] }
    var canCancelPickerImport: Bool { pickerRequest != nil }

    func importFiles(_ urls: [URL]) async {
        guard !importing else { return }
        importing = true
        defer { importing = false }
        var failures: [String] = []
        for (index, source) in urls.enumerated() {
            importMessage = "正在导入 \(index + 1) / \(urls.count)…"
            let access = source.startAccessingSecurityScopedResource()
            defer { if access { source.stopAccessingSecurityScopedResource() } }
            do { _ = try await importVideo(source, title: source.deletingPathExtension().lastPathComponent) }
            catch { failures.append("\(source.lastPathComponent)：\(error.localizedDescription)") }
        }
        if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
    }

    @discardableResult func importDemo() async -> VideoProject? {
        if let existing = projects.first(where: { $0.title == "海边的最后一束光" }) { return existing }
        guard let source = Bundle.main.url(forResource: "Demo", withExtension: "mov") else { errorMessage = "示例视频暂不可用。"; return nil }
        importing = true
        importMessage = "正在准备示例…"
        defer { importing = false }
        do { return try await importVideo(source, title: "海边的最后一束光") }
        catch { errorMessage = error.localizedDescription; return nil }
    }

    @discardableResult func importVideo(_ source: URL, title: String?) async throws -> VideoProject {
        if let readFailure { throw StudioError.message(readFailure) }
        activeImports += 1
        defer { activeImports -= 1 }
        let operation = UUID().uuidString
        let bytes = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
        DiagnosticLog.shared.record("import.local-begin", "op=\(operation) exists=\(FileManager.default.fileExists(atPath: source.path)) bytes=\(bytes)")
        var stage = "获取并复制视频到本机"
        do {
            let id = UUID()
            let folder = root.appendingPathComponent("Projects/\(id.uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var completed = false
            defer { if !completed { try? FileManager.default.removeItem(at: folder) } }
            let filename = "Projects/\(id.uuidString)/source.\(source.pathExtension.isEmpty ? "mov" : source.pathExtension)"
            try await LocalVideoCopy.copy(source, to: url(for: filename))
            let localBytes = try url(for: filename).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
            DiagnosticLog.shared.record("import.local-copied", "op=\(operation) bytes=\(localBytes)")
            stage = "读取本地视频信息"
            let asset = AVURLAsset(url: url(for: filename))
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration >= 0.1, let track = try await asset.loadTracks(withMediaType: .video).first else { throw StudioError.message("请选择时长至少 0.1 秒、可播放的视频。") }
            let size = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let oriented = size.applying(transform)
            let rawFrameRate = try await track.load(.nominalFrameRate)
            let frameRate = rawFrameRate.isFinite && rawFrameRate > 0 ? rawFrameRate : 30
            await DiagnosticLog.shared.asset(asset, operation: operation)
            DiagnosticLog.shared.record("import.local-validated", "op=\(operation) duration=\(duration)")
            let thumbnailFilename = "Projects/\(id.uuidString)/thumbnail.jpg"
            stage = "读取导入封面"
            let frame = try await MediaProcessor.frame(url: url(for: filename), time: min(0.5, duration / 2))
            guard let jpeg = UIImage(cgImage: frame).jpegData(compressionQuality: 0.8) else { throw StudioError.message("无法生成视频缩略图。") }
            try jpeg.write(to: url(for: thumbnailFilename))
            stage = "读取视频元数据"
            var date: Date?, location: String?
            let metadata = try await asset.load(.metadata)
            for item in metadata {
                if item.identifier == .quickTimeMetadataCreationDate || item.commonKey == .commonKeyCreationDate {
                    if let value = try? await item.load(.stringValue) { date = ISO8601DateFormatter().date(from: value) }
                }
                if item.identifier == .quickTimeMetadataLocationISO6709 { location = try? await item.load(.stringValue) }
            }
            let unlimitedDuration = defaults.bool(forKey: "unlimitedDuration")
            let end = unlimitedDuration ? duration : min(3, duration)
            var project = VideoProject(id: id, title: title ?? "视频 · \(Date().formatted(.dateTime.month().day().hour().minute()))", filename: filename, thumbnailFilename: thumbnailFilename, duration: duration, width: abs(oriented.width), height: abs(oriented.height), frameRate: Double(frameRate), originalDate: date, locationISO6709: location, clips: [Clip(start: 0, end: end, cover: end / 2)])
            project.settings.format = OutputFormat(rawValue: defaults.string(forKey: "defaultFormat") ?? "") ?? .livePhoto
            project.settings.gifSize = GIFSize(rawValue: defaults.integer(forKey: "defaultGIFSize"))
            project.settings.gifFrameRate = GIFFrameRate(rawValue: defaults.integer(forKey: "defaultGIFFrameRate"))
            project.settings.videoFrameRate = VideoFrameRate(rawValue: defaults.integer(forKey: "defaultVideoFrameRate"))
            project.settings.quality = ExportQuality(rawValue: defaults.string(forKey: "defaultQuality") ?? "") ?? .high
            project.settings.preserveDate = UserDefaults.standard.object(forKey: "defaultPreserveDate") as? Bool ?? true
            project.settings.preserveLocation = UserDefaults.standard.bool(forKey: "defaultPreserveLocation")
            project.settings.unlimitedDuration = unlimitedDuration
            project.hasAudio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty
            projects.insert(project, at: 0)
            setTemporaryBackup(project, temporary: !savesDrafts)
            persist()
            completed = true
            DiagnosticLog.shared.record("import.completed", "op=\(operation)")
            return project
        } catch is CancellationError {
            DiagnosticLog.shared.record("import.local-cancelled", "op=\(operation) stage=\(stage)")
            throw CancellationError()
        } catch {
            DiagnosticLog.shared.record("import.local-failed", "op=\(operation) stage=\(stage)", error: error)
            throw MediaStageError(stage: stage, underlying: error)
        }
    }
    // Reserve protection before encoding so even a full disk cannot leave an
    // unindexed output eligible for orphan cleanup on the next launch.
    private func pendingURL(_ folder: URL) -> URL {
        root.appendingPathComponent("pending-export-\(folder.lastPathComponent).json")
    }
    func reserveExport(_ folder: URL) throws {
        try Data().write(to: pendingURL(folder), options: .withoutOverwriting)
    }
    func discardReservation(_ folder: URL) {
        try? FileManager.default.removeItem(at: pendingURL(folder))
    }

    private func recoverExports(_ names: [String]) {
        var recovered = [URL]()
        for name in names where name.hasPrefix("pending-export-") && name.hasSuffix(".json") {
            let key = String(name.dropFirst("pending-export-".count).dropLast(5))
            guard UUID(uuidString: key) != nil else { continue }
            let folder = root.appendingPathComponent("Exports/\(key)", isDirectory: true)
            let journal = pendingURL(folder)
            let prefix = "Exports/\(key)/"
            guard LibraryStorage.isOwned(journal, parent: root),
                  LibraryStorage.isOwned(folder, parent: root.appendingPathComponent("Exports")),
                  (try? journal.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: journal),
                  let record = try? JSONDecoder().decode(ExportRecord.self, from: data),
                  !record.files.isEmpty,
                  (record.files + [record.thumbnailFilename]).allSatisfy({ path in
                      let file = url(for: path)
                      return path == prefix + file.lastPathComponent &&
                          LibraryStorage.isOwned(file, parent: folder) &&
                          (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                  }) else {
                // Unknown or interrupted transaction. Never infer success or delete its media.
                exportFolders.insert(folder)
                continue
            }
            if !exports.contains(where: { $0.id == record.id }) { exports.insert(record, at: 0) }
            recovered.append(folder)
        }
        if !recovered.isEmpty, persist() { recovered.forEach { discardReservation($0) } }
    }

    func makeRecord(_ media: ExportedMedia, project: VideoProject, saved: Bool) -> ExportRecord {
        func relative(_ url: URL) -> String { String(url.path.dropFirst(root.path.count + 1)) }
        return ExportRecord(projectTitle: project.title, format: media.format, files: media.urls.map(relative), thumbnailFilename: relative(media.thumbnailURL), duration: media.duration, details: media.details, savedToPhotos: saved, originalDate: project.settings.preserveDate ? project.originalDate : nil, locationISO6709: project.settings.preserveLocation ? project.locationISO6709 : nil)
    }

    @discardableResult func journalExport(_ record: ExportRecord, folder: URL) -> Bool {
        do {
            try JSONEncoder().encode(record).write(to: pendingURL(folder), options: .atomic)
            return true
        } catch { return false }
    }

    func record(_ media: ExportedMedia, project: VideoProject, saved: Bool) throws -> ExportRecord {
        try commitExport(makeRecord(media, project: project, saved: saved), folder: media.directory)
    }

    func commitExport(_ record: ExportRecord, folder: URL) throws -> ExportRecord {
        let recoveryWritten = journalExport(record, folder: folder)
        exports.insert(record, at: 0)
        guard persist() else {
            exports.removeFirst()
            throw StudioError.message(recoveryWritten
                ? "作品索引写入失败。请检查可用空间，重新打开应用后将尝试恢复作品。"
                : "作品索引和恢复记录均写入失败。请检查可用空间，作品文件尚未加入作品库。")
        }
        discardReservation(folder)
        return record
    }
}

/// Bound callback traffic before hopping to the main actor. Each clip gets
/// a new clock so its first and final updates always get through.
struct ExportProgressGate {
    private var last: ContinuousClock.Instant?
    mutating func accepts(_ fraction: Double, now: ContinuousClock.Instant = .now) -> Bool {
        if fraction < 1, let last, now - last < .milliseconds(100) { return false }
        last = now
        return true
    }
}

@MainActor final class ExportCoordinator: ObservableObject {
    @Published var running = false
    @Published var progress: Double = 0
    @Published var status = ""
    @Published var errorMessage: String?
    @Published var completed: [ExportRecord] = []
    @Published var cancelled = false
    private var job: Task<Void, Never>?
    private var activeFolder: URL?
    private let exporter = LivePhotoExporter()

    func cancel() { job?.cancel() }

    @discardableResult func start(projects: [VideoProject], store: ProjectStore, saveToPhotos: Bool, purchases: PurchaseStore) -> Bool {
        guard !running else { return false }
        let requiresUnlimited = ExportAccess.requiresUnlimited(projects)
        guard !requiresUnlimited || purchases.hasUnlimited else {
            errorMessage = "超过 3 秒的导出需要解锁不限制时长。"; return false
        }
        running = true; progress = 0; completed = []; errorMessage = nil; cancelled = false
        let lease = store.retainExportInputs(projects)
        let entries = projects.flatMap { project in project.clips.map { (project, $0) } }
        job = Task { [weak self] in
            defer { store.releaseExportInputs(lease) }
            guard let self else { return }
            let background = UIApplication.shared.beginBackgroundTask(withName: "VimemoExport") { [weak self] in
                Task { @MainActor in self?.cancel() }
            }
            defer {
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
                self.running = false
            }
            var saveFailures: [String] = []
            do {
                if requiresUnlimited {
                    await purchases.refreshEntitlement()
                    guard purchases.hasUnlimited else { throw StudioError.message("购买权益尚未确认，请恢复购买后重试。") }
                }
                for (index, entry) in entries.enumerated() {
                    try Task.checkCancellation()
                    let (project, clip) = entry
                    self.status = "正在制作 \(index + 1) / \(entries.count) · \(project.title)"
                    let folder = store.root.appendingPathComponent("Exports/\(UUID().uuidString)", isDirectory: true)
                    store.protectExportFolder(folder)
                    activeFolder = folder
                    defer { activeFolder = nil; store.releaseExportFolder(folder) }
                    try store.reserveExport(folder)
                    var encoded = false
                    defer { if !encoded { store.discardReservation(folder) } }
                    let gate = OSAllocatedUnfairLock(initialState: ExportProgressGate())
                    let media = try await exporter.export(source: store.url(for: project.filename), project: project, clip: clip, directory: folder) { [weak self] fraction in
                        guard gate.withLock({ $0.accepts(fraction) }) else { return }
                        let value = (Double(index) + fraction) / Double(entries.count)
                        Task { @MainActor in
                            guard let self, self.activeFolder == folder, value > self.progress else { return }
                            self.progress = value
                        }
                    }
                    encoded = true
                    self.progress = Double(index + 1) / Double(entries.count)
                    var record = store.makeRecord(media, project: project, saved: false)
                    if saveToPhotos {
                        // Photos may suspend for permission or outlive our background task.
                        store.journalExport(record, folder: folder)
                        do { try await exporter.saveToPhotos(media, project: project); record.savedToPhotos = true }
                        catch {
                            DiagnosticLog.shared.record("photos.save-failed", "format=\(media.format.rawValue)", error: error)
                            saveFailures.append(error.localizedDescription)
                        }
                    }
                    self.completed.append(try store.commitExport(record, folder: folder))
                }
                self.progress = 1
                self.status = "已制作 \(self.completed.count) 个作品"
                if !saveFailures.isEmpty { self.errorMessage = "作品已保留在本机，但相册保存失败：\n" + Array(Set(saveFailures)).joined(separator: "\n") }
            } catch is CancellationError {
                self.cancelled = true
                self.status = "已取消，完成的 \(self.completed.count) 个作品已保留"
            } catch {
                self.errorMessage = error.localizedDescription
                self.status = "导出中断，完成的作品已保留"
            }
        }
        return true
    }
}
