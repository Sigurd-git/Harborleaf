import Foundation

/// What the server still holds inside a folder whose deletion was refused.
/// The token ties a confirmation to exactly this listing.
public struct DeleteRemainder: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable, Identifiable {
        public let path: String
        public let isDirectory: Bool
        public let size: Int64
        public let modifiedAt: Int64
        /// Set when the item cannot be deleted now, for example "local_pending".
        public let blocked: String?
        public var id: String { path }

        public init(path: String, isDirectory: Bool, size: Int64 = 0, modifiedAt: Int64 = 0, blocked: String? = nil) {
            self.path = path; self.isDirectory = isDirectory; self.size = size; self.modifiedAt = modifiedAt; self.blocked = blocked
        }
    }

    public let operationID: String
    public let path: String
    public let exists: Bool
    public let entries: [Entry]
    public let truncated: Bool
    public let token: String
    public let isolatedPath: String?

    public init(operationID: String, path: String, exists: Bool, entries: [Entry], truncated: Bool = false,
                token: String, isolatedPath: String? = nil) {
        self.operationID = operationID; self.path = path; self.exists = exists; self.entries = entries
        self.truncated = truncated; self.token = token; self.isolatedPath = isolatedPath
    }

    /// The outcome of leaving the unticked items out of the deletion. Keeping
    /// an item keeps every folder above it; unticking a folder keeps all it contains.
    public struct Plan: Equatable, Sendable {
        /// Paths sent to the service as excluded from the deletion.
        public let excluded: [String]
        /// Every listed path that stays on the server.
        public let kept: Set<String>
        public let deleting: Int
        public let deletingBytes: Int64
        /// Whether the folder itself goes as well.
        public let removesFolder: Bool
    }

    public func plan(unticked: Set<String>) -> Plan {
        var kept = Set<String>(), excluded: [String] = []
        for entry in entries {
            let chosen = unticked.contains(entry.path) || entry.blocked != nil
                || unticked.contains { entry.path.hasPrefix($0 + "/") }
            guard chosen else { continue }
            excluded.append(entry.path)
            var current = entry.path
            while current.count > path.count, current != path, kept.insert(current).inserted {
                current = (current as NSString).deletingLastPathComponent
            }
        }
        let removed = entries.filter { !kept.contains($0.path) }
        return Plan(excluded: excluded, kept: kept, deleting: removed.count,
                    deletingBytes: removed.reduce(0) { $0 + ($1.isDirectory ? 0 : $1.size) },
                    removesFolder: kept.isEmpty && !truncated)
    }
}

public struct DeleteRemainderResult: Codable, Sendable, Equatable {
    public let queued: Int
    public let kept: Int
    public let folderQueued: Bool
}

/// The service refused to queue a folder deletion that could only fail again.
public enum DeleteRemainderError: Error, LocalizedError, Sendable {
    case folderNotEmpty, changed, tooLarge
    public var errorDescription: String? {
        switch self {
        case .folderNotEmpty: return L("服务器上的这个文件夹里还有内容。请点“查看剩余内容并删除…”，看过之后再决定。")
        case .changed: return L("服务器上的内容在你查看之后变了，清单已经更新。请再看一遍。")
        case .tooLarge: return L("这个文件夹里剩下的内容太多，无法一次确认。请先处理里面的子文件夹，或者在服务器上直接删除。")
        }
    }
}
