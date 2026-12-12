import HarborleafCore
import Foundation

@main
enum HostSnapshotChecks {
    @MainActor static func main() async throws {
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
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
        let container = fixture.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = container.appendingPathComponent("Commands")
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: container) }
        let snapshotFile = container.appendingPathComponent("finderSnapshot.json")
        try await checkAuthorization(snapshots, container: container)
        try await checkWriteDenial(snapshots, parent: fixture.deletingLastPathComponent())

        let suite = "com.sigurd.harborleaf.tests.finder." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let bridge = FinderBridge(authorized: true, preferences: preferences, resolveContainer: { container })
        func published() throws -> (FinderState, Data) {
            var value = try JSONDecoder().decode(FinderState.self, from: Data(contentsOf: snapshotFile))
            try require(value.publishedAt != nil, "published snapshot is timestamped")
            value.publishedAt = nil
            return (value, try encoder.encode(value))
        }
        let start = Date()
        await bridge.publish(snapshots, now: start)
        let written = try Data(contentsOf: snapshotFile)
        try require(try published().1 == first, "publisher writes the expected state to the shared JSON file")
        try require(preferences.object(forKey: "finderSnapshot") == nil, "publisher does not use shared defaults for snapshot data")
        try written.write(to: fixture, options: .atomic)

        await bridge.publish(snapshots, now: start.addingTimeInterval(FinderBridge.heartbeat - 1))
        try require(try Data(contentsOf: snapshotFile) == written, "unchanged state is not rewritten before the heartbeat is due")
        await bridge.publish(snapshots, now: start.addingTimeInterval(FinderBridge.heartbeat))
        try require(try Data(contentsOf: snapshotFile) != written && published().1 == first,
                    "heartbeat refreshes the timestamp of unchanged state")
        try fileManager.removeItem(at: snapshotFile)
        await bridge.publish(snapshots, now: start.addingTimeInterval(FinderBridge.heartbeat + 1))
        try require(try published().1 == first, "publisher repairs a removed shared snapshot even without state changes")
        let requests = container.appendingPathComponent("BadgeRequests")
        try FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
        let requested = root + "/nested"
        let activeRequest = requests.appendingPathComponent(UUID().uuidString + ".json")
        try encoder.encode([requested, requested, root + "/../escaped"]).write(to: activeRequest)
        let expiredRequest = requests.appendingPathComponent(UUID().uuidString + ".json")
        try encoder.encode([root + "/expired"]).write(to: expiredRequest)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: expiredRequest.path)
        try require(await bridge.requestedPaths() == [requested], "badge requests only return fresh, canonical and deduplicated paths")
        await bridge.setRequestedBadges([id: ["nested": "conflict"]])
        await bridge.publish(snapshots)
        let requestedState = try published().0
        try require(requestedState.roots == [root] && requestedState.badges == [requested: "conflict"],
                    "publisher retains mount registration and replaces unrequested badges")
        await bridge.publish([:])
        let revoked = try JSONDecoder().decode(FinderState.self, from: Data(contentsOf: snapshotFile))
        try require(revoked.roots.isEmpty && revoked.badges.isEmpty, "unmount publishes empty authority and badge set")
        for index in 0..<40 {
            try Data("invalid".utf8).write(to: directory.appendingPathComponent(String(format: "000-%03d.json", index)))
        }
        let commandID = UUID().uuidString
        let command = ["version": 1, "id": commandID, "action": "pin", "paths": [root + "/nested"]] as [String: Any]
        try JSONSerialization.data(withJSONObject: command).write(to: directory.appendingPathComponent(commandID + ".json"))
        let commands = await bridge.commands()
        try require(commands.count == 1 && commands[0].1.paths == [root + "/nested"], "invalid queue files cannot starve later valid commands")
        await bridge.finish(commands[0].0, error: nil)
        let remaining = await bridge.commands()
        try require(remaining.isEmpty && fileManager.fileExists(atPath: container.appendingPathComponent("Results/" + commandID + ".json").path),
                    "completed command records result before queue removal")
        let trashID = UUID().uuidString
        let trash = ["version": 1, "id": trashID, "action": "trash", "paths": [root + "/nested"]] as [String: Any]
        try JSONSerialization.data(withJSONObject: trash).write(to: directory.appendingPathComponent(trashID + ".json"))
        let legacyCommands = await bridge.commands()
        try require(legacyCommands.count == 1 && legacyCommands[0].1.action == "trash", "old trash requests remain readable only to report rejection, never converted to delete")
        await bridge.finish(legacyCommands[0].0, error: "回收站已停用")
        let deleteID = UUID().uuidString
        let deletion = ["version": 1, "id": deleteID, "action": "delete", "paths": [root + "/nested", root + "/other"]] as [String: Any]
        try JSONSerialization.data(withJSONObject: deletion).write(to: directory.appendingPathComponent(deleteID + ".json"))
        let parsed = await bridge.commands()[0].1
        let retry = await bridge.commands()[0].1
        try require(parsed.action == "delete" && parsed.operationID(for: root + "/nested") == retry.operationID(for: root + "/nested"), "delete retry retains durable per-path operation ID")
        try require(parsed.operationID(for: root + "/nested") != parsed.operationID(for: root + "/other"), "multi-selection uses a distinct ID for each path")
        print("PASS host wire and isolated preferences/queue checks; production group untouched")
    }

    private static let deniedKey = "finderBridgePermissionDenied"

    @MainActor private static func checkAuthorization(_ snapshots: [UUID: MountSnapshot], container: URL) async throws {
        let suite = "com.sigurd.harborleaf.tests.finder.authorization." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let snapshotFile = container.appendingPathComponent("finderSnapshot.json")
        let resolver = Resolver(nil)

        let disabled = FinderBridge(authorized: false, preferences: preferences, resolveContainer: { resolver.resolve() })
        await disabled.resume()
        await disabled.publish(snapshots)
        let disabledCommands = await disabled.commands()
        let disabledPaths = await disabled.requestedPaths()
        try require(disabledCommands.isEmpty && disabledPaths.isEmpty && resolver.calls.isEmpty &&
                    !preferences.bool(forKey: deniedKey) && !FileManager.default.fileExists(atPath: snapshotFile.path),
                    "disabled Finder bridge remains inert during polling and explicit resume")

        let bridge = FinderBridge(authorized: true, preferences: preferences, resolveContainer: { resolver.resolve() })
        try require(resolver.calls.isEmpty, "authorized Finder bridge resolves its container lazily")
        await bridge.publish(snapshots)
        let deniedCommands = await bridge.commands()
        let deniedPaths = await bridge.requestedPaths()
        await bridge.publish(snapshots)
        try require(deniedCommands.isEmpty && deniedPaths.isEmpty && resolver.calls == [false] &&
                    preferences.bool(forKey: deniedKey) && !FileManager.default.fileExists(atPath: snapshotFile.path),
                    "unavailable container resolves off the main thread once and latches refusal")

        let relaunchedPreferences = UserDefaults(suiteName: suite)!
        let available = Resolver(container)
        let relaunched = FinderBridge(authorized: true, preferences: relaunchedPreferences, resolveContainer: { available.resolve() })
        await relaunched.publish(snapshots)
        let persistedCommands = await relaunched.commands()
        let persistedPaths = await relaunched.requestedPaths()
        try require(persistedCommands.isEmpty && persistedPaths.isEmpty && available.calls.isEmpty &&
                    !FileManager.default.fileExists(atPath: snapshotFile.path),
                    "a fresh bridge honors prior refusal without trying container access")
        await relaunched.resume()
        try require(available.calls.isEmpty && !relaunchedPreferences.bool(forKey: deniedKey), "resume clears refusal and waits for an actual operation")
        await relaunched.publish(snapshots)
        try require(available.calls == [false] && FileManager.default.fileExists(atPath: snapshotFile.path),
                    "explicit resume restores off-main publication when access is available")
        try FileManager.default.removeItem(at: snapshotFile)
    }

    @MainActor private static func checkWriteDenial(_ snapshots: [UUID: MountSnapshot], parent: URL) async throws {
        let suite = "com.sigurd.harborleaf.tests.finder.permission." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let container = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: container, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        defer {
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: container.path)
            try? fileManager.removeItem(at: container)
        }
        let resolver = Resolver(container)
        let bridge = FinderBridge(authorized: true, preferences: preferences, resolveContainer: { resolver.resolve() })
        let snapshotFile = container.appendingPathComponent("finderSnapshot.json")
        await bridge.publish(snapshots)
        try require(preferences.bool(forKey: deniedKey) && !fileManager.fileExists(atPath: snapshotFile.path),
                    "real local write permission failure latches refusal and leaves no partial snapshot")
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: container.path)
        await bridge.publish(snapshots)
        try require(resolver.calls == [false] && !fileManager.fileExists(atPath: snapshotFile.path),
                    "restoring file permissions alone does not resume automatic polling")
        await bridge.resume()
        await bridge.publish(snapshots)
        try require(fileManager.fileExists(atPath: snapshotFile.path), "explicit resume retries the repaired directory")
    }

    private final class Resolver: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Bool] = []
        private let container: URL?

        init(_ container: URL?) {
            self.container = container
        }

        var calls: [Bool] {
            lock.withLock { storage }
        }

        func resolve() -> URL? {
            lock.withLock { storage.append(Thread.isMainThread) }
            return container
        }
    }

    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw NSError(domain: "HostSnapshotChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
        print("PASS \(message)")
    }
}
