import Foundation

/// Cleans only app-owned media folders. Referenced files and recovery copies are never candidates.
enum LibraryStorage {
    private static let manager = FileManager.default
    static func clean(root: URL, projects: [VideoProject], exports: [ExportRecord], editingIDs: Set<UUID>, exportFolders: Set<URL>, projectIDs: Set<UUID>? = nil) {
        let projectParent = root.appendingPathComponent("Projects")
        let exportParent = root.appendingPathComponent("Exports")
        let projectFolders = Set(projects.map { root.appendingPathComponent($0.filename).deletingLastPathComponent().standardizedFileURL })
        let candidates: Set<URL>
        if let projectIDs {
            // A dismissed editor can only leave media behind in its own folders.
            candidates = Set(projectIDs.map { projectParent.appendingPathComponent($0.uuidString, isDirectory: true).standardizedFileURL })
            for folder in candidates.subtracting(projectFolders) {
                removeOwnedFolder(folder, parent: projectParent)
            }
        } else {
            let outputFolders = Set(exports.flatMap { $0.files + [$0.thumbnailFilename] }.map {
                root.appendingPathComponent($0).deletingLastPathComponent().standardizedFileURL
            }).union(exportFolders.map(\.standardizedFileURL))
            removeOrphans(parent: projectParent, retained: projectFolders)
            removeOrphans(parent: exportParent, retained: outputFolders)
            candidates = projectFolders
        }
        let covers = Set(projects.flatMap { $0.clips.compactMap(\.coverPhotoFilename) }.map { root.appendingPathComponent($0).standardizedFileURL })
        // A cover picker may hold a new photo before committing it to a clip.
        for folder in candidates.intersection(projectFolders) {
            guard let id = UUID(uuidString: folder.lastPathComponent), !editingIDs.contains(id),
                  isOwned(folder, parent: projectParent),
                  let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { continue }
            for file in files where isCover(file) && !covers.contains(file.standardizedFileURL) {
                // Refuse symlinks and unexpected descendants.
                guard isOwned(file, parent: folder) else { continue }
                try? manager.removeItem(at: file)
            }
        }
    }
    private static func isCover(_ file: URL) -> Bool {
        let name = file.deletingPathExtension().lastPathComponent
        return file.pathExtension == "jpg" && name.hasPrefix("cover-") && UUID(uuidString: String(name.dropFirst(6))) != nil
    }
    private static func removeOrphans(parent: URL, retained: Set<URL>) {
        guard let folders = try? manager.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil && !retained.contains(folder.standardizedFileURL) {
            removeOwnedFolder(folder, parent: parent)
        }
    }
    static func removeOwnedFolder(_ folder: URL, parent: URL) {
        guard isOwned(folder, parent: parent),
              (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return }
        try? manager.removeItem(at: folder)
    }
    static func isOwned(_ item: URL, parent: URL) -> Bool {
        let path = item.standardizedFileURL
        let owner = parent.standardizedFileURL
        return path.deletingLastPathComponent().path == owner.path
            && (try? path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
            && (try? owner.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
            && path.resolvingSymlinksInPath().deletingLastPathComponent().path == owner.resolvingSymlinksInPath().path
    }
    struct Usage: Equatable {
        var total: Int64 = 0
        var drafts: Int64 = 0
        var exports: Int64 = 0
        var temporary: Int64 = 0
        private func formatted(_ bytes: Int64) -> String {
            ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
        var summary: String { formatted(total) }
        var detail: String { "草稿 \(formatted(drafts)) · 作品 \(formatted(exports)) · 临时文件 \(formatted(temporary))" }
    }

    // Nonisolated async work runs on the generic executor. A cancelled view task
    // stops enumeration without publishing a partial or stale result.
    static func usage(root: URL, savedProjects: [VideoProject]) async throws -> Usage {
        try Task.checkCancellation()
        let folders = Set(savedProjects.map { root.appendingPathComponent($0.filename).deletingLastPathComponent().lastPathComponent })
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        let base = root.standardizedFileURL
        let depth = base.pathComponents.count
        guard let files = manager.enumerator(at: base, includingPropertiesForKeys: Array(keys)) else {
            throw CocoaError(.fileReadUnknown)
        }
        var usage = Usage()
        while let file = files.nextObject() as? URL {
            try Task.checkCancellation()
            guard let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let bytes = Int64(values.fileSize ?? 0)
            usage.total += bytes
            let parts = file.pathComponents.dropFirst(depth)
            switch parts.first {
            case "Exports": usage.exports += bytes
            case "Projects":
                if let folder = parts.dropFirst().first, folders.contains(folder) { usage.drafts += bytes }
                else { usage.temporary += bytes }
            default: break
            }
        }
        return usage
    }
}
