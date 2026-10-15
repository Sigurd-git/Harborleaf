import AppKit
import Foundation

@main
struct NativeActionsTests {
    static func main() throws {
        var checks = 0
        func check(_ condition: Bool, _ message: String) throws {
            guard condition else { throw bridgeError("FAIL: " + message) }
            checks += 1
        }

        let mountID = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cloudmount-actions-\(UUID().uuidString)").path
        let mount = NativeMount(mountID: mountID, root: root, readOnly: false, state: "mounted")
        let renamedRoot = root + "-renamed"
        let renamedMount = NativeMount(mountID: mountID, root: renamedRoot, readOnly: false, state: "mounted")
        let unrelatedMount = NativeMount(mountID: UUID(), root: root + "-other", readOnly: false, state: "mounted")

        let directoryNode = FavoriteNode(isDirectory: true)
        let fileNode = FavoriteNode(isDirectory: false)
        let unknownNode = UnknownFavoriteNode()
        try check(NativeFavorites.accepts([directoryNode]), "directory nodes can be favorited")
        try check(!NativeFavorites.accepts([fileNode]), "ordinary file nodes are not favoritable")
        try check(!NativeFavorites.accepts([unknownNode]), "nodes without a reflected directory flag are rejected")
        try check(!NativeFavorites.accepts([directoryNode, fileNode]), "mixed directory and file selection is rejected")

        try check(nativeValidMounts([mount]), "accept an absolute custom mount root")
        try check(nativeValidMounts([]), "accept an empty mount list")
        try check(!nativeValidMounts([mount, NativeMount(mountID: mountID, root: root + "-second", readOnly: false, state: "mounted")]), "reject duplicate mount IDs")
        try check(!nativeValidMounts([mount, NativeMount(mountID: UUID(), root: root, readOnly: false, state: "mounted")]), "reject duplicate roots")
        try check(!nativeValidMounts([mount, NativeMount(mountID: UUID(), root: root + "/nested", readOnly: false, state: "mounted")]), "reject nested roots")
        try check(!nativeValidMounts([NativeMount(mountID: UUID(), root: root + "/../escape", readOnly: false, state: "mounted")]), "reject mount path traversal")

        let suiteName = "CloudMount.NativeActionsTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else { throw bridgeError("cannot create isolated defaults suite") }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var notifications = 0
        let notify = { notifications += 1 }

        let old = root + "/existing"
        let first = NativeSelection(mount: mount, paths: ["folder/one", "folder/two"])
        defaults.set([old, "/other/kept", root + "/folder/one"], forKey: NativeFavorites.pathsKey)
        defaults.set([old: ["mountID": UUID().uuidString, "path": "existing"]], forKey: NativeFavorites.linksKey)
        defaults.set([old: "Existing label", "/other/kept": "Other label"], forKey: "SheruFavoriteLabels")
        try check(NativeFavorites.paths(first) == [root + "/folder/one", root + "/folder/two"], "map mount UUID selection to absolute paths")
        NativeFavorites.change(first, remove: false, defaults: defaults, notify: notify)
        let appended = defaults.stringArray(forKey: NativeFavorites.pathsKey) ?? []
        try check(appended == [old, "/other/kept", root + "/folder/one", root + "/folder/two"], "add while preserving existing favorites and order")
        try check(defaults.dictionary(forKey: "SheruFavoriteLabels") as? [String: String] == [old: "Existing label", "/other/kept": "Other label"], "adding favorites preserves existing labels")
        try check((defaults.dictionary(forKey: NativeFavorites.linksKey) as? [String: [String: String]])?[root + "/folder/two"] == ["mountID": mountID.uuidString, "path": "folder/two"], "persist mount identity and relative path")
        NativeFavorites.change(first, remove: false, defaults: defaults, notify: notify)
        try check(defaults.stringArray(forKey: NativeFavorites.pathsKey) == appended, "repeated add is idempotent")
        try check(NativeFavorites.contains(first, defaults: defaults), "contains recognizes the complete selection")
        let removeSelection = NativeSelection(mount: mount, paths: ["folder/one", "folder/two"])
        NativeFavorites.change(removeSelection, remove: true, defaults: defaults, notify: notify)
        try check(defaults.stringArray(forKey: NativeFavorites.pathsKey) == [old, "/other/kept"], "multi-selection removal removes exactly the selected paths")
        try check(notifications == 3, "each favorites change notifies once")

        let renamedFavorite = root + "/folder/survivor"
        defaults.set([renamedFavorite, "/other/kept"], forKey: NativeFavorites.pathsKey)
        defaults.set([renamedFavorite: ["mountID": mountID.uuidString, "path": "folder/survivor"]], forKey: NativeFavorites.linksKey)
        defaults.set([renamedFavorite: "Keep this label", "/other/kept": "Unrelated label"], forKey: "SheruFavoriteLabels")
        NativeFavorites.reconcile([renamedMount, unrelatedMount], defaults: defaults, notify: notify)
        try check(defaults.stringArray(forKey: NativeFavorites.pathsKey) == [renamedRoot + "/folder/survivor", "/other/kept"], "reconcile follows an explicitly renamed mount root")
        try check((defaults.dictionary(forKey: "SheruFavoriteLabels") as? [String: String])?[renamedRoot + "/folder/survivor"] == "Keep this label", "reconcile moves the label with its favorite")
        try check((defaults.dictionary(forKey: NativeFavorites.linksKey) as? [String: [String: String]])?[renamedRoot + "/folder/survivor"] == ["mountID": mountID.uuidString, "path": "folder/survivor"], "reconciled link keeps stable mount and relative identity")

        let disconnectedFavorite = renamedRoot + "/offline/item"
        let disconnectedLink = ["mountID": mountID.uuidString, "path": "offline/item"]
        defaults.set([disconnectedFavorite], forKey: NativeFavorites.pathsKey)
        defaults.set([disconnectedFavorite: disconnectedLink], forKey: NativeFavorites.linksKey)
        defaults.set([disconnectedFavorite: "Offline label"], forKey: "SheruFavoriteLabels")
        NativeFavorites.reconcile([unrelatedMount], defaults: defaults, notify: notify)
        try check(defaults.stringArray(forKey: NativeFavorites.pathsKey) == [disconnectedFavorite], "disconnected mount favorite remains in place")
        try check((defaults.dictionary(forKey: NativeFavorites.linksKey) as? [String: [String: String]])?[disconnectedFavorite] == disconnectedLink, "disconnected mount link remains available for reconnection")
        try check((defaults.dictionary(forKey: "SheruFavoriteLabels") as? [String: String])?[disconnectedFavorite] == "Offline label", "disconnected favorite keeps its label")

        let removedFavorite = root + "/removed"
        defaults.set([removedFavorite], forKey: NativeFavorites.pathsKey)
        defaults.set([removedFavorite: ["mountID": mountID.uuidString, "path": "removed"]], forKey: NativeFavorites.linksKey)
        defaults.set([removedFavorite: "Removed label"], forKey: "SheruFavoriteLabels")
        NativeFavorites.change(NativeSelection(mount: mount, paths: ["removed"]), remove: true, defaults: defaults, notify: notify)
        NativeFavorites.reconcile([mount], defaults: defaults, notify: notify)
        try check(defaults.stringArray(forKey: NativeFavorites.pathsKey)?.contains(removedFavorite) == false, "Sheru-native removal is not recreated by reconciliation")
        try check((defaults.dictionary(forKey: NativeFavorites.linksKey) as? [String: [String: String]])?[removedFavorite] == nil, "Sheru-native removal clears its mapping")

        let nativeRemovedFavorite = root + "/removed-in-sheru"
        let nativeRemovedLink = ["mountID": mountID.uuidString, "path": "removed-in-sheru"]
        defaults.set([nativeRemovedFavorite], forKey: NativeFavorites.pathsKey)
        defaults.set([nativeRemovedFavorite: nativeRemovedLink], forKey: NativeFavorites.linksKey)
        // Sheru's native FavoritesStore removes only its favorite path. Keep the
        // CloudMount mapping untouched to exercise reconcile's orphan cleanup.
        defaults.set([], forKey: NativeFavorites.pathsKey)
        try check((defaults.dictionary(forKey: NativeFavorites.linksKey) as? [String: [String: String]])?[nativeRemovedFavorite] == nativeRemovedLink, "fixture keeps stale CloudMount mapping after Sheru removes its path")
        NativeFavorites.reconcile([mount], defaults: defaults, notify: notify)
        try check(defaults.stringArray(forKey: NativeFavorites.pathsKey)?.contains(nativeRemovedFavorite) == false, "native Sheru removal does not reappear after reconcile")
        try check((defaults.dictionary(forKey: NativeFavorites.linksKey) as? [String: [String: String]])?[nativeRemovedFavorite] == nil, "reconcile clears mapping orphaned by native Sheru removal")

        let malformedFavorite = root + "/malformed"
        let malformedLinks: [String: [String: String]] = [
            malformedFavorite: ["mountID": "not-a-uuid", "path": "../escape"],
            root + "/truncated": ["mountID": mountID.uuidString]
        ]
        defaults.set([malformedFavorite, root + "/truncated"], forKey: NativeFavorites.pathsKey)
        defaults.set(malformedLinks, forKey: NativeFavorites.linksKey)
        NativeFavorites.reconcile([mount], defaults: defaults, notify: notify)
        try check(defaults.stringArray(forKey: NativeFavorites.pathsKey) == [malformedFavorite, root + "/truncated"], "malformed links do not index beyond favorites or corrupt their order")
        try check(defaults.dictionary(forKey: NativeFavorites.linksKey) as? [String: [String: String]] == malformedLinks, "malformed links are safely retained for user data recovery")

        for flags: NSEvent.ModifierFlags in [.command, [.command, .shift], [.command, .option], [.command, .control], []] {
            try check(NativeDeleteShortcut.matches(keyCode: 51, modifiers: flags, isRepeat: false) == (flags == .command), "delete shortcut modifier policy: \(flags.rawValue)")
        }
        try check(NativeDeleteShortcut.matches(keyCode: 51, modifiers: .command, isRepeat: false), "exact Command-Backspace matches")
        try check(!NativeDeleteShortcut.matches(keyCode: 51, modifiers: .command, isRepeat: true), "repeated Command-Backspace is ignored")
        try check(!NativeDeleteShortcut.matches(keyCode: 117, modifiers: .command, isRepeat: false), "Forward Delete does not match")

        try editingGuardChecks(check: check)

        try outlineStateChecks(mount: mount, check: check)
        try refreshChecks(mount: mount, check: check)
        print("Native actions: \(checks) checks passed")
    }

