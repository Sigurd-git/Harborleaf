import AppKit
import ObjectiveC
import Darwin

// Compile this test executable with -module-name Sheru to exercise the same
// reflected RemoteNode type name as the exact, verified host binary.
struct FavoriteDragProvider { let id: String }
struct RemoteNode {
    let provider: FavoriteDragProvider
    let path: String
    let isDirectory: Bool
}
private struct DragFileNode {
    let localURL: URL
    let isDirectory: Bool
}

private final class DragSidebarItem: NSObject {
    let children: [DragSidebarItem]
    init(children: [DragSidebarItem] = []) { self.children = children }
}
private final class DragSidebar: NSObject {
    let favoritesGroup: DragSidebarItem
    init(_ group: DragSidebarItem) { favoritesGroup = group }
}
private class DragListBase: NSObject {
    @objc func outlineView(_ view: NSOutlineView, pasteboardWriterForItem item: AnyObject) -> AnyObject? { nil }
}
private final class DragList: DragListBase {}
private final class DragGrid: NSObject {}
private final class DragHookSidebar: NSObject {
    @objc func viewDidLoad() {}
    @objc func outlineView(_ view: NSOutlineView, validateDrop info: AnyObject, proposedItem item: AnyObject?, proposedChildIndex index: Int) -> UInt { 17 }
    @objc func outlineView(_ view: NSOutlineView, acceptDrop info: AnyObject, item: AnyObject?, childIndex index: Int) -> Bool { true }
}

