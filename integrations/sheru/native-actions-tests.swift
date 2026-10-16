import AppKit
import Foundation
import ObjectiveC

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
        try gridMutationChecks(mount: mount, check: check)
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
        outline.allowsMultipleSelection = true
        outline.selectRowIndexes(IndexSet([survivorRow, outline.row(forItem: source.node("delete.txt"))]), byExtendingSelection: false)
        let movedSelection = NativeOutlineState(outline: outline, mounts: [mount], deleted: [])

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
        try check(movedSelection.restore(outline, mounts: [mount]), "unknown moved-away selection does not block outline completion")
        try check(outline.selectedRowIndexes == IndexSet(integer: outline.row(forItem: source.node("survivor.txt"))), "outline drop keeps surviving selection when another selected path disappears")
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
        try emptyRefreshChecks(controller: controller, mount: mount, label: "outline", clear: {
            source.loading = true; outline.reloadData()
        }, isEmpty: { outline.numberOfRows == 0 }, replace: {
            source.loading = false
            source.replace(mount: mount, deletedName: "delete.txt", reverse: false)
            outline.reloadData()
        }, check: check)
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

        // Real Sheru discovery uses its exact parent class name. Inject only
        // parent discovery for this differently named fixture; location reads
        // still use the production named reflection path.
        let host = RefreshContentController()
        host.addChild(controller)
        func hostCapture() -> NativeOutlineRefresh? {
            NativeOutlineRefresh(controller: controller, mounts: [mount], mountGenerations: generations,
                                 navigationHost: { $0.parent })
        }
        guard let sameEpoch = hostCapture() else { throw bridgeError("FAIL: navigation host capture") }
        host.remoteLoadGeneration += 1
        reload(); sameEpoch.step()
        try check(sameEpoch.stopped && outline.isItemExpanded(source.node("parent")), "same-location apply increments load generation without cancelling normal listing restoration")
        guard let changedEpoch = hostCapture() else { throw bridgeError("FAIL: navigation epoch capture") }
        host.currentLocation = RefreshLocation.remote(nodeId: "cloudmount", path: mount.mountID.uuidString)
        reload(); changedEpoch.step()
        try check(changedEpoch.stopped && !outline.isItemExpanded(source.node("grand")), "host requested-location change cancels restoration even before browser root changes")
        host.currentLocation = RefreshLocation.remote(nodeId: "cloudmount", path: "")
        changedEpoch.step()
        try check(!outline.isItemExpanded(source.node("grand")), "observed navigation cancellation remains final when returning to the original location")
        expand()
        guard let namingEpoch = hostCapture() else { throw bridgeError("FAIL: naming navigation epoch capture") }
        let namingWindow = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        namingEpoch.waitForSubmission(in: namingWindow)
        host.currentLocation = RefreshLocation.local(URL(fileURLWithPath: mount.root))
        namingEpoch.step(); namingEpoch.finishSubmission(accepted: true)
        reload(); namingEpoch.step()
        try check(namingEpoch.stopped && !outline.isItemExpanded(source.node("grand")), "host location change during naming cannot revive on later submission")
        expand()
        host.currentLocation = nil
        try check(hostCapture() == nil, "known navigation host with a missing currentLocation rejects capture")
        host.currentLocation = "unknown"
        try check(hostCapture() == nil, "known navigation host with an unexpected location type rejects capture")
        host.currentLocation = RefreshLocation.remote(nodeId: "cloudmount", path: "")
        guard let unreadableEpoch = hostCapture() else { throw bridgeError("FAIL: readable navigation location") }
        host.currentLocation = nil
        reload(); unreadableEpoch.step()
        try check(unreadableEpoch.stopped && !outline.isItemExpanded(source.node("grand")), "currentLocation becoming unreadable cancels an existing restoration")
        controller.removeFromParent()
        let missingFieldHost = NSViewController()
        missingFieldHost.addChild(controller)
        try check(hostCapture() == nil, "host without the named navigation field opts out instead of guessing")
        controller.removeFromParent()
        try check(try capture().stopped == false, "existing no-host fixture capture remains supported")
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

        // Mutation wrappers preserve the native return value and exact argument
        // positions. Fixtures do not implement any filesystem operations.
        var mutation: NativeOutlineRefresh?
        NativeOutlineHooks.installMutations(on: RefreshController.self) { owner in
            mutation = NativeOutlineRefresh(controller: owner, mounts: [mount], mountGenerations: generations,
                                            navigationHost: { $0.parent })
            return mutation
        }
        NativeNewFolderDialogs.install(on: FixtureFolderAlert.self)
        let dragInfo = NSObject()
        let dropItem = source.node("parent")
        controller.dropAction = { receivedView, receivedInfo, receivedItem, index in
            receivedView === outline && receivedInfo === dragInfo && receivedItem === dropItem && index == -1
        }
        controller.action = { reload() }
        let accepted = controller.acceptOutline(outline, info: dragInfo, item: dropItem, index: -1)
        try check(accepted && mutation != nil && mutation?.stopped == false, "outline acceptDrop preserves arguments and starts only after native success")
        mutation?.step()
        try check(mutation?.stopped == true && outline.isItemExpanded(source.node("parent")), "accepted outline drop restores nested expansion")
        controller.dropAction = { _, _, _, _ in false }
        let rejected = controller.acceptOutline(outline, info: dragInfo, item: nil, index: 37)
        try check(!rejected && mutation?.stopped == true, "rejected outline drop returns false and discards prepared state")

        func inputEvent(_ window: NSWindow, type: NSEvent.EventType = .keyDown) throws -> NSEvent {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                              windowNumber: window.windowNumber, context: nil, characters: "a",
                                              charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0) else {
                throw bridgeError("FAIL: dialog input fixture")
            }
            return event
        }
        let alert = FixtureFolderAlert()
        alert.accessoryView = NSTextField(string: "new folder")
        alert.result = .alertFirstButtonReturn
        var typedWithoutCancellation = false
        alert.modalAction = {
            if let event = try? inputEvent(alert.window) { mutation?.handleInput(event) }
            mutation?.step(now: ProcessInfo.processInfo.systemUptime + 10)
            typedWithoutCancellation = mutation?.stopped == false
        }
        controller.action = { _ = alert.runModal(); reload() }
        controller.newFolder(nil)
        try check(typedWithoutCancellation, "folder dialog typing and more than eight seconds of naming preserve the pre-dialog snapshot")
        mutation?.step()
        try check(mutation?.stopped == true && outline.isItemExpanded(source.node("parent")), "native modal folder submission restores original nested tree")

        alert.result = .alertSecondButtonReturn
        controller.action = { _ = alert.runModal() }
        controller.newFolder(nil)
        try check(mutation?.stopped == true, "Cancel in native newFolder dialog discards recovery")
        alert.result = .alertFirstButtonReturn
        alert.modalAction = { NativeOutlineRefresh.cancel(in: controller) }
        controller.action = { _ = alert.runModal(); reload() }
        controller.newFolder(nil); mutation?.step()
        try check(mutation?.stopped == true && !outline.isItemExpanded(source.node("grand")), "explicit navigation cancellation cannot be rearmed by later dialog submission")
        expand()

        alert.modalAction = {}
        controller.action = {
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { reload() }
            }
        }
        controller.newFolder(nil)
        let sheetRefresh = mutation
        try sheetRefresh?.handleInput(inputEvent(alert.window))
        sheetRefresh?.step(now: ProcessInfo.processInfo.systemUptime + 10)
        try check(sheetRefresh?.stopped == false, "asynchronous name sheet waits through typing without restoring")
        alert.submit(.alertFirstButtonReturn)
        sheetRefresh?.step()
        try check(sheetRefresh?.stopped == true && outline.isItemExpanded(source.node("parent")), "sheet completion arms recovery before native callback reload")

        controller.newFolder(nil)
        alert.submit(.alertSecondButtonReturn)
        try check(mutation?.stopped == true, "sheet cancellation does not leave a live restoration")
        controller.newFolder(nil)
        try mutation?.handleInput(inputEvent(window))
        alert.submit(.alertFirstButtonReturn); mutation?.step()
        try check(mutation?.stopped == true && !outline.isItemExpanded(source.node("grand")), "browser input while naming cancels delayed sheet recovery")
        expand()

        controller.newFolder(nil)
        alert.submit(.alertFirstButtonReturn)
        try mutation?.handleInput(inputEvent(window))
        mutation?.step()
        try check(!outline.isItemExpanded(source.node("grand")), "continued user input after submission prevents stale reopening")
        expand()

        controller.newFolder(nil)
        generation = "new-folder-remount"
        mutation?.step()
        alert.submit(.alertFirstButtonReturn); mutation?.step()
        try check(mutation?.stopped == true && !outline.isItemExpanded(source.node("grand")), "remount during naming invalidates even a later successful submission")
        expand()

        controller.newFolder(nil)
        controller.root = AggregateNode(provider: AggregateProvider(id: "cloudmount"), path: mount.mountID.uuidString)
        mutation?.step()
        controller.root = aggregate
        alert.submit(.alertFirstButtonReturn); mutation?.step()
        try check(mutation?.stopped == true && !outline.isItemExpanded(source.node("grand")), "root change while sheet is open invalidates recovery before later submission")
        expand()
        controller.newFolder(nil)
        mutation?.step(now: ProcessInfo.processInfo.systemUptime + 121)
        alert.submit(.alertFirstButtonReturn); mutation?.step()
        try check(mutation?.stopped == true && !outline.isItemExpanded(source.node("grand")), "abandoned name sheet has a bounded lifetime and cannot revive after timeout")
        expand()

        controller.action = { reload() }
        controller.newFolder(nil); mutation?.step()
        try check(mutation?.stopped == true && outline.isItemExpanded(source.node("parent")), "0.1.17 direct untitled-folder path also restores through newFolder wrapper")

        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: source.node("survivor.txt"))), byExtendingSelection: false)
        scroll.contentView.scroll(to: origin)
        let fileOrigin = outline.visibleRect.origin
        var fileCalls = 0, fileTypingPreserved = false
        alert.modalAction = {
            if let event = try? inputEvent(alert.window) { mutation?.handleInput(event) }
            mutation?.step(now: ProcessInfo.processInfo.systemUptime + 10)
            fileTypingPreserved = mutation?.stopped == false
        }
        controller.action = { fileCalls += 1; _ = alert.runModal(); reload() }
        controller.newFile(nil)
        mutation?.step()
        try check(fileCalls == 1 && fileTypingPreserved, "New File calls original once and retains snapshot through modal name input")
        try check(mutation?.stopped == true && outline.isItemExpanded(source.node("parent")), "New File modal submission restores nested directories")
        try check(outline.selectedRowIndexes == IndexSet(integer: outline.row(forItem: source.node("survivor.txt"))) && abs(outline.visibleRect.origin.y - fileOrigin.y) < 1,
                  "New File preserves surviving selection and scroll across replacement")
        alert.result = .alertSecondButtonReturn
        controller.action = { _ = alert.runModal() }
        controller.newFile(nil)
        try check(mutation?.stopped == true, "New File modal cancellation discards prepared state")
        alert.result = .alertFirstButtonReturn; alert.modalAction = {}
        controller.action = {
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { reload() }
            }
        }
        controller.newFile(nil)
        try mutation?.handleInput(inputEvent(alert.window))
        try check(mutation?.stopped == false, "New File sheet name input does not cancel its pending snapshot")
        alert.submit(.alertFirstButtonReturn); mutation?.step()
        try check(mutation?.stopped == true && outline.isItemExpanded(source.node("parent")), "New File sheet submission starts recovery before native callback refresh")
        controller.newFile(nil); alert.submit(.alertSecondButtonReturn)
        try check(mutation?.stopped == true, "New File sheet cancellation leaves no pending restoration")
        controller.newFile(nil); alert.submit(.alertFirstButtonReturn)
        try mutation?.handleInput(inputEvent(window)); mutation?.step()
        try check(mutation?.stopped == true && !outline.isItemExpanded(source.node("grand")), "continued input after New File submission cancels stale recovery")
        expand()
        controller.action = { reload() }
        controller.newFile(nil); mutation?.step()
        try check(mutation?.stopped == true && outline.isItemExpanded(source.node("parent")), "direct untitled-file creation uses the same restoration wrapper")

        let creationHost = RefreshContentController()
        creationHost.addChild(controller)
        controller.action = { creationHost.remoteLoadGeneration += 1; reload() }
        controller.newFolder(nil); mutation?.step()
        try check(mutation?.stopped == true && outline.isItemExpanded(source.node("parent")), "New Folder same-location native refresh may increment remoteLoadGeneration and still restore two nested levels")
        controller.newFile(nil); mutation?.step()
        try check(mutation?.stopped == true && outline.isItemExpanded(source.node("parent")), "New File same-location native refresh may increment remoteLoadGeneration and still restore two nested levels")
        controller.action = {
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { creationHost.remoteLoadGeneration += 1; reload() }
            }
        }
        controller.newFile(nil)
        creationHost.remoteLoadGeneration += 1
        mutation?.step()
        try check(mutation?.stopped == false, "same-location apply during name input preserves pending New File recovery")
        alert.submit(.alertFirstButtonReturn); mutation?.step()
        try check(mutation?.stopped == true && outline.isItemExpanded(source.node("parent")), "New File sheet submission survives its normal apply generation increment")
        controller.removeFromParent()

        let errorAlert = FixtureFolderAlert()
        controller.action = { _ = errorAlert.runModal() }
        controller.newFolder(nil)
        try check(mutation?.stopped == true, "native error alert without name input never counts as a folder submission")
        let unscoped = FixtureFolderAlert()
        unscoped.accessoryView = NSTextField(string: "unrelated")
        var prepares = 0
        unscoped.modalAction = { prepares += 1 }
        _ = unscoped.runModal()
        try check(prepares == 1 && mutation?.stopped == true, "unrelated native alert executes without reviving previous folder restoration")

        let unsupported = MissingDropController()
        NativeOutlineHooks.installMutations(on: MissingDropController.self) { _ in nil }
        try check(!unsupported.responds(to: NSSelectorFromString("collectionView:acceptDrop:indexPath:dropOperation:")), "missing grid implementation is never synthesized from protocol selectors")
        let mismatched = WrongDropController()
        var wrongPrepare = 0
        NativeOutlineHooks.installMutations(on: WrongDropController.self) { _ in wrongPrepare += 1; return nil }
        mismatched.wrongDrop(nil, info: nil, item: nil, index: 1)
        try check(wrongPrepare == 0 && mismatched.calls == 1, "incompatible acceptDrop return ABI leaves original method untouched")
        var parentPrepares = 0, childPrepares = 0, nativeCalls = 0
        NativeOutlineHooks.installMutations(on: FolderParentController.self) { _ in parentPrepares += 1; return nil }
        NativeOutlineHooks.installMutations(on: FolderChildController.self) { _ in childPrepares += 1; return nil }
        let child = FolderChildController(); child.action = { nativeCalls += 1 }
        child.newFolder(nil)
        try check(parentPrepares == 1 && childPrepares == 0 && nativeCalls == 1, "installing parent and child classes does not double-wrap inherited newFolder")
        child.newFile(nil)
        try check(parentPrepares == 2 && childPrepares == 0 && nativeCalls == 2, "installing parent and child classes does not double-wrap inherited newFile")
        let wrongFile = WrongFileController()
        var wrongFilePrepares = 0
        NativeOutlineHooks.installMutations(on: WrongFileController.self) { _ in wrongFilePrepares += 1; return nil }
        try check(!wrongFile.newFile(nil) && wrongFile.calls == 1 && wrongFilePrepares == 0, "unexpected newFile return ABI leaves the original action untouched")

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

    private static func emptyRefreshChecks(controller: NSViewController, mount: NativeMount, label: String,
                                           clear: () -> Void, isEmpty: () -> Bool, replace: @escaping () -> Void,
                                           check: (Bool, String) throws -> Void) throws {
        let host = RefreshContentController()
        host.addChild(controller)
        defer { controller.removeFromParent() }
        var generation = "empty-generation"
        for change in ["replacement", "navigation", "identity"] {
            clear()
            generation = "empty-generation"
            host.currentLocation = RefreshLocation.remote(nodeId: "cloudmount", path: "")
            try check(isEmpty(), "\(label) \(change) fixture starts with zero rows")
            guard let refresh = NativeOutlineRefresh(controller: controller, mounts: [mount],
                    mountGenerations: { [mount.root: generation] }, navigationHost: { $0.parent }) else {
                throw bridgeError("FAIL: empty \(label) must prepare restoration for \(change)")
            }
            defer { refresh.stop() }
            refresh.begin(); refresh.step()
            try check(!refresh.stopped, "empty \(label) prepares restoration and waits for asynchronous rows")
            if change == "navigation" {
                // Requested location changes before the old browser root does.
                host.currentLocation = RefreshLocation.remote(nodeId: "cloudmount", path: mount.mountID.uuidString)
                refresh.step()
                try check(refresh.stopped, "empty \(label) stops immediately on navigation")
            } else if change == "identity" {
                generation = "replacement-generation"
                refresh.step()
                try check(refresh.stopped, "empty \(label) stops immediately on mount identity change")
            }
            // Return to the original identity/location before new rows arrive;
            // a cancelled token must stay stopped rather than become rearmed.
            host.currentLocation = RefreshLocation.remote(nodeId: "cloudmount", path: "")
            generation = "empty-generation"
            var replaced = false
            DispatchQueue.main.async {
                replace()
                refresh.step()
                replaced = true
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while !replaced, ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.002))
            }
            try check(replaced && !isEmpty(), "\(label) \(change) receives asynchronous new row objects")
            try check(refresh.stopped, change == "replacement"
                ? "empty \(label) completes restoration after first new rows appear"
                : "cancelled empty \(label) stays stopped after \(change) reverses and new rows arrive")
        }
    }

    private static func gridMutationChecks(mount: NativeMount, check: (Bool, String) throws -> Void) throws {
        let controller = GridRefreshController()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        let grid = NSCollectionView(frame: NSRect(x: 0, y: 0, width: 320, height: 1_600))
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 280, height: 60)
        grid.collectionViewLayout = layout
        grid.isSelectable = true; grid.allowsMultipleSelection = true
        grid.dataSource = controller; grid.delegate = controller
        scroll.documentView = grid; controller.view = scroll
        let container = NSView(frame: scroll.frame); container.addSubview(scroll)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        func replace() {
            controller.nodes = (0..<20).map { index in
                OutlineNode("file\(index)", url: URL(fileURLWithPath: mount.root + "/file\(index)"))
            }
            grid.reloadData(); grid.layoutSubtreeIfNeeded()
        }
        try emptyRefreshChecks(controller: controller, mount: mount, label: "grid", clear: {
            controller.nodes = []; grid.reloadData(); grid.layoutSubtreeIfNeeded()
        }, isEmpty: { controller.nodes.isEmpty && grid.numberOfItems(inSection: 0) == 0 }, replace: replace, check: check)
        replace()
        grid.selectionIndexPaths = [IndexPath(item: 2, section: 0), IndexPath(item: 5, section: 0)]
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        let origin = grid.visibleRect.origin
        var refresh: NativeOutlineRefresh?
        NativeOutlineHooks.installMutations(on: GridRefreshController.self) { owner in
            refresh = NativeOutlineRefresh(controller: owner, mounts: [mount], mountGenerations: { [mount.root: "grid-generation"] })
            return refresh
        }
        let info = NSObject(), destination = IndexPath(item: 8, section: 0) as NSIndexPath
        controller.drop = { received, indexPath, operation in
            let correct = received === info && indexPath === destination && operation == 1
            replace()
            controller.nodes.remove(at: 2)
            controller.nodes.reverse()
            grid.reloadData(); grid.layoutSubtreeIfNeeded()
            return correct
        }
        let accepted = controller.acceptGrid(grid, info: info, indexPath: destination, operation: 1)
        try check(accepted && refresh?.stopped == false, "modern grid wrapper preserves NSIndexPath object, NSInteger operation and native Bool")
        refresh?.step()
        let selected = grid.selectionIndexPaths.map { controller.nodes[$0.item].name }
        try check(refresh?.stopped == true && selected == ["file5"], "grid drop restores only surviving selection after move and sorting")
        try check(abs(grid.visibleRect.origin.y - origin.y) < 1, "grid drop restores captured clip scroll position")
        controller.drop = { _, _, _ in false }
        try check(!controller.acceptGrid(grid, info: info, indexPath: destination, operation: 0) && refresh?.stopped == true, "rejected grid drop never starts a recovery")
        controller.legacy = { received, index, operation in
            replace(); return received === info && index == -1 && operation == 0
        }
        try check(controller.acceptLegacy(grid, info: info, index: -1, operation: 0), "legacy grid wrapper preserves signed NSInteger index and drop operation")
        refresh?.step()
        try check(refresh?.stopped == true, "legacy grid success restores replacement listing")

        replace()
        guard let navigation = NativeOutlineRefresh(controller: controller, mounts: [mount], mountGenerations: { [mount.root: "grid-generation"] }) else {
            throw bridgeError("FAIL: grid refresh capture")
        }
        navigation.begin(); NativeOutlineRefresh.cancel(in: controller)
        controller.root = AggregateNode(provider: AggregateProvider(id: "cloudmount"), path: mount.mountID.uuidString)
        controller.root = AggregateNode(provider: AggregateProvider(id: "cloudmount"), path: "")
        replace(); navigation.step()
        try check(navigation.stopped, "navigation hook cancellation survives an away-and-back root change between timer ticks")
        try check(NativeOutlineRefresh(controller: controller, mounts: [mount], mountGenerations: { [:] }) == nil, "grid capture rejects mounts without current kernel generation")
        let second = NativeMount(mountID: UUID(), root: mount.root + "-second", readOnly: false, state: "mounted")
        try check(NativeOutlineRefresh(controller: controller, mounts: [mount, second], mountGenerations: { [mount.root: "grid-generation"] }) == nil, "capture rejects partial mount generation coverage")
    }
}

