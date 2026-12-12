import Foundation

/// Owns all file-backed artifacts under `~/Library/Application Support/lenotch/assistant/`:
/// - `assistant.sqlite` (database path)
/// - `files/` (assistant-managed Markdown artifacts and daily brief archives, strictly sandboxed against path traversal)
/// - `blobs/screenshots/` (context captures with TTL pruning)
/// - `backups/` (recovery snapshots and user exports)
final class AssistantFileStore: Sendable {
    enum FileStoreError: LocalizedError {
        case invalidPath(String)
        case outsideSandbox(String)
        case contentTooLarge

        var errorDescription: String? {
            switch self {
            case .invalidPath(let path): "Invalid assistant file path: \(path)"
            case .outsideSandbox(let path): "Refused to access path outside assistant storage: \(path)"
            case .contentTooLarge: "Artifact exceeds the 2 MB assistant file limit."
            }
        }
    }

    static let maxArtifactBytes = 2 * 1024 * 1024

    let rootURL: URL
    var databaseURL: URL { rootURL.appendingPathComponent("assistant.sqlite") }
    var filesDirectory: URL { rootURL.appendingPathComponent("files", isDirectory: true) }
    var briefsDirectory: URL { filesDirectory.appendingPathComponent("briefs", isDirectory: true) }
    var researchDirectory: URL { filesDirectory.appendingPathComponent("research", isDirectory: true) }
    var blobsDirectory: URL { rootURL.appendingPathComponent("blobs", isDirectory: true) }
    var screenshotsDirectory: URL { blobsDirectory.appendingPathComponent("screenshots", isDirectory: true) }
    var backupsDirectory: URL { rootURL.appendingPathComponent("backups", isDirectory: true) }

