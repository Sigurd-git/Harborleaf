import Foundation

struct WeChatArchiveMigration: Codable, Equatable, Sendable {
    let originalID: UUID
    let paths: [String]
}

struct WeChatMigrationRelease: Sendable {
    let record: ArchiveRecord
    let stamp: ArchiveStamp
}

enum WeChatMessageTemp {
    private static let kinds: Set<String> = ["Image", "File", "OpenData", "Video"]

    static func root(_ home: URL) -> URL {
        home.appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/2.0b4.0.9",
                                    isDirectory: true)
    }

    static func accepts(_ path: String) -> Bool {
        guard let parts = ArchiveFiles.parts(path), parts.count >= 6 else { return false }
        return descend(parts)
    }

    private static func descend(_ parts: [String]) -> Bool {
        if parts.count >= 2 && parts[1] != "Message" { return false }
        if parts.count >= 3 && parts[2] != "MessageTemp" { return false }
        return parts.count < 5 || kinds.contains(parts[4])
    }

    static func aliases(in home: URL, matching inodes: Set<String>) throws -> [String: [String]] {
        let root = Self.root(home)
        guard !inodes.isEmpty, FileManager.default.fileExists(atPath: root.path) else { return [:] }
        _ = try ArchiveFiles.directory(root)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                            options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                            errorHandler: { _, _ in true }) else { throw ArchiveError.unavailable }
        let prefix = ArchiveFiles.canonicalPath(root) + "/"
        var aliases: [String: [String]] = [:]
        for case let url as URL in entries {
            try Task.checkCancellation()
            let full = ArchiveFiles.canonicalPath(url)
            guard full.hasPrefix(prefix) else { entries.skipDescendants(); continue }
            let relative = String(full.dropFirst(prefix.count))
            guard let parts = ArchiveFiles.parts(relative), descend(parts),
                  let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true else {
                entries.skipDescendants()
                continue
            }
            guard values.isDirectory != true, parts.count >= 6, let stamp = try? ArchiveFiles.file(url),
                  inodes.contains(stamp.key) else { continue }
            aliases[stamp.key, default: []].append(relative)
        }
        return aliases.mapValues { Array(Set($0)).sorted() }
    }
}

extension ArchiveRecord {
    // Machines can have different inode numbers and timestamps for the same attachment.
    // This key is for presentation only. All original manifests remain available for verification.
    private struct AttachmentVersion: Hashable {
        let target: String
        let source: ArchiveSource
        let paths: [String]
        let legacy: [String]
        let sha: String
        let size: Int64

        init(_ row: ArchiveRecord) {
            target = row.target
            source = row.source
            paths = row.paths.sorted()
            legacy = row.wechatMigration?.paths.sorted() ?? []
            sha = row.sha256
            size = row.bytes
        }
    }

    /// A companion replaces the original row in the gallery only when both
    /// records describe the same attachment. Both manifests remain readable.
    static func galleryEntries(_ rows: [ArchiveRecord]) -> [ArchiveRecord] {
        let originals = rows.contains(where: { $0.wechatMigration != nil })
            ? Dictionary(uniqueKeysWithValues: rows.filter { $0.wechatMigration == nil }.map { ($0.id, $0) }) : [:]
        let superseded = Set(rows.compactMap { row -> UUID? in
            guard let id = row.wechatMigration?.originalID, let original = originals[id],
                  original.source == row.source, original.target == row.target, original.paths == row.paths,
                  original.stamp == row.stamp, original.bytes == row.bytes, original.sha256 == row.sha256 else { return nil }
            return id
        })
        // readRecords is newest first with UUID as a deterministic tiebreaker.
        var seen = Set<AttachmentVersion>()
        return rows.filter { row in
            guard !superseded.contains(row.id) else { return false }
            return row.source.isSessionSource || seen.insert(AttachmentVersion(row)).inserted
        }
    }
}