private struct AggregateProvider { let id: String }
private struct AggregateNode { let provider: AggregateProvider; let path: String }

private final class RefreshContentController: NSViewController {
    var currentLocation: Any? = RefreshLocation.remote(nodeId: "cloudmount", path: "")
    var remoteLoadGeneration = 7
}

private enum RefreshLocation {
    case local(URL)
    case remote(nodeId: String, path: String)
}

private class RefreshActionsController: NSViewController {
    var action: () -> Void = {}
    var dropAction: (AnyObject, AnyObject, AnyObject?, Int) -> Bool = { _, _, _, _ in false }
    @objc func controlTextDidEndEditing(_ notification: Notification) { action() }
    @objc func paste(_ sender: Any?) { action() }
    @objc func pasteAndMove(_ sender: Any?) { action() }
    @objc func duplicate(_ sender: Any?) { action() }
    @objc dynamic func newFolder(_ sender: Any?) { action() }
    @objc dynamic func newFile(_ sender: Any?) { action() }
    @objc(outlineView:acceptDrop:item:childIndex:)
    dynamic func acceptOutline(_ outline: NSOutlineView, info: AnyObject, item: AnyObject?, index: Int) -> Bool {
        let accepted = dropAction(outline, info, item, index)
        if accepted { action() }
        return accepted
    }
}

