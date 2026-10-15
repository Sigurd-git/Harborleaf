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
                 "survivor.txt": make("survivor.txt", "grand/parent/survivor.txt"),
                 "delete.txt": make("delete.txt", "grand/parent/delete.txt"),
                 "folded-child.txt": make("folded-child.txt", "folded/child.txt")]
        root = nodes["root"]
    }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? OutlineNode else { return 1 }
        switch item.name {
        case "root": return 2
        case "grand": return 1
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
