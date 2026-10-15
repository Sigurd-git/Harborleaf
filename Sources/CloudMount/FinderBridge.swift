import CloudMountCore
import CryptoKit
import Foundation

struct FinderState: Codable {
    var roots: [String]
    var badges: [String: String]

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
        let validBadges = Set(["ready", "downloading", "online", "pending", "conflict", "error"])
        for id in snapshots.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let snapshot = snapshots[id], snapshot.engineVersion >= 2, snapshot.phase == .mounted,
                  let root = normalizedPath(snapshot.mountPath), root != "/" else { continue }
            state.roots.append(root)
            for relative in snapshot.badges.keys.sorted() {
                guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains(".."),
                      let badge = snapshot.badges[relative], validBadges.contains(badge),
                      let path = normalizedPath(root + "/" + relative),
                      path == root || path.hasPrefix(root + "/") else { continue }
                state.badges[path] = badge
            }
        }
        state.roots = Array(Set(state.roots)).sorted()
        return state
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
    nonisolated static let group = "group.com.sigurd.cloudmount"
    private let defaults: UserDefaults?
    private(set) var container: URL?
    private var lastData: Data?

    init(defaults: UserDefaults? = UserDefaults(suiteName: FinderBridge.group),
         container: URL? = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: FinderBridge.group)) {
        self.defaults = defaults
        self.container = container
    }

    func publish(_ snapshots: [UUID: MountSnapshot]) {
        let state = FinderState.make(snapshots)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        guard let defaults, let data = try? encoder.encode(state),
              data != lastData || defaults.data(forKey: "finderSnapshot") != data else { return }
        defaults.set(data, forKey: "finderSnapshot")
        lastData = data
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
        } catch { NSLog("CloudMount Finder command result unavailable") }
    }
}