    private static func editingGuardChecks(check: (Bool, String) throws -> Void) throws {
        let controller = NSViewController()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        let editor = NSTextView(frame: content.bounds)
        content.addSubview(editor)
        controller.view = content
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentViewController = controller
        try check(NativeDeleteShortcut.textEditor(in: controller) == nil, "no field editor is reported when the responder is not editing")
        try check(!NativeDeleteShortcut.isEditing(in: controller), "controller without an active editor is not editing")
        try check(window.makeFirstResponder(editor), "in-memory window accepts the text editor as first responder")
        try check(NativeDeleteShortcut.textEditor(in: controller) === editor, "textEditor finds the active NSTextView responder")
        try check(NativeDeleteShortcut.isEditing(in: controller), "isEditing blocks actions while an NSTextView owns input")
        window.makeFirstResponder(nil)
    }

    private static func outlineStateChecks(mount: NativeMount, check: (Bool, String) throws -> Void) throws {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        scroll.hasVerticalScroller = true
        let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 320, height: 1_000))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.rowHeight = 40
        let source = OutlineFixture(mount: mount, deletedName: "delete.txt", reverse: false)
        outline.dataSource = source
        outline.delegate = source
        scroll.documentView = outline
        outline.reloadData()

        let oldGrand = source.node("grand")
        let oldParent = source.node("parent")
        let oldFolded = source.node("folded")
        let oldSurvivor = source.node("survivor.txt")
        outline.expandItem(source.root)
        outline.expandItem(oldGrand)
        outline.expandItem(oldParent)
        try check(outline.isItemExpanded(oldFolded) == false, "fixture directory starts folded")
        let survivorRow = outline.row(forItem: oldSurvivor)
        guard survivorRow >= 0 else {
            throw bridgeError("FAIL: survivor row not found before capture")
        }
        outline.selectRowIndexes(IndexSet(integer: survivorRow), byExtendingSelection: false)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 60))
        scroll.reflectScrolledClipView(scroll.contentView)
        let priorOrigin = outline.visibleRect.origin
        let deleted = Set([NativeBadgeTarget(mountID: mount.mountID, path: "grand/parent/delete.txt")])
        let state = NativeOutlineState(outline: outline, mounts: [mount], deleted: deleted)

        source.replace(mount: mount, deletedName: nil, reverse: true)
        outline.reloadData()
        try check(!outline.isItemExpanded(source.node("grand")), "refreshed outline starts collapsed")
        let restored = state.restore(outline, mounts: [mount])
        try check(restored, "restore reports every surviving expanded directory")
        try check(outline.isItemExpanded(source.node("grand")), "restore expands grandparent on replacement node")
        try check(outline.isItemExpanded(source.node("parent")), "restore expands nested parent after child deletion")
        try check(!outline.isItemExpanded(source.node("folded")), "restore leaves an originally folded directory folded")
        try check(outline.row(forItem: source.node("delete.txt")) == -1, "deleted child is absent after reload")
        let selected = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? OutlineNode }.map(\.name)
        try check(selected == ["survivor.txt"], "restore preserves selection by node identity across sorting")
        let afterOrigin = outline.visibleRect.origin
        try check(afterOrigin.x.isFinite && afterOrigin.y.isFinite && afterOrigin.y >= 0, "restored scroll position is valid")
        try check(abs(afterOrigin.y - priorOrigin.y) < 1.0, "restore returns the outline to its captured scroll position")
    }

    private static func refreshChecks(mount: NativeMount, check: (Bool, String) throws -> Void) throws {
        let source = OutlineFixture(mount: mount, deletedName: "delete.txt", reverse: false)
        let controller = RefreshController()
        let aggregate = AggregateNode(provider: AggregateProvider(id: "cloudmount"), path: "")
        controller.root = aggregate
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 320, height: 1_000))
        let column = NSTableColumn(identifier: .init("name"))
        outline.addTableColumn(column); outline.outlineTableColumn = column; outline.rowHeight = 40
        outline.dataSource = source; outline.delegate = controller
        scroll.documentView = outline; controller.view = scroll
        let container = NSView(frame: scroll.frame)
        container.addSubview(scroll)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container // Never order front, activate, or send desktop input.
        var generation = "first"
        let generations = { [mount.root: generation] }
        func expand() {
            outline.expandItem(source.root); outline.expandItem(source.node("grand")); outline.expandItem(source.node("parent"))
        }
        func reload() {
            source.replace(mount: mount, deletedName: nil, reverse: true)
            outline.reloadData()
        }
        func capture(deleted: Set<NativeBadgeTarget> = []) throws -> NativeOutlineRefresh {
            guard let refresh = NativeOutlineRefresh(controller: controller, mounts: [mount], deleted: deleted,
                                                     mountGenerations: generations) else { throw bridgeError("FAIL: refresh capture") }
            return refresh
        }
        outline.reloadData(); expand()
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: source.node("survivor.txt"))), byExtendingSelection: false)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 60))
        let origin = outline.visibleRect.origin
        try check(NativeBadges.target(aggregate, mounts: [mount]) == nil, "aggregate has no single mount target")
        try check(NativeOutlineRoot(aggregate, mounts: [mount]) == .remote(provider: "cloudmount", path: ""), "provider ID and empty path identify aggregate root")
        try check(NativeOutlineRoot(AggregateNode(provider: AggregateProvider(id: "other"), path: ""), mounts: [mount]) == nil, "unrelated provider opts out")

        let emptyDeletion = try capture()
        controller.root = AggregateNode(provider: AggregateProvider(id: "cloudmount"), path: "")
        emptyDeletion.step()
        try check(!emptyDeletion.stopped, "same-path root assignment and empty deletion set do not complete before data refresh")
        outline.collapseItem(source.node("grand"))
        emptyDeletion.step()
        try check(!emptyDeletion.stopped && !outline.isItemExpanded(source.node("grand")), "mere disappearance of old rows does not count as data refresh")
        emptyDeletion.stop(); expand()
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: source.node("survivor.txt"))), byExtendingSelection: false)
        scroll.contentView.scroll(to: origin)

        let deletion = try capture(deleted: [NativeBadgeTarget(mountID: mount.mountID, path: "grand/parent/delete.txt")])
        source.loading = true; outline.reloadData(); deletion.step()
        try check(!deletion.stopped && outline.numberOfRows == 0, "empty loading phase does not complete restoration")
        source.loading = false
        reload()
        deletion.step()
        try check(deletion.stopped && outline.isItemExpanded(source.node("parent")), "aggregate deletion restores mount and nested parents after replacement")
        try check(outline.selectedRowIndexes == IndexSet(integer: outline.row(forItem: source.node("survivor.txt"))), "refresh restores selection across sorting and deletion")
        try check(abs(outline.visibleRect.origin.y - origin.y) < 1, "refresh restores actual clip scroll position")
        try check(!outline.isItemExpanded(source.node("folded")), "refresh preserves originally folded directory")

        let delayed = try capture()
        source.delayGrandChildren = true; reload(); delayed.step()
        try check(!delayed.stopped && outline.isItemExpanded(source.node("grand")), "replacement top rows start restoration but missing asynchronous descendants keep watch alive")
        source.delayGrandChildren = false
        outline.reloadItem(source.node("grand"), reloadChildren: true)
        delayed.step()
        try check(delayed.stopped && outline.isItemExpanded(source.node("parent")), "materialized descendants complete expansion and selection restoration")

        let navigation = try capture()
        controller.root = AggregateNode(provider: AggregateProvider(id: "cloudmount"), path: mount.mountID.uuidString)
        navigation.step()
        controller.root = aggregate; reload(); navigation.step()
        try check(navigation.stopped && !outline.isItemExpanded(source.node("grand")), "navigation away and back permanently cancels old state")
        expand()

        let input = try capture()
        input.begin()
        guard let click = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { throw bridgeError("FAIL: input fixture") }
        input.handleInput(click) // Exercise cancellation without posting an event.
        outline.collapseItem(source.node("grand")); reload(); input.step()
        try check(input.stopped && !outline.isItemExpanded(source.node("grand")), "user collapse input prevents later refresh from reopening directories")
        expand()

        let remount = try capture(); generation = "second"; reload(); remount.step()
        try check(remount.stopped && !outline.isItemExpanded(source.node("grand")), "remount generation invalidates captured state")
        expand()
        let timeout = try capture(); timeout.step(now: ProcessInfo.processInfo.systemUptime + 9)
        try check(timeout.stopped, "bounded watch expires even when operation never refreshes")

        let replaced = try capture(); replaced.begin()
        let next = try capture(); next.begin()
        try check(replaced.stopped && !next.stopped, "new action cancels older restoration in the same browser container")
        next.stop()

        // Test the production ObjC wrapper, not just direct state.restore calls.
        var armed: NativeOutlineRefresh?
        NativeOutlineHooks.install(on: RefreshController.self) { owner, notification in
            let renamed = notification.flatMap { NativeOutlineHooks.rename(controller: owner, notification: $0, mounts: [mount]) }
            if notification != nil && renamed == nil { return nil }
            armed = NativeOutlineRefresh(controller: owner, mounts: [mount], renamed: renamed, mountGenerations: generations)
            return armed
        }
        let base = RefreshActionsController()
        var baseCalls = 0
        base.action = { baseCalls += 1 }
        base.perform(NSSelectorFromString("paste:"), with: nil)
        try check(baseCalls == 1 && armed == nil, "installing inherited action on subclass leaves superclass implementation unchanged")
        controller.renameField = NSTextField()
        controller.renameOriginalName = "survivor.txt"
        controller.renameField.stringValue = "renamed.txt"
        controller.renamingNode = source.node("survivor.txt")
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: controller.renamingNode)), byExtendingSelection: false)
        controller.action = { source.survivorName = "renamed.txt"; reload() }
        controller.perform(NSSelectorFromString("controlTextDidEndEditing:"), with: NSNotification(name: NSControl.textDidEndEditingNotification, object: controller.renameField))
        try check(armed != nil && !outline.isItemExpanded(source.node("grand")), "editing commit hook captures before original action reloads")
        armed?.step()
        try check(armed?.stopped == true && outline.isItemExpanded(source.node("parent")), "Return-style editing commit restores nested mount expansion")
        let selectedName = outline.item(atRow: outline.selectedRow) as? OutlineNode
        try check(selectedName?.name == "renamed.txt", "rename maps selected path to submitted name")
        armed = nil; controller.renameCancelled = true
        controller.action = {}
        controller.perform(NSSelectorFromString("controlTextDidEndEditing:"), with: NSNotification(name: NSControl.textDidEndEditingNotification, object: controller.renameField))
        try check(armed == nil, "cancelled rename does not arm restoration")
        controller.action = { reload() }
        controller.perform(NSSelectorFromString("paste:"), with: nil); armed?.step()
        try check(armed?.stopped == true && outline.isItemExpanded(source.node("parent")), "native paste hook restores after actual replacement")
        for selector in ["pasteAndMove:", "duplicate:"] {
            controller.perform(NSSelectorFromString(selector), with: nil); armed?.step()
            try check(armed?.stopped == true && outline.isItemExpanded(source.node("parent")), "native \(selector) hook restores replacement listing")
        }

        let replacement = try capture()
        scroll.removeFromSuperview()
        let nextController = RefreshController()
        nextController.root = aggregate
        let nextScroll = NSScrollView(frame: scroll.frame)
        let nextOutline = NSOutlineView(frame: outline.frame)
        let nextColumn = NSTableColumn(identifier: .init("replacement"))
        nextOutline.addTableColumn(nextColumn); nextOutline.outlineTableColumn = nextColumn
        nextOutline.dataSource = source; nextOutline.delegate = nextController
        nextScroll.documentView = nextOutline; nextController.view = nextScroll; container.addSubview(nextScroll)
        source.replace(mount: mount, deletedName: nil, reverse: false); nextOutline.reloadData()
        replacement.step()
        try check(replacement.stopped && nextOutline.isItemExpanded(source.node("parent")), "replacement browser restores only inside original container and root")
    }
}

