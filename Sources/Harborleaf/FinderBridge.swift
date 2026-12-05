import HarborleafCore
import CryptoKit
import Foundation

struct FinderState: Codable {
    var roots: [String]
    var badges: [String: String]
    /// Set only when publishing, so that equal mount states compare equal.
    var publishedAt: Double? = nil
    var summaries: [String: String]? = nil
    var language: String? = nil

    // Match FinderSnapshot's lexical contract without touching the mount.
    static func normalizedPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        var components: [Substring] = []
        for component in path.split(separator: "/") {
            if component == "." { continue }
            if component == ".." {
                if !components.isEmpty { components.removeLast() }
            } else { components.append(component) }
        }
        return "/" + components.joined(separator: "/")
    }

    static func make(_ snapshots: [UUID: MountSnapshot]) -> FinderState {
        var state = FinderState(roots: [], badges: [:])
        state.language = HarborleafLanguage.selected.resolved.rawValue
        var summaries: [String: String] = [:]
        let validBadges = Set(["ready", "downloading", "online", "pending", "conflict", "error"])
        for id in snapshots.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let snapshot = snapshots[id], snapshot.engineVersion >= 2, snapshot.phase == .mounted,
                  let root = normalizedPath(snapshot.mountPath), root != "/" else { continue }
            state.roots.append(root)
            summaries[root] = summary(snapshot)
            var badges: [String: String] = [:]
            for relative in snapshot.badges.keys.sorted() {
                guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains(".."),
                      let badge = snapshot.badges[relative], validBadges.contains(badge),
                      let path = normalizedPath(root + "/" + relative),
                      path == root || path.hasPrefix(root + "/") else { continue }
                badges[path] = badge
            }
            state.badges.merge(rolledUp(badges, root: root)) { _, new in new }
        }
        state.roots = Array(Set(state.roots)).sorted()
        state.summaries = summaries.isEmpty ? nil : summaries
        return state
    }

    /// A folder is only up to date when everything inside it is. The engine
    /// reports each item's own state, so carry waiting uploads, failures and
    /// conflicts up to every enclosing folder that Finder can show.
    static func rolledUp(_ badges: [String: String], root: String) -> [String: String] {
        let rank = ["pending": 1, "error": 2, "conflict": 3]
        var result = badges
        for (path, badge) in badges {
            guard let own = rank[badge] else { continue }
            var current = path
            while current != root, let slash = current.lastIndex(of: "/") {
                current = String(current[..<slash])
                guard current.count >= root.count else { break }
                // Folders the engine has not reported get no invented badge.
                if let existing = result[current] {
                    // An equal or worse state already covers the folders above.
                    if rank[existing] ?? 0 >= own { break }
                    result[current] = badge
                }
            }
        }
        return result
    }

    /// The connection's state in one line, for the Finder menu.
    static func summary(_ snapshot: MountSnapshot) -> String {
        var parts = [snapshot.statusTitle]
        let waiting = snapshot.queued + snapshot.uploading
        if waiting > 0 { parts.append(L("\(waiting) 项等待上传")) }
        if snapshot.conflicts > 0 { parts.append(L("\(snapshot.conflicts) 个冲突")) }
        if !snapshot.hasPendingWrites && snapshot.actionableTransfers == 0 && snapshot.online && !snapshot.paused &&
            snapshot.lastSaveFailedAt == nil && !snapshot.identityBlocked {
            parts.append(L("全部已同步"))
        }
        return parts.joined(separator: " · ")
    }
}

struct FinderCommand: Decodable {
    var version: Int
    var id: String
    var action: String
    var paths: [String]

    // A menu may contain several paths. Stable per-path IDs make a repeated
    // command safe even after a crash, including if a name has been recreated.
    func operationID(for path: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data((id + "\0" + path).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

@MainActor
final class FinderBridge {
    nonisolated static let group = "group.com.sigurd.harborleaf"
    private let defaults: UserDefaults?
    private(set) var container: URL?
    private var lastData: Data?
    private var lastWritten: Data?
    private var lastPublished = Date.distantPast
    /// The extension treats a snapshot older than a minute as a stopped app.
    nonisolated static let heartbeat: TimeInterval = 10

    init(defaults: UserDefaults? = UserDefaults(suiteName: FinderBridge.group),
         container: URL? = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: FinderBridge.group)) {
        self.defaults = defaults
        self.container = container
    }

    func publish(_ snapshots: [UUID: MountSnapshot], now: Date = Date()) {
        var state = FinderState.make(snapshots)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        // Compare without the timestamp; rewrite unchanged state only as a
        // heartbeat, or when the shared value was removed or altered.
        guard let defaults, let content = try? encoder.encode(state) else { return }
        let due = now.timeIntervalSince(lastPublished) >= Self.heartbeat
        guard content != lastData || due || defaults.data(forKey: "finderSnapshot") != lastWritten else { return }
        state.publishedAt = now.timeIntervalSince1970
        guard let data = try? encoder.encode(state) else { return }
        defaults.set(data, forKey: "finderSnapshot")
        lastData = content
        lastWritten = data
        lastPublished = now
    }

    func commands() -> [(URL, FinderCommand)] {
        guard let directory = container?.appendingPathComponent("Commands"),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { return [] }
        let commands = files.sorted { $0.lastPathComponent < $1.lastPathComponent }.lazy.compactMap { url -> (URL, FinderCommand)? in
            guard url.pathExtension == "json",
                  let metadata = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  metadata.isRegularFile == true, metadata.isSymbolicLink == false,
                  let size = metadata.fileSize, size <= 1_048_576,
                  let data = try? Data(contentsOf: url), data.count <= 1_048_576,
                  let command = try? JSONDecoder().decode(FinderCommand.self, from: data), command.version == 1,
                  UUID(uuidString: command.id) != nil, url.deletingPathExtension().lastPathComponent == command.id,
                  ["pin", "unpin", "evict", "sync", "delete", "trash"].contains(command.action),
                  !command.paths.isEmpty, command.paths.count <= 256,
                  command.paths.allSatisfy({ FinderState.normalizedPath($0) == $0 }) else { return nil }
            return (url, command)
        }
        return Array(commands.prefix(32))
    }

    func finish(_ url: URL, error: String?) {
        guard let container else { return }
        let destination = container.appendingPathComponent("Results/" + url.lastPathComponent)
        let result = ["ok": error == nil ? "true" : "false", "error": error ?? ""]
        do {
            try protectedAtomicWrite(JSONEncoder().encode(result), to: destination)
            try FileManager.default.removeItem(at: url)
        } catch { NSLog("Harborleaf Finder command result unavailable") }
    }
}
