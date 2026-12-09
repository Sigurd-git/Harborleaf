import HarborleafCore
import CryptoKit
import Foundation

struct FinderState: Codable, Equatable {
    struct Mount: Equatable {
        let root: String
        let badges: [String: String]
        let summary: String
    }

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
        make(mounts(snapshots), language: HarborleafLanguage.selected.resolved.rawValue)
    }

    static func mounts(_ snapshots: [UUID: MountSnapshot], badges: [UUID: [String: String]]? = nil) -> [UUID: Mount] {
        var mounts: [UUID: Mount] = [:]
        for (id, snapshot) in snapshots {
            guard snapshot.engineVersion >= 2, snapshot.phase == .mounted,
                  let root = normalizedPath(snapshot.mountPath), root != "/" else { continue }
            mounts[id] = Mount(root: root, badges: badges.map { $0[id] ?? [:] } ?? snapshot.badges, summary: summary(snapshot))
        }
        return mounts
    }

    static func make(_ mounts: [UUID: Mount], language: String) -> FinderState {
        var state = FinderState(roots: [], badges: [:])
        state.language = language
        var summaries: [String: String] = [:]
        let validBadges = Set(["ready", "downloading", "online", "pending", "conflict", "error"])
        for id in mounts.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let mount = mounts[id] else { continue }
            let root = mount.root
            state.roots.append(root)
            summaries[root] = mount.summary
            var badges: [String: String] = [:]
            for relative in mount.badges.keys.sorted() {
                guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains(".."),
                      let badge = mount.badges[relative], validBadges.contains(badge),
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
        ConnectionPresentation.finderSummary(snapshot)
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

actor FinderBridge {
    nonisolated static let group = "group.com.sigurd.harborleaf"
    nonisolated static var available: Bool {
        Bundle.main.object(forInfoDictionaryKey: "HarborleafFinderIntegrationAuthorized") as? Bool == true
    }
    nonisolated static let denialKey = "finderBridgePermissionDenied"
    private let authorized: Bool
    private let preferences: UserDefaults
    private let resolveContainer: () -> URL?
    private var suspended: Bool
    private var cachedContainer: URL?
    private var container: URL? {
        guard authorized, !suspended else { return nil }
        if let cachedContainer { return cachedContainer }
        guard let url = resolveContainer() else { suspend(); return nil }
        cachedContainer = url
        return url
    }
    private var lastMounts: [UUID: FinderState.Mount] = [:]
    private var lastState: FinderState?
    var requestedBadges: [UUID: [String: String]]?
    private var lastPublished = Date.distantPast
    /// The extension treats a snapshot older than a minute as a stopped app.
    nonisolated static let heartbeat: TimeInterval = 10

    init(authorized: Bool = FinderBridge.available, preferences: UserDefaults = .standard,
         resolveContainer: @escaping () -> URL? = { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: FinderBridge.group) }) {
        self.authorized = authorized
        self.preferences = preferences
        self.resolveContainer = resolveContainer
        suspended = authorized && preferences.bool(forKey: Self.denialKey)
    }

    func resume() {
        guard authorized else { return }
        preferences.removeObject(forKey: Self.denialKey)
        suspended = false
        cachedContainer = nil
        lastPublished = .distantPast
    }

    private func suspend() {
        suspended = true
        cachedContainer = nil
        preferences.set(true, forKey: Self.denialKey)
    }

    // A missing request directory is ordinary. TCC refusal must survive relaunch.
    private func access<T>(_ work: () throws -> T) -> T? {
        guard authorized, !suspended else { return nil }
        do { return try work() }
        catch {
            var cause: NSError? = error as NSError
            while let e = cause {
                if (e.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(e.code)) ||
                    (e.domain == NSCocoaErrorDomain && [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(e.code)) {
                    suspend()
                    break
                }
                cause = e.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            return nil
        }
    }

    func setRequestedBadges(_ result: [UUID: [String: String]]) { requestedBadges = result }

    func publish(_ snapshots: [UUID: MountSnapshot], now: Date = Date()) {
        guard let file = container?.appendingPathComponent("finderSnapshot.json") else { return }
        let mounts = FinderState.mounts(snapshots, badges: requestedBadges)
        let language = HarborleafLanguage.selected.resolved.rawValue
        let due = now.timeIntervalSince(lastPublished) >= Self.heartbeat
        let repair = !due && access({ try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile }) != true
        let state: FinderState
        if let lastState, mounts == lastMounts, lastState.language == language {
            guard due || repair else { return }
            state = lastState
        } else {
            state = FinderState.make(mounts, language: language)
            if state == lastState && !due && !repair {
                lastMounts = mounts
                return
            }
        }
        var timestamped = state
        timestamped.publishedAt = now.timeIntervalSince1970
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(timestamped) else { return }
        guard access({ try data.write(to: file, options: .atomic) }) != nil else { return }
        lastMounts = mounts
        lastState = state
        lastPublished = now
    }

    func requestedPaths(now: Date = Date()) -> [String] {
        guard let directory = container?.appendingPathComponent("BadgeRequests"),
              let files = access({ try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }) else { return [] }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var paths: Set<String> = []
        for url in files where url.pathExtension == "json" && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil {
            guard let info = access({ try url.resourceValues(forKeys: keys) }), info.isRegularFile == true, info.isSymbolicLink == false,
                  let modified = info.contentModificationDate else { continue }
            let age = now.timeIntervalSince(modified)
            if age > 86_400 { _ = access { try FileManager.default.removeItem(at: url) }; continue }
            guard (-5...20).contains(age), (info.fileSize ?? 0) <= 262_144,
                  let data = self.access({ try Data(contentsOf: url) }), data.count <= 262_144,
                  let batch = try? JSONDecoder().decode([String].self, from: data), batch.count <= 1024 else { continue }
            for path in batch where !path.contains("\\") && !path.contains("\n") && !path.contains("\r") &&
                path.utf8.count <= 4096 && FinderState.normalizedPath(path) == path {
                paths.insert(path)
                if paths.count >= 2048 { return paths.sorted() }
            }
        }
        return suspended ? [] : paths.sorted()
    }

    func commands() -> [(URL, FinderCommand)] {
        guard let directory = container?.appendingPathComponent("Commands"),
              let files = access({ try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) }) else { return [] }
        let commands = files.sorted { $0.lastPathComponent < $1.lastPathComponent }.lazy.compactMap { url -> (URL, FinderCommand)? in
            guard url.pathExtension == "json",
                  let metadata = self.access({ try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) }),
                  metadata.isRegularFile == true, metadata.isSymbolicLink == false,
                  let size = metadata.fileSize, size <= 1_048_576,
                  let data = self.access({ try Data(contentsOf: url) }), data.count <= 1_048_576,
                  let command = try? JSONDecoder().decode(FinderCommand.self, from: data), command.version == 1,
                  UUID(uuidString: command.id) != nil, url.deletingPathExtension().lastPathComponent == command.id,
                  ["pin", "unpin", "evict", "sync", "delete", "trash"].contains(command.action),
                  !command.paths.isEmpty, command.paths.count <= 256,
                  command.paths.allSatisfy({ FinderState.normalizedPath($0) == $0 }) else { return nil }
            return (url, command)
        }
        let batch = Array(commands.prefix(32))
        return suspended ? [] : batch
    }

    func finish(_ url: URL, error: String?) {
        guard let container else { return }
        let destination = container.appendingPathComponent("Results/" + url.lastPathComponent)
        let result = ["ok": error == nil ? "true" : "false", "error": error ?? ""]
        _ = access {
            try protectedAtomicWrite(JSONEncoder().encode(result), to: destination)
            try FileManager.default.removeItem(at: url)
        }
    }
}