private final class FixtureFolderAlert: NSAlert {
    var result = NSApplication.ModalResponse.alertFirstButtonReturn
    var modalAction: () -> Void = {}
    private var completion: ((NSApplication.ModalResponse) -> Void)?
    override dynamic func runModal() -> NSApplication.ModalResponse { modalAction(); return result }
    override dynamic func beginSheetModal(for window: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        completion = handler
    }
    func submit(_ response: NSApplication.ModalResponse) {
        let handler = completion; completion = nil; handler?(response)
    }
}

private final class MissingDropController: NSViewController {}
private class FolderParentController: NSViewController {
    var action: () -> Void = {}
    @objc dynamic func newFolder(_ sender: Any?) { action() }
    @objc dynamic func newFile(_ sender: Any?) { action() }
}
private final class FolderChildController: FolderParentController {}
private final class WrongFileController: NSViewController {
    var calls = 0
    @objc dynamic func newFile(_ sender: Any?) -> Bool { calls += 1; return false }
}
private final class WrongDropController: NSViewController {
    var calls = 0
    @objc(outlineView:acceptDrop:item:childIndex:)
    dynamic func wrongDrop(_ outline: AnyObject?, info: AnyObject?, item: AnyObject?, index: Int) { calls += 1 }
}

private class GridActionsController: NSViewController {
    var drop: (AnyObject, NSIndexPath, Int) -> Bool = { _, _, _ in false }
    var legacy: (AnyObject, Int, Int) -> Bool = { _, _, _ in false }
    @objc(collectionView:acceptDrop:indexPath:dropOperation:)
    dynamic func acceptGrid(_ grid: NSCollectionView, info: AnyObject, indexPath: NSIndexPath, operation: Int) -> Bool {
        drop(info, indexPath, operation)
    }
    @objc(collectionView:acceptDrop:index:dropOperation:)
    dynamic func acceptLegacy(_ grid: NSCollectionView, info: AnyObject, index: Int, operation: Int) -> Bool {
        legacy(info, index, operation)
    }
}

private final class GridRefreshController: GridActionsController, NSCollectionViewDelegate, NSCollectionViewDataSource {
    var root: Any = AggregateNode(provider: AggregateProvider(id: "cloudmount"), path: "")
    var nodes: [OutlineNode] = []
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { nodes.count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = NSCollectionViewItem(); item.view = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 60)); return item
    }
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
