import Foundation

struct WeChatArchiveMigration: Codable, Equatable, Sendable {
    let originalID: UUID
    let paths: [String]
}

package struct WeChatMigrationPlan: Sendable {
    struct Group: Sendable {
        let original: ArchiveRecord
        let complete: ArchiveRecord
        let stamp: ArchiveStamp
    }

    let groups: [Group]
    package let skipped: Int
    package var count: Int { groups.count }
    package var estimatedBytes: Int64 {
        groups.reduce(0) { total, group in
            total + min(max(0, group.stamp.blocks), (Int64.max - total) / 512) * 512
        }
    }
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
    /// A companion replaces the original row in the gallery only when both
    /// records describe the same attachment. Both manifests remain readable.
    static func galleryEntries(_ rows: [ArchiveRecord]) -> [ArchiveRecord] {
        guard rows.contains(where: { $0.wechatMigration != nil }) else { return rows }
        let originals = Dictionary(uniqueKeysWithValues: rows.filter { $0.wechatMigration == nil }.map { ($0.id, $0) })
        let superseded = Set(rows.compactMap { row -> UUID? in
            guard let id = row.wechatMigration?.originalID, let original = originals[id],
                  original.source == row.source, original.target == row.target, original.paths == row.paths,
                  original.stamp == row.stamp, original.bytes == row.bytes, original.sha256 == row.sha256 else { return nil }
            return id
        })
        return rows.filter { !superseded.contains($0.id) }
    }
}