private struct AggregateProvider { let id: String }
private struct AggregateNode { let provider: AggregateProvider; let path: String }

private class RefreshActionsController: NSViewController {
    var action: () -> Void = {}
    @objc func controlTextDidEndEditing(_ notification: Notification) { action() }
    @objc func paste(_ sender: Any?) { action() }
    @objc func pasteAndMove(_ sender: Any?) { action() }
    @objc func duplicate(_ sender: Any?) { action() }
}

private final class RefreshController: RefreshActionsController, NSOutlineViewDelegate {
    var root: Any = AggregateNode(provider: AggregateProvider(id: "cloudmount"), path: "")
    var renameField = NSTextField()
    var renameOriginalName = ""
    var renameCancelled = false
    var renamingNode: OutlineNode?
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? { nil }
}

private struct FavoriteNode {
    let isDirectory: Bool
}

private struct UnknownFavoriteNode {}

private final class OutlineNode {
    let name: String
    let localURL: URL
    init(_ name: String, url: URL) { self.name = name; localURL = url }
}

private final class OutlineFixture: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var survivorName = "survivor.txt"
    var loading = false
    var delayGrandChildren = false
    private var mount: NativeMount
    private var deletedName: String?
    private var reverse: Bool
    private var nodes: [String: OutlineNode] = [:]
    private(set) var root: OutlineNode!

    init(mount: NativeMount, deletedName: String?, reverse: Bool) {
        self.mount = mount; self.deletedName = deletedName; self.reverse = reverse
        super.init()
        rebuild()
    }

    func node(_ name: String) -> OutlineNode { nodes[name]! }
    func replace(mount: NativeMount, deletedName: String?, reverse: Bool) {
        self.mount = mount; self.deletedName = deletedName; self.reverse = reverse; rebuild()
    }
    private func rebuild() {
        func make(_ name: String, _ relative: String) -> OutlineNode {
            OutlineNode(name, url: URL(fileURLWithPath: relative.isEmpty ? mount.root : mount.root + "/" + relative))
        }
        nodes = ["root": make("root", ""), "grand": make("grand", "grand"),
                 "parent": make("parent", "grand/parent"), "folded": make("folded", "folded"),
                 "alpha.txt": make("alpha.txt", "grand/parent/alpha.txt"),
                 "survivor.txt": make(survivorName, "grand/parent/" + survivorName),
                 "delete.txt": make("delete.txt", "grand/parent/delete.txt"),
                 "folded-child.txt": make("folded-child.txt", "folded/child.txt")]
        root = nodes["root"]
    }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if loading { return 0 }
        guard let item = item as? OutlineNode else { return 1 }
        switch item.name {
        case "root": return 2
        case "grand": return delayGrandChildren ? 0 : 1
        case "parent": return deletedName == nil ? 2 : 3
        case "folded": return 1
        default: return 0
        }
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item = item as? OutlineNode else { return root as Any }
        let children: [OutlineNode]
        switch item.name {
        case "root": children = [node("grand"), node("folded")]
        case "grand": children = [node("parent")]
        case "parent":
            children = [node("alpha.txt"), node("survivor.txt")] + (deletedName == nil ? [] : [node("delete.txt")])
        case "folded": children = [node("folded-child.txt")]
        default: children = []
        }
        let sorted = children.sorted { $0.name < $1.name }
        return reverse ? sorted.reversed()[index] : sorted[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? OutlineNode).map { ["root", "grand", "parent", "folded"].contains($0.name) } ?? false
    }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? { nil }
}