@main
struct NativeFavoritesDragTests {
    static func main() throws {
        var checks = 0
        func check(_ value: Bool, _ message: String) throws {
            guard value else { throw bridgeError("FAIL: " + message) }; checks += 1
        }
        // /var and /tmp are system symlinks; use a local, non-aliased parent
        // because the production validator intentionally rejects symlinks.
        let root = URL(fileURLWithPath: "/Users/Shared", isDirectory: true).appendingPathComponent("cloudmount-drag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder/child", isDirectory: true), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file.txt", isDirectory: false)
        try Data("fixture".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link", isDirectory: false).path, withDestinationPath: "folder")
        var filesystem = statfs()
        guard statfs(root.path, &filesystem) == 0 else { throw bridgeError("fixture statfs failed") }
        let generation = "\(filesystem.f_fsid.val.0):\(filesystem.f_fsid.val.1)"
        let mount = NativeMount(mountID: UUID(), root: root.path, readOnly: false, state: "mounted")
        let localRoot = DragFileNode(localURL: root, isDirectory: true)
        let localFolder = DragFileNode(localURL: root.appendingPathComponent("folder", isDirectory: true), isDirectory: true)
        try check(NativeBadges.target(localRoot, mounts: [mount]) == NativeBadgeTarget(mountID: mount.mountID, path: ""), "local FileNode mount root maps to UUID and empty relative path")
        try check(NativeBadges.target(localFolder, mounts: [mount]) == NativeBadgeTarget(mountID: mount.mountID, path: "folder"), "local FileNode folder maps to stable relative path")
        try check(NativeFavorites.accepts([localRoot, localFolder]), "local root and child directory are favoritable")
        try check(!NativeFavorites.accepts([DragFileNode(localURL: file, isDirectory: false)]), "local file is not captured for favorite dragging")
        let remoteRoot = RemoteNode(provider: FavoriteDragProvider(id: "cloudmount"), path: mount.mountID.uuidString, isDirectory: true)
        let remoteFolder = RemoteNode(provider: remoteRoot.provider, path: mount.mountID.uuidString + "/folder", isDirectory: true)
        try check(String(reflecting: type(of: remoteRoot)) == "Sheru.RemoteNode", "test uses the real reflected remote node type name")
        try check(NativeBadges.target(remoteRoot, mounts: [mount]) == NativeBadgeTarget(mountID: mount.mountID, path: ""), "aggregate RemoteNode root maps to UUID and empty relative path")
        try check(NativeBadges.target(remoteFolder, mounts: [mount]) == NativeBadgeTarget(mountID: mount.mountID, path: "folder"), "aggregate RemoteNode child maps to stable relative path")
        try check(NativeFavorites.accepts([remoteRoot, remoteFolder]), "aggregate directories are favoritable")
        try check(NativeBadges.target(RemoteNode(provider: FavoriteDragProvider(id: "sftp"), path: "folder", isDirectory: true), mounts: [mount]) == nil, "unrelated connector is not captured")
        try check(NativeBadges.target(RemoteNode(provider: remoteRoot.provider, path: mount.mountID.uuidString + "/../escape", isDirectory: true), mounts: [mount]) == nil, "aggregate traversal is rejected")
        try check(!NativeFavorites.accepts([RemoteNode(provider: remoteRoot.provider, path: mount.mountID.uuidString + "/file.txt", isDirectory: false)]), "remote file is not captured for favorite dragging")
        func selection(_ path: String, mount value: NativeMount? = nil, generation stamp: String? = nil) -> NativeSelection {
            var result = NativeSelection(mount: value ?? mount, paths: [path])
            result.generation = stamp ?? generation; result.directoriesOnly = true
            return result
        }
        let tickets = NativeFavoritesDragTickets(), source = NSObject(), otherSource = NSObject()
        guard let token = tickets.issue(selection("folder"), source: source, now: 100) else { throw bridgeError("issue failed") }
        func resolve(_ values: [String], source origin: AnyObject? = source, mounts: [NativeMount]? = nil,
                     now: TimeInterval = 101, stamp: String? = generation) -> NativeSelection? {
            tickets.selection(tokens: values, source: origin, mounts: mounts ?? [mount], now: now, generation: { _ in stamp })
        }
        try check(resolve([token]) == selection("folder"), "in-process directory token resolves UUID/path/generation")
        try check(resolve([UUID().uuidString]) == nil, "unissued external payload rejected")
        try check(resolve([mount.root + "/folder"]) == nil, "absolute path payload rejected")
        try check(resolve([token], source: nil) == nil, "external drag without local source rejected")
        try check(resolve([token], source: otherSource) == nil, "foreign local source cannot replay token")
        try check(resolve([token, token]) == nil, "duplicate token rejected")
        try check(resolve([token], now: 145) == nil, "expired token rejected")
        try check(resolve([token], now: 99) == nil, "invalid clock rejected")
        try check(resolve([token], stamp: "stale") == nil, "stale generation rejected")
        try check(resolve([token], stamp: nil) == nil, "unmounted root rejected without stat")
        try check(resolve([token], mounts: []) == nil, "disconnected mount rejected")
        let relocated = NativeMount(mountID: mount.mountID, root: root.path + "-moved", readOnly: false, state: "mounted")
        try check(resolve([token], mounts: [relocated]) == nil, "same UUID with changed root rejected")
        let other = NativeMount(mountID: UUID(), root: root.path + "-other", readOnly: false, state: "mounted")
        guard let second = tickets.issue(selection("folder/child"), source: source, now: 100),
              let foreign = tickets.issue(selection("folder", mount: other), source: source, now: 100) else { throw bridgeError("issue batch failed") }
        try check(resolve([token, second])?.paths == ["folder", "folder/child"], "directory batch retains stable paths")
        try check(resolve([token, foreign], mounts: [mount, other]) == nil, "mixed mount batch rejected atomically")
        var regularFile = selection("file.txt"); regularFile.directoriesOnly = false
        try check(tickets.issue(regularFile, source: source, now: 100) == nil, "file nodes never receive directory tokens")
        try check(tickets.issue(selection("../escape"), source: source, now: 100) == nil, "path traversal rejected")
        try check(tickets.issue(selection(".cloudmount-internal"), source: source, now: 100) == nil, "reserved internal path rejected")
        try check(tickets.issue(selection("folder", generation: ""), source: source, now: 100) == nil, "missing generation rejected")
        try check(resolve(Array(repeating: token, count: 257)) == nil, "oversized batch rejected")
        weak var released: NSObject?
        var transient: NSObject? = NSObject(); released = transient
        let releasedToken = tickets.issue(selection("folder"), source: transient!, now: 100)!
        transient = nil
        try check(released == nil && resolve([releasedToken], source: NSObject()) == nil, "tickets do not retain source views")
        tickets.consume([token]); try check(resolve([token]) == nil, "accepted token cannot replay")
        tickets.clear(); try check(resolve([second]) == nil, "clear invalidates all outstanding tokens")

        let child = DragSidebarItem(), unrelated = DragSidebarItem()
        let group = DragSidebarItem(children: [child]), sidebar = DragSidebar(group)
        try check(NativeFavoritesDrag.isFavoritesDestination(controller: sidebar, item: group), "favorites header accepted by identity")
        try check(NativeFavoritesDrag.isFavoritesDestination(controller: sidebar, item: child), "favorite row accepted by membership")
        try check(!NativeFavoritesDrag.isFavoritesDestination(controller: sidebar, item: unrelated), "unrelated sidebar row not intercepted")
        try check(!NativeFavoritesDrag.isFavoritesDestination(controller: sidebar, item: nil), "outline root not intercepted")
        try check(!NativeFavoritesDrag.isFavoritesDestination(controller: NSObject(), item: group), "unknown sidebar layout rejected")

        try NativeFavoritesDragDirectory.validate(selection("folder"), generation: { _ in generation }); checks += 1
        try NativeFavoritesDragDirectory.validate(selection(""), generation: { _ in generation }); checks += 1
        try NativeFavoritesDragDirectory.validate(selection("folder/child"), generation: { _ in generation }); checks += 1
        func rejects(_ value: NativeSelection) -> Bool {
            do { try NativeFavoritesDragDirectory.validate(value, generation: { _ in generation }); return false } catch { return true }
        }
        try check(rejects(selection("file.txt")), "regular file rejected even with forged directory flag")
        try check(rejects(selection("link")), "symlink directory leaf rejected")
        try check(rejects(selection("link/child")), "symlink intermediate component rejected")
        try check(rejects(selection("missing")), "missing folder rejected")
        try check(rejects(selection("../escape")), "validation rejects traversal")
        try check(rejects(selection("folder", generation: "stale")), "validation rejects stale snapshot before metadata")
        let linkedRoot = root.appendingPathComponent("link", isDirectory: true)
        let aliasMount = NativeMount(mountID: mount.mountID, root: linkedRoot.path, readOnly: false, state: "mounted")
        try check(rejects(selection("child", mount: aliasMount)), "mount root symlink rejected")
        let nested = NativeMount(mountID: mount.mountID, root: linkedRoot.appendingPathComponent("child", isDirectory: true).path, readOnly: false, state: "mounted")
        try check(rejects(selection("", mount: nested)), "mount root ancestor symlink rejected")
        var calls = 0
        do {
            try NativeFavoritesDragDirectory.validate(selection("folder"), generation: { _ in calls += 1; return calls == 1 ? generation : "changed" })
            throw bridgeError("FAIL: generation changed during validation")
        } catch { try check(calls == 2, "generation rechecked after directory walk") }
        let readonly = NativeMount(mountID: mount.mountID, root: mount.root, readOnly: true, state: "mounted")
        try NativeFavoritesDragDirectory.validate(selection("folder", mount: readonly), generation: { _ in generation }); checks += 1
        try check(try Data(contentsOf: file) == Data("fixture".utf8), "validation never modifies contents")

        let suite = "CloudMount.NativeFavoritesDragTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["/existing/native"], forKey: NativeFavorites.pathsKey)
        defaults.set(["/existing/native": "Keep label"], forKey: "SheruFavoriteLabels")
        var notifications = 0
        NativeFavorites.change(selection("folder"), remove: false, defaults: defaults, notify: { notifications += 1 })
        NativeFavorites.change(selection("folder"), remove: false, defaults: defaults, notify: { notifications += 1 })
        try check(defaults.stringArray(forKey: NativeFavorites.pathsKey) == ["/existing/native", root.path + "/folder"], "add preserves prior favorites and deduplicates")
        try check((defaults.dictionary(forKey: NativeFavorites.linksKey) as? [String: [String: String]])?[root.path + "/folder"] == ["mountID": mount.mountID.uuidString, "path": "folder"], "add uses existing UUID relative path schema")
        try check((defaults.dictionary(forKey: "SheruFavoriteLabels") as? [String: String])?["/existing/native"] == "Keep label", "native label preserved")
        NativeFavorites.change(selection("folder"), remove: true, defaults: defaults, notify: { notifications += 1 })
        try check(defaults.stringArray(forKey: NativeFavorites.pathsKey) == ["/existing/native"] && notifications == 3, "existing remove and notification contract preserved")

        try check(NativeFavoritesDrag.operation([.copy, .generic, .move]) == .copy, "prefer copy when the source also permits generic and move")
        try check(NativeFavoritesDrag.operation(NSDragOperation(rawValue: 0x14)) == .generic, "Sheru list Generic|Move mask creates a favorite without acknowledging move")
        try check(NativeFavoritesDrag.operation(.move).isEmpty, "move-only source is rejected")
        try check(NativeFavoritesDrag.signature(class_getInstanceMethod(NSOutlineView.self, NSSelectorFromString("mouseDown:"))!, result: "v", arguments: ["@"]), "inherited AppKit mouseDown probe ABI matches")
        try check(NativeFavoritesDrag.signature(class_getInstanceMethod(NSOutlineView.self, NSSelectorFromString("canDragRowsWithIndexes:atPoint:"))!, result: "B", arguments: ["@", "{CGPoint=dd}"]), "inherited AppKit row drag gate probe ABI matches")

        let writer = NSSelectorFromString("outlineView:pasteboardWriterForItem:")
        let inherited = class_getInstanceMethod(DragListBase.self, writer)!
        let originalIMP = method_getImplementation(inherited)
        try check(NativeFavoritesDrag.signature(inherited, result: "@", arguments: ["@", "@"]), "named source writer ABI verified")
        try check(!NativeFavoritesDrag.signature(inherited, result: "B", arguments: ["@", "@"]), "wrong return ABI rejected")
        try check(!NativeFavoritesDrag.install(list: NSObject.self, grid: DragGrid.self, sidebar: DragHookSidebar.self), "unsupported layout fails before partial hooks")
        try check(NativeFavoritesDrag.install(list: DragList.self, grid: DragGrid.self, sidebar: DragHookSidebar.self), "named source/destination hook installation succeeds")
        try check(method_getImplementation(inherited) == originalIMP, "inherited base implementation left intact")
        try check(class_getInstanceMethod(DragGrid.self, NSSelectorFromString("collectionView:pasteboardWriterForItemAtIndexPath:")) != nil, "grid gains public data source writer")
        try check(NativeFavoritesDrag.install(list: DragList.self, grid: DragGrid.self, sidebar: DragHookSidebar.self), "installation is idempotent")
        print("Native favorites drag tests passed: \(checks) checks")
    }
}