    static var defaultRootURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("lenotch", isDirectory: true)
            .appendingPathComponent("assistant", isDirectory: true)
    }

    init(rootURL: URL = AssistantFileStore.defaultRootURL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [rootURL, filesDirectory, briefsDirectory, researchDirectory, blobsDirectory, screenshotsDirectory, backupsDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// Resolves a relative path strictly inside `files/`. Rejects `..`, leading `/`, null bytes, and symlink escapes.
    func resolveArtifactURL(relativePath: String) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\0") else {
            throw FileStoreError.invalidPath(relativePath)
        }
        let components = trimmed.split(separator: "/").map(String.init)
        guard !components.isEmpty,
              !components.contains(".."),
              !components.contains(".") else {
            throw FileStoreError.outsideSandbox(relativePath)
        }
        let base = filesDirectory.resolvingSymlinksInPath().standardizedFileURL
        let candidate = base.appendingPathComponent(components.joined(separator: "/")).standardizedFileURL
        let basePrefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard candidate.path.hasPrefix(basePrefix) else {
            throw FileStoreError.outsideSandbox(relativePath)
        }
        return candidate
    }

    @discardableResult
    func writeArtifact(relativePath: String, content: String) throws -> URL {
        guard content.utf8.count <= Self.maxArtifactBytes else { throw FileStoreError.contentTooLarge }
        try ensureDirectories()
        let url = try resolveArtifactURL(relativePath: relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url, options: .atomic)
        return url
    }

    func readArtifact(relativePath: String) throws -> String {
        let url = try resolveArtifactURL(relativePath: relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    func deleteArtifact(relativePath: String) throws {
        let url = try resolveArtifactURL(relativePath: relativePath)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Archives today's daily brief to `files/briefs/YYYY-MM-DD.md`.
    @discardableResult
    func saveDailyBriefMarkdown(_ markdown: String, for date: Date = Date()) throws -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let rel = "briefs/\(formatter.string(from: date)).md"
        _ = try writeArtifact(relativePath: rel, content: markdown)
        return rel
    }

    func listArtifacts() -> [(relativePath: String, title: String, content: String, updatedAt: Date)] {
        let fm = FileManager.default
        let base = filesDirectory.standardizedFileURL
        guard let enumerator = fm.enumerator(
            at: base,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let basePrefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        var out: [(String, String, String, Date)] = []
        while let item = enumerator.nextObject() as? URL {
            let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }
            guard item.path.hasPrefix(basePrefix) else { continue }
            let rel = String(item.path.dropFirst(basePrefix.count))
            guard let text = try? String(contentsOf: item, encoding: .utf8) else { continue }
            let title = item.deletingPathExtension().lastPathComponent
            out.append((rel, title, text, values?.contentModificationDate ?? Date()))
        }
        return out
    }

    /// Saves a context screenshot blob under `blobs/screenshots/YYYY-MM/<uuid>.jpg` and returns its relative path.
    @discardableResult
    func saveScreenshot(_ jpegData: Data, now: Date = Date()) throws -> String {
        try ensureDirectories()
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM"
        let month = formatter.string(from: now)
        let dir = screenshotsDirectory.appendingPathComponent(month, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let filename = "\(UUID().uuidString).jpg"
        let url = dir.appendingPathComponent(filename)
        try jpegData.write(to: url, options: .atomic)
        return "screenshots/\(month)/\(filename)"
    }

    func screenshotURL(relativePath: String) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(".."), !trimmed.hasPrefix("/") else { return nil }
        let base = blobsDirectory.standardizedFileURL
        let url = base.appendingPathComponent(trimmed).standardizedFileURL
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        return url.path.hasPrefix(prefix) ? url : nil
    }

    /// Prunes cached screenshots older than `retentionDays`.
    @discardableResult
    func pruneScreenshots(olderThanDays retentionDays: Int, now: Date = Date()) -> Int {
        let cutoff = now.addingTimeInterval(-TimeInterval(max(1, retentionDays) * 86_400))
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: screenshotsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var removed = 0
        while let url = enumerator.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .creationDateKey, .contentModificationDateKey]),
                  values.isRegularFile == true else { continue }
            let stamp = values.contentModificationDate ?? values.creationDate ?? now
            if stamp < cutoff {
                if (try? fm.removeItem(at: url)) != nil { removed += 1 }
            }
        }
        return removed
    }

    @discardableResult
    func clearAllScreenshots() -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: screenshotsDirectory.path) else { return 0 }
        var removed = 0
        if let enumerator = fm.enumerator(at: screenshotsDirectory, includingPropertiesForKeys: [.isRegularFileKey]) {
            while let url = enumerator.nextObject() as? URL {
                if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    removed += 1
                }
            }
        }
        try? fm.removeItem(at: screenshotsDirectory)
        try? fm.createDirectory(at: screenshotsDirectory, withIntermediateDirectories: true)
        return removed
    }

    func totalStorageBytes() -> Int64 {
        directorySize(rootURL)
    }

    func screenshotsBytes() -> Int64 {
        directorySize(screenshotsDirectory)
    }

    private func directorySize(_ dir: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        while let url = enumerator.nextObject() as? URL {
            if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true, let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    /// Preserves a corrupted database before recreating a fresh one (mirrors NotesStore/TodoStore recovery).
    func backupCorruptedDatabase(now: Date = Date()) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: databaseURL.path) else { return nil }
        try? ensureDirectories()
        let stamp = Int(now.timeIntervalSince1970)
        let dest = backupsDirectory.appendingPathComponent("assistant.corrupted-\(stamp)-\(UUID().uuidString.prefix(6)).sqlite")
        do {
            try fm.moveItem(at: databaseURL, to: dest)
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: databaseURL.path + suffix)
                if fm.fileExists(atPath: sidecar.path) { try? fm.removeItem(at: sidecar) }
            }
            return dest
        } catch {
            return nil
        }
    }

    /// Writes a portable JSON backup to `backups/` and returns its URL.
    func writeExportBackup(data: Data, now: Date = Date()) throws -> URL {
        try ensureDirectories()
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let dest = backupsDirectory.appendingPathComponent("assistant-export-\(formatter.string(from: now)).json")
        try data.write(to: dest, options: .atomic)
        return dest
    }
}
