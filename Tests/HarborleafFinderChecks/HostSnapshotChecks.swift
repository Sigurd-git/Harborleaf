import HarborleafCore
import Foundation

@main
enum HostSnapshotChecks {
    @MainActor static func main() throws {
        let root = "/example/Harborleaf Space/中文"
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let snapshots = [id: MountSnapshot(phase: .mounted, mountPath: root + "//./", badges: [
            "": "ready", "nested/file%name.txt": "online", "nested/./pending.txt": "pending",
            "../outside.txt": "ready", "/absolute.txt": "ready", "bad\0name": "error", "unknown.txt": "unknown"
        ], engineVersion: 2)]
        let state = FinderState.make(snapshots)
        try require(state.roots == [root], "host roots normalize before joining")
        try require(state.badges == [root: "pending", root + "/nested/file%name.txt": "online",
                                    root + "/nested/pending.txt": "pending"], "host filters escaped/invalid badge paths; a waiting upload marks its enclosing root")
        let rolled = FinderState.rolledUp([root: "ready", root + "/a": "online", root + "/a/b": "ready",
                                           root + "/a/b/c.txt": "error", root + "/a/d.txt": "pending",
                                           root + "/e": "ready", root + "/e/f.txt": "conflict",
                                           root + "/g": "ready", root + "/g/.DS_Store": "online"], root: root)
        try require(rolled[root] == "conflict" && rolled[root + "/a"] == "error" && rolled[root + "/a/b"] == "error" &&
                    rolled[root + "/e"] == "conflict" && rolled[root + "/g"] == "ready" && rolled[root + "-outside"] == nil,
                    "ordinary errors and conflicts roll up, and ignored metadata does not change its parent badge")
        try require(state.summaries?[root]?.isEmpty == false && state.publishedAt == nil,
                    "each root carries a status line; pure state has no timestamp")
        let ready = MountSnapshot(phase: .mounted, mountPath: root, online: true, engineVersion: 2)
        try require(FinderState.summary(ready).contains("全部已同步"), "an online clean connection is reported synced")
        var hiddenWrite = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ready)) as! [String: Any]
        hiddenWrite["unfilteredLocalChanges"] = true
        let pending = try JSONDecoder().decode(MountSnapshot.self, from: JSONSerialization.data(withJSONObject: hiddenWrite))
        try require(pending.hasLocalChanges && pending.queued == 0 && !FinderState.summary(pending).contains("全部已同步"),
                    "a write omitted from transfer counts prevents a fully synced claim")
        let filtered = FinderState.make([
            UUID(): MountSnapshot(phase: .disconnected, mountPath: root, engineVersion: 2),
            UUID(): MountSnapshot(phase: .mounted, mountPath: root, engineVersion: 1),
            UUID(): MountSnapshot(phase: .mounted, mountPath: "relative", engineVersion: 2),
            UUID(): MountSnapshot(phase: .mounted, mountPath: "/", engineVersion: 2)
        ])
        try require(filtered.roots.isEmpty && filtered.badges.isEmpty, "only valid mounted offline roots publish")
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let first = try encoder.encode(state)
        let second = try encoder.encode(FinderState.make(snapshots))
        try require(first == second, "identical state yields stable JSON Data")
        try first.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)

        let suite = "com.sigurd.harborleaf.tests.finder." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = URL(fileURLWithPath: CommandLine.arguments[1]).deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let directory = container.appendingPathComponent("Commands")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bridge = FinderBridge(defaults: defaults, container: container)
        func published() throws -> (FinderState, Data) {
            let data = defaults.data(forKey: "finderSnapshot") ?? Data()
            var value = try JSONDecoder().decode(FinderState.self, from: data)
            let time = value.publishedAt
            value.publishedAt = nil
            try require(time != nil, "published snapshot is timestamped")
            return (value, try encoder.encode(value))
        }
        let start = Date()
        bridge.publish(snapshots, now: start)
        try require(try published().1 == first, "publisher writes actual JSON Data")
        let written = defaults.data(forKey: "finderSnapshot")
        bridge.publish(snapshots, now: start.addingTimeInterval(FinderBridge.heartbeat - 1))
        try require(defaults.data(forKey: "finderSnapshot") == written, "unchanged state is not rewritten before the heartbeat is due")
        bridge.publish(snapshots, now: start.addingTimeInterval(FinderBridge.heartbeat))
        try require(defaults.data(forKey: "finderSnapshot") != written && (try published().1) == first,
                    "heartbeat refreshes the timestamp of unchanged state")
        defaults.removeObject(forKey: "finderSnapshot")
        bridge.publish(snapshots, now: start.addingTimeInterval(FinderBridge.heartbeat + 1))
        try require(try published().1 == first, "publisher repairs a removed shared snapshot even without state changes")
        let requests = container.appendingPathComponent("BadgeRequests")
        try FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
        let requested = root + "/nested"
        let activeRequest = requests.appendingPathComponent(UUID().uuidString + ".json")
        try encoder.encode([requested, requested, root + "/../escaped"]).write(to: activeRequest)
        let expiredRequest = requests.appendingPathComponent(UUID().uuidString + ".json")
        try encoder.encode([root + "/expired"]).write(to: expiredRequest)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: expiredRequest.path)
        try require(bridge.requestedPaths() == [requested], "badge requests only return fresh, canonical and deduplicated paths")
        bridge.requestedBadges = [id: ["nested": "conflict"]]
        bridge.publish(snapshots)
        let requestedState = try published().0
        try require(requestedState.roots == [root] && requestedState.badges == [requested: "conflict"],
                    "publisher retains mount registration and replaces unrequested badges")
        bridge.publish([:])
        let revoked = try JSONDecoder().decode(FinderState.self, from: defaults.data(forKey: "finderSnapshot")!)
        try require(revoked.roots.isEmpty && revoked.badges.isEmpty, "unmount publishes empty authority and badge set")
        for index in 0..<40 {
            try Data("invalid".utf8).write(to: directory.appendingPathComponent(String(format: "000-%03d.json", index)))
        }
        let commandID = UUID().uuidString
        let command = ["version": 1, "id": commandID, "action": "pin", "paths": [root + "/nested"]] as [String: Any]
        try JSONSerialization.data(withJSONObject: command).write(to: directory.appendingPathComponent(commandID + ".json"))
        let commands = bridge.commands()
        try require(commands.count == 1 && commands[0].1.paths == [root + "/nested"], "invalid queue files cannot starve later valid commands")
        bridge.finish(commands[0].0, error: nil)
        try require(bridge.commands().isEmpty && FileManager.default.fileExists(atPath: container.appendingPathComponent("Results/" + commandID + ".json").path),
                    "completed command records result before queue removal")
        let trashID = UUID().uuidString
        let trash = ["version": 1, "id": trashID, "action": "trash", "paths": [root + "/nested"]] as [String: Any]
        try JSONSerialization.data(withJSONObject: trash).write(to: directory.appendingPathComponent(trashID + ".json"))
        try require(bridge.commands().count == 1 && bridge.commands()[0].1.action == "trash", "old trash requests remain readable only to report rejection, never converted to delete")
        bridge.finish(bridge.commands()[0].0, error: "回收站已停用")
        let deleteID = UUID().uuidString
        let deletion = ["version": 1, "id": deleteID, "action": "delete", "paths": [root + "/nested", root + "/other"]] as [String: Any]
        try JSONSerialization.data(withJSONObject: deletion).write(to: directory.appendingPathComponent(deleteID + ".json"))
        let parsed = bridge.commands()[0].1
        try require(parsed.action == "delete" && parsed.operationID(for: root + "/nested") == bridge.commands()[0].1.operationID(for: root + "/nested"), "delete retry retains durable per-path operation ID")
        try require(parsed.operationID(for: root + "/nested") != parsed.operationID(for: root + "/other"), "multi-selection uses a distinct ID for each path")
        print("PASS host wire and isolated preferences/queue checks; production group untouched")
    }

    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw NSError(domain: "HostSnapshotChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
        print("PASS \(message)")
    }
}
