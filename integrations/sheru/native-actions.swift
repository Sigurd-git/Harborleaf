import AppKit
import ObjectiveC

/// The CLI authenticates the session and kernel mount. The UI additionally
/// rejects malformed, duplicate and overlapping roots, without assuming a
/// particular parent folder chosen by the user.
func nativeValidMounts(_ mounts: [NativeMount]) -> Bool {
    guard mounts.count <= 256, Set(mounts.map(\.mountID)).count == mounts.count,
          Set(mounts.map(\.root)).count == mounts.count else { return false }
    for mount in mounts {
        let root = mount.root
        guard root.hasPrefix("/"), root != "/", root.utf8.count <= 4096,
              !root.utf8.contains(0), !root.contains("\n"), !root.contains("\r"),
              URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL.path == root,
              mount.state == "mounted" else { return false }
        guard !mounts.contains(where: { $0.mountID != mount.mountID && root.hasPrefix($0.root + "/") }) else { return false }
    }
    return true
}

enum NativeFavorites {
    /// Sheru's native sidebar stores directories, even though its preferences
    /// accept arbitrary strings. Never create an invisible file favorite.
    static func accepts(_ nodes: [Any]) -> Bool {
        !nodes.isEmpty && nodes.allSatisfy { nativeField($0, "isDirectory") as? Bool == true }
    }

    static let pathsKey = "SheruFavorites"
    static let linksKey = "CloudMountFavoriteLocations"
    static let didChange = Notification.Name("SheruFavoritesDidChange")

    static func paths(_ selection: NativeSelection) -> [String] {
        selection.paths.map { path in
            path.isEmpty ? selection.mount.root : selection.mount.root + "/" + path
        }
    }

    static func contains(_ selection: NativeSelection, defaults: UserDefaults = .standard) -> Bool {
        let existing = Set(defaults.stringArray(forKey: pathsKey) ?? [])
        return paths(selection).allSatisfy(existing.contains)
    }

    /// Same native preference and notification as FavoritesStore.store. Only
    /// the selected CloudMount entries change; native ordering/labels remain.
    static func change(_ selection: NativeSelection, remove: Bool, defaults: UserDefaults = .standard,
                       notify: () -> Void = { NotificationCenter.default.post(name: didChange, object: nil) }) {
        var favorites = defaults.stringArray(forKey: pathsKey) ?? []
        var links = defaults.dictionary(forKey: linksKey) as? [String: [String: String]] ?? [:]
        var labels = defaults.dictionary(forKey: "SheruFavoriteLabels") as? [String: String] ?? [:]
        for (relative, absolute) in zip(selection.paths, paths(selection)) {
            if remove {
                favorites.removeAll { $0 == absolute }
                links.removeValue(forKey: absolute)
                labels.removeValue(forKey: absolute)
            } else {
                if !favorites.contains(absolute) { favorites.append(absolute) }
                links[absolute] = ["mountID": selection.mount.mountID.uuidString, "path": relative]
            }
        }
        defaults.set(favorites, forKey: pathsKey)
        defaults.set(links, forKey: linksKey)
        defaults.set(labels, forKey: "SheruFavoriteLabels")
        notify()
    }

    /// Repoint our favorites after an explicit mount-location change. A native
    /// removal never gets recreated, and a disconnected mount keeps its link.
    static func reconcile(_ mounts: [NativeMount], defaults: UserDefaults = .standard,
                          notify: () -> Void = { NotificationCenter.default.post(name: didChange, object: nil) }) {
        guard nativeValidMounts(mounts),
              let links = defaults.dictionary(forKey: linksKey) as? [String: [String: String]], !links.isEmpty else { return }
        var favorites = defaults.stringArray(forKey: pathsKey) ?? []
        var labels = defaults.dictionary(forKey: "SheruFavoriteLabels") as? [String: String] ?? [:]
        var next = links
        var changed = false
        for (oldPath, link) in links {
            guard let index = favorites.firstIndex(of: oldPath) else { next.removeValue(forKey: oldPath); continue }
            guard let rawID = link["mountID"], let id = UUID(uuidString: rawID),
                  let rawPath = link["path"], let path = NativeSelection.relativePath(rawPath),
                  let mount = mounts.first(where: { $0.mountID == id }) else { continue }
            let absolute = path.isEmpty ? mount.root : mount.root + "/" + path
            guard absolute != oldPath else { continue }
            favorites[index] = absolute
            if let label = labels.removeValue(forKey: oldPath), labels[absolute] == nil { labels[absolute] = label }
            next.removeValue(forKey: oldPath); next[absolute] = link
            changed = true
        }
        defaults.set(next, forKey: linksKey)
        guard changed else { return }
        var seen = Set<String>()
        defaults.set(favorites.filter { seen.insert($0).inserted }, forKey: pathsKey)
        defaults.set(labels, forKey: "SheruFavoriteLabels")
        notify()
    }
}

enum NativeDeleteShortcut {
    static func matches(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, isRepeat: Bool) -> Bool {
        keyCode == 51 && modifiers.intersection([.command, .shift, .control, .option]) == .command && !isRepeat
    }

    static func controller(in window: NSWindow?) -> NSViewController? {
        guard let responder = window?.firstResponder as? NSView, !(responder is NSTextView) else { return nil }
        var view: NSView? = responder
        for _ in 0..<32 {
            guard let current = view else { return nil }
            let delegate: AnyObject?
            if let outline = current as? NSOutlineView { delegate = outline.delegate }
            else if let grid = current as? NSCollectionView { delegate = grid.delegate }
            else { view = current.superview; continue }
            guard let controller = delegate as? NSViewController,
                  ["Sheru.FileListViewController", "Sheru.IconGridViewController"].contains(String(reflecting: type(of: controller))) else { return nil }
            return controller
        }
        return nil
    }

    static func textEditor(in controller: NSViewController) -> NSTextView? {
        if let editor = controller.view.window?.firstResponder as? NSTextView { return editor }
        for outline in nativeDescendants(controller.view, as: NSOutlineView.self) where outline.editedRow >= 0 {
            if let editor = outline.currentEditor() as? NSTextView { return editor }
        }
        return nil
    }

    static func isEditing(in controller: NSViewController) -> Bool {
        textEditor(in: controller) != nil || nativeDescendants(controller.view, as: NSOutlineView.self).contains { $0.editedRow >= 0 }
    }
}

/// The singleton connector root has no mount UUID. Keep provider/path identity
/// separate from file targets, which still require a validated mount.
enum NativeOutlineRoot: Equatable {
    case remote(provider: String, path: String)
    case local(NativeBadgeTarget)

    init?(_ node: Any, mounts: [NativeMount]) {
        if let provider = nativeField(node, "provider"), let id = nativeField(provider, "id") as? String,
           let path = nativeField(node, "path") as? String {
            guard (id == "cloudmount" && path.isEmpty) || NativeSelection.remote(provider: id, path: path, mounts: mounts) != nil else { return nil }
            self = .remote(provider: id, path: path)
        } else if let target = NativeBadges.target(node, mounts: mounts) { self = .local(target) }
        else { return nil }
    }
}

/// Capture identity rather than row numbers: a refreshed, sorted listing has
/// new node objects. Expanding the old objects cannot restore that listing.
struct NativeOutlineState {
    let expanded: Set<NativeBadgeTarget>
    let selected: Set<NativeBadgeTarget>
    let scrollOrigin: NSPoint

    init(outline: NSOutlineView, mounts: [NativeMount], deleted: Set<NativeBadgeTarget>,
         renamed: (from: NativeBadgeTarget, to: NativeBadgeTarget)? = nil) {
        var expanded = Set<NativeBadgeTarget>(), selected = Set<NativeBadgeTarget>()
        for row in 0..<min(outline.numberOfRows, 16_384) {
            guard let node = outline.item(atRow: row), let target = NativeBadges.target(node, mounts: mounts),
                  !deleted.contains(where: { $0.mountID == target.mountID && ($0.path == target.path || target.path.hasPrefix($0.path + "/")) }) else { continue }
            var next = target
            if let renamed, target.mountID == renamed.from.mountID,
               target.path == renamed.from.path || target.path.hasPrefix(renamed.from.path + "/") {
                next = NativeBadgeTarget(mountID: target.mountID, path: renamed.to.path + target.path.dropFirst(renamed.from.path.count))
            }
            if outline.isItemExpanded(node) { expanded.insert(next) }
            if outline.selectedRowIndexes.contains(row) { selected.insert(next) }
        }
        self.expanded = expanded; self.selected = selected; scrollOrigin = outline.visibleRect.origin
    }

    @discardableResult
    func restore(_ outline: NSOutlineView, mounts: [NativeMount]) -> Bool {
        // Expansion inserts rows; read the current count on each iteration so
        // nested children can be restored in one pass without recursive scans.
        var row = 0, found = Set<NativeBadgeTarget>(), selectedRows = IndexSet()
        while row < min(outline.numberOfRows, 16_384) {
            if let node = outline.item(atRow: row), let target = NativeBadges.target(node, mounts: mounts) {
                if expanded.contains(target) {
                    if !outline.isItemExpanded(node) { outline.expandItem(node, expandChildren: false) }
                    if outline.isItemExpanded(node) { found.insert(target) }
                }
                if selected.contains(target) { selectedRows.insert(row) }
            }
            row += 1
        }
        // A move/drop may remove one selected entry. Keep the surviving
        // selection instead of waiting forever for a path that no longer exists.
        outline.selectRowIndexes(selectedRows, byExtendingSelection: false)
        outline.scroll(scrollOrigin)
        return found == expanded
    }
}

/// Grids have no expansion tree, but their selection and clip origin need the
/// same identity-based treatment. Read the host's named nodes array, not views
/// for offscreen items, and never ask its provider to materialize files.
private struct NativeGridState {
    let selected: Set<NativeBadgeTarget>
    let scrollOrigin: NSPoint

    init(grid: NSCollectionView, rows: [NativeBadgeTarget: AnyObject], mounts: [NativeMount],
         deleted: Set<NativeBadgeTarget>, renamed: (from: NativeBadgeTarget, to: NativeBadgeTarget)?) {
        let owner = grid.delegate as? NSViewController
        let values = owner.flatMap { nativeField($0, "nodes") }
        let indexes = grid.selectionIndexPaths.filter { $0.section == 0 }.map(\.item)
        let nodes = values.map { nativeIndexedValues($0, indexes: indexes) } ?? [:]
        selected = Set(nodes.values.compactMap { node -> NativeBadgeTarget? in
            guard let target = NativeBadges.target(node, mounts: mounts), rows[target] != nil,
                  !deleted.contains(where: { $0.mountID == target.mountID && ($0.path == target.path || target.path.hasPrefix($0.path + "/")) }) else { return nil }
            if let renamed, target.mountID == renamed.from.mountID,
               target.path == renamed.from.path || target.path.hasPrefix(renamed.from.path + "/") {
                return NativeBadgeTarget(mountID: target.mountID, path: renamed.to.path + target.path.dropFirst(renamed.from.path.count))
            }
            return target
        })
        scrollOrigin = grid.visibleRect.origin
    }

    func restore(_ grid: NSCollectionView, rows: [NativeBadgeTarget: AnyObject], mounts: [NativeMount]) {
        guard let owner = grid.delegate as? NSViewController,
              let values = nativeField(owner, "nodes") as? any RandomAccessCollection else { return }
        func indexes<C: RandomAccessCollection>(_ values: C) -> Set<IndexPath> {
            Set(values.prefix(16_384).enumerated().compactMap { index, node in
                guard let target = NativeBadges.target(node, mounts: mounts), selected.contains(target), rows[target] != nil else { return nil }
                return IndexPath(item: index, section: 0)
            })
        }
        grid.selectionIndexPaths = indexes(values)
        grid.scroll(scrollOrigin)
    }
}

final class NativeOutlineRefresh {
    private static let pending = NSMapTable<NSView, NativeOutlineRefresh>(keyOptions: .weakMemory, valueOptions: .weakMemory)
    private weak var window: NSWindow?
    private weak var controller: NSViewController?
    private weak var container: NSView?
    private weak var navigationHost: NSViewController?
    private let navigationLocation: NativeNavigationLocation?
    private let root: NativeOutlineRoot
    private let mounts: [NativeMount]
    private let state: NativeOutlineState?
    private let gridState: NativeGridState?
    // Retain old nodes until completion: addresses must not be reused while
    // comparing generations of a listing. Only materialized rows are read.
    private let previousRows: [NativeBadgeTarget: AnyObject]
    private let generations: [String: String]
    private let mountGenerations: () -> [String: String]
    private var timer: Timer?
    private var userInput: Any?
    private var started = ProcessInfo.processInfo.systemUptime
    private(set) var stopped = false
    private var refreshed = false
    private weak var submissionWindow: NSWindow?
    private var awaitingSubmission = false

    convenience init?(controller: NSViewController, selection: NativeSelection, mounts: [NativeMount]) {
        self.init(controller: controller, mounts: mounts,
                  deleted: Set(selection.deletionPaths.map { NativeBadgeTarget(mountID: selection.mount.mountID, path: $0) }))
    }

    init?(controller: NSViewController, mounts: [NativeMount], deleted: Set<NativeBadgeTarget> = [],
          renamed: (from: NativeBadgeTarget, to: NativeBadgeTarget)? = nil,
          mountGenerations: @escaping () -> [String: String] = nativeMountGenerations,
          navigationHost: (NSViewController) -> NSViewController? = NativeOutlineRefresh.navigationHost) {
        guard nativeValidMounts(mounts), let window = controller.view.window,
              let node = nativeField(controller, "root"), let root = NativeOutlineRoot(node, mounts: mounts),
              !mounts.isEmpty else { return nil }
        self.window = window; self.controller = controller; self.container = controller.view.superview
        if let host = navigationHost(controller) {
            guard let location = nativeField(host, "currentLocation").flatMap(NativeNavigationLocation.init) else { return nil }
            self.navigationHost = host; navigationLocation = location
        } else {
            // Offscreen fixtures need no Sheru parent. A real browser with an
            // unknown/missing host cannot safely identify its requested location.
            guard !String(reflecting: type(of: controller)).hasPrefix("Sheru.") else { return nil }
            navigationLocation = nil
        }
        self.root = root; self.mounts = mounts; self.mountGenerations = mountGenerations
        let current = mountGenerations()
        generations = Dictionary(uniqueKeysWithValues: mounts.compactMap { mount in current[mount.root].map { (mount.root, $0) } })
        guard generations.count == mounts.count else { return nil }
        if let outline = nativeDescendants(controller.view, as: NSOutlineView.self).first {
            guard outline.numberOfRows <= 16_384 else { return nil }
            state = NativeOutlineState(outline: outline, mounts: mounts, deleted: deleted, renamed: renamed)
            gridState = nil
            previousRows = Self.rows(outline, mounts: mounts)
        } else if let grid = nativeDescendants(controller.view, as: NSCollectionView.self).first,
                  let rows = Self.rows(grid, mounts: mounts), grid.selectionIndexPaths.count <= NativeBadges.maximumVisibleItems {
            state = nil; gridState = NativeGridState(grid: grid, rows: rows, mounts: mounts, deleted: deleted, renamed: renamed)
            previousRows = rows
        } else { return nil }
        // Empty directories still need a valid restoration token for create
        // and drop. The first new row marks the completed refresh below.
    }

    static func navigationHost(_ controller: NSViewController) -> NSViewController? {
        var parent = controller.parent
        for _ in 0..<16 {
            guard let current = parent else { return nil }
            if String(reflecting: type(of: current)) == "Sheru.ContentViewController" { return current }
            parent = current.parent
        }
        return nil
    }

    private static func rows(_ outline: NSOutlineView, mounts: [NativeMount]) -> [NativeBadgeTarget: AnyObject] {
        var result: [NativeBadgeTarget: AnyObject] = [:]
        for row in 0..<min(outline.numberOfRows, 16_384) {
            guard let node = outline.item(atRow: row), Mirror(reflecting: node).displayStyle == .class,
                  outline.parent(forItem: node) == nil,
                  let target = NativeBadges.target(node, mounts: mounts) else { continue }
            result[target] = node as AnyObject
        }
        return result
    }

    private static func rows(_ grid: NSCollectionView, mounts: [NativeMount]) -> [NativeBadgeTarget: AnyObject]? {
        guard let owner = grid.delegate as? NSViewController,
              let values = nativeField(owner, "nodes") as? any RandomAccessCollection,
              values.count <= 16_384 else { return nil }
        func identities<C: RandomAccessCollection>(_ values: C) -> [NativeBadgeTarget: AnyObject] {
            var rows: [NativeBadgeTarget: AnyObject] = [:]
            for node in values {
                guard Mirror(reflecting: node).displayStyle == .class,
                      let target = NativeBadges.target(node, mounts: mounts) else { continue }
                rows[target] = node as AnyObject
            }
            return rows
        }
        return identities(values)
    }

    /// Explicit cancellation for callers with a known navigation boundary.
    /// Host currentLocation detects a navigation request before root changes.
    /// remoteLoadGeneration also increments for same-location apply/reload and
    /// cannot distinguish navigation from a mutation's expected refresh. Polling
    /// cannot detect an entire away-and-back transition between two ticks.
    static func cancel(in controller: NSViewController) {
        pending.object(forKey: controller.view.superview ?? controller.view)?.stop()
    }

    func begin() {
        guard !stopped, timer == nil || awaitingSubmission else { return }
        awaitingSubmission = false
        startMonitoring()
    }

    /// Keep the pre-dialog tree without restoring it while the name is typed.
    /// Only the intercepted native alert is exempt from input cancellation.
    func waitForSubmission(in dialog: NSWindow) {
        guard !stopped else { return }
        awaitingSubmission = true; submissionWindow = dialog
        startMonitoring()
    }

    func finishSubmission(accepted: Bool) {
        guard accepted else { stop(); return }
        begin()
    }

    private func startMonitoring() {
        started = ProcessInfo.processInfo.systemUptime
        guard timer == nil else { return }
        if let scope = container ?? controller?.view {
            Self.pending.object(forKey: scope)?.stop()
            Self.pending.setObject(self, forKey: scope)
        }
        userInput = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
            self?.handleInput(event)
            return event
        }
        // The timer retains this short-lived restoration across an asynchronous
        // provider refresh. Navigation, user input, remount or timeout cancels it.
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in self.step() }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }

    func handleInput(_ event: NSEvent) {
        if awaitingSubmission, event.window === submissionWindow { return }
        if let submissionWindow, event.window === submissionWindow { stop(); return }
        if let window, event.window === window { stop() }
    }

    func step(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !stopped else { return }
        let current = mountGenerations()
        guard now - started < (awaitingSubmission ? 120 : 8), let window, window.contentView != nil,
              generations.allSatisfy({ current[$0.key] == $0.value }) else { stop(); return }
        if let navigationLocation {
            guard let navigationHost,
                  nativeField(navigationHost, "currentLocation").flatMap(NativeNavigationLocation.init) == navigationLocation else { stop(); return }
        }
        // Never search the whole window: a second tab/pane can show the same
        // root. The host replaces the browser inside its existing container.
        if let controller, controller.view.window === window,
           let node = nativeField(controller, "root"), NativeOutlineRoot(node, mounts: mounts) != root { stop(); return }
        let content = container ?? controller?.view
        guard let content, content.window === window else { stop(); return }
        if awaitingSubmission {
            if submissionWindow == nil { stop() }
            let owners = nativeDescendants(content, as: NSOutlineView.self).filter { !$0.isHiddenOrHasHiddenAncestor }
                .compactMap { $0.delegate as? NSViewController }
                + nativeDescendants(content, as: NSCollectionView.self).filter { !$0.isHiddenOrHasHiddenAncestor }
                .compactMap { $0.delegate as? NSViewController }
            if owners.contains(where: { owner in
                guard let node = nativeField(owner, "root") else { return true }
                return NativeOutlineRoot(node, mounts: mounts) != root
            }) { stop() }
            return
        }
        for outline in nativeDescendants(content, as: NSOutlineView.self) where !outline.isHiddenOrHasHiddenAncestor {
            guard let owner = outline.delegate as? NSViewController, let node = nativeField(owner, "root"),
                  NativeOutlineRoot(node, mounts: mounts) == root else { stop(); return }
            let rows = Self.rows(outline, mounts: mounts)
            // A changed root or a missing deleted row alone can be the empty
            // loading phase. Require replacement/new top-level row data first;
            // editing a child must not complete before the later root refresh.
            if !refreshed {
                refreshed = rows.contains { target, node in
                    guard let previous = previousRows[target] else { return true }
                    return node !== previous
                }
            }
            guard refreshed, !rows.isEmpty else { return }
            guard let state else { stop(); return }
            if state.restore(outline, mounts: mounts) { stop() }
            return
        }
        if let gridState {
            for grid in nativeDescendants(content, as: NSCollectionView.self) where !grid.isHiddenOrHasHiddenAncestor {
                guard let owner = grid.delegate as? NSViewController, let node = nativeField(owner, "root"),
                      NativeOutlineRoot(node, mounts: mounts) == root else { stop(); return }
                guard let rows = Self.rows(grid, mounts: mounts), !rows.isEmpty else { return }
                guard rows.contains(where: { target, node in previousRows[target].map { $0 !== node } ?? true }) else { return }
                gridState.restore(grid, rows: rows, mounts: mounts); stop(); return
            }
        }
        // A replacement browser may not exist during its asynchronous load.
    }

    func stop() {
        stopped = true
        timer?.invalidate(); timer = nil
        if let userInput { NSEvent.removeMonitor(userInput); self.userInput = nil }
    }

    deinit { stop() }
}

enum NativeOutlineHooks {
    /// Static 0.1.17 evidence: .test-work/sheru-objc-metadata.txt lists the
    /// FileBrowserViewController ObjC methods and named rename fields; nm /
    /// swift-demangle identifies controlTextDidEndEditing and paste actions.
    /// This establishes entry points, not live acceptance of this bridge.
    /// Rename is armed at commit, not beginRename (typing cancels the guard).
    /// Mutation hooks below have a separate prepare callback so the bridge can
    /// resolve FileBrowserViewController to its active list/grid child without
    /// changing paste destination handling.
    static func install(on cls: AnyClass,
                        prepare: @escaping (NSViewController, NSNotification?) -> NativeOutlineRefresh?) {
        for name in ["controlTextDidEndEditing:", "paste:", "pasteAndMove:", "duplicate:"] {
            let selector = NSSelectorFromString(name)
            guard let inherited = class_getInstanceMethod(cls, selector),
                  let encoding = method_getTypeEncoding(inherited), String(cString: encoding) == "v24@0:8@16" else { continue }
            // class_getInstanceMethod may return the superclass Method. Add an
            // override first so installing on a subclass never patches its parent.
            class_addMethod(cls, selector, method_getImplementation(inherited), encoding)
            guard let method = class_getInstanceMethod(cls, selector) else { continue }
            typealias Action = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
            let hook: @convention(block) (AnyObject, AnyObject?) -> Void = { object, sender in
                if let controller = object as? NSViewController {
                    if name != "controlTextDidEndEditing:" || sender is NSNotification {
                        prepare(controller, name == "controlTextDidEndEditing:" ? sender as? NSNotification : nil)?.begin()
                    }
                }
                original(object, selector, sender)
            }
            method_setImplementation(method, imp_implementationWithBlock(hook))
        }
    }

    private static var installedMutations = Set<String>()

    private static func mutationMethod(_ cls: AnyClass, _ name: String, encoding expected: String) -> Method? {
        let selector = NSSelectorFromString(name)
        let key = NSStringFromClass(cls) + ":" + name
        guard !installedMutations.contains(key), let inherited = class_getInstanceMethod(cls, selector),
              let encoding = method_getTypeEncoding(inherited), String(cString: encoding) == expected else { return nil }
        // FileList/IconGrid inherit creation actions from FileBrowser. Installing all
        // three classes must not wrap an already hooked inherited action twice.
        var ancestor: AnyClass? = class_getSuperclass(cls)
        while let parent = ancestor {
            if installedMutations.contains(NSStringFromClass(parent) + ":" + name),
               class_getInstanceMethod(parent, selector) == inherited { return nil }
            ancestor = class_getSuperclass(parent)
        }
        class_addMethod(cls, selector, method_getImplementation(inherited), encoding)
        guard let method = class_getInstanceMethod(cls, selector) else { return nil }
        installedMutations.insert(key)
        return method
    }

    /// Required bridge wiring: install on FileBrowserViewController for
    /// newFolder:/newFile:, and on the actual list/grid delegate classes for acceptDrop.
    /// prepare must resolve the action owner to the active browser and use the
    /// bridge's authenticated, fresh mount snapshot. Unsupported methods opt out.
    static func installMutations(on cls: AnyClass, prepare: @escaping (NSViewController) -> NativeOutlineRefresh?) {
        // 0.1.17 metadata identifies both creation actions as v24@0:8@16;
        // nm confirms newFolder(Any?)/newFile(Any?) -> Void at 0x10005d058/68.
        for name in ["newFolder:", "newFile:"] {
            guard let method = mutationMethod(cls, name, encoding: "v24@0:8@16") else { continue }
            let selector = NSSelectorFromString(name)
            NativeNewFolderDialogs.install()
            typealias Action = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
            let hook: @convention(block) (AnyObject, AnyObject?) -> Void = { object, sender in
                guard let controller = object as? NSViewController, let refresh = prepare(controller) else {
                    original(object, selector, sender); return
                }
                NativeNewFolderDialogs.perform(refresh: refresh, window: controller.view.window) {
                    original(object, selector, sender)
                }
            }
            method_setImplementation(method, imp_implementationWithBlock(hook))
        }
        // Sheru 0.1.17 FileList method metadata: B48@0:8@16@24@32q40,
        // IMP 0x10006b1a0; nm also establishes the Swift Bool / Int signature.
        let outlineName = "outlineView:acceptDrop:item:childIndex:"
        if let method = mutationMethod(cls, outlineName, encoding: "B48@0:8@16@24@32q40") {
            let selector = NSSelectorFromString(outlineName)
            typealias Action = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, AnyObject?, Int) -> Bool
            let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
            let hook: @convention(block) (AnyObject, AnyObject, AnyObject, AnyObject?, Int) -> Bool = { object, outline, info, item, index in
                let refresh = (object as? NSViewController).flatMap(prepare)
                let accepted = original(object, selector, outline, info, item, index)
                if accepted { refresh?.begin() } else { refresh?.stop() }
                return accepted
            }
            method_setImplementation(method, imp_implementationWithBlock(hook))
        }
        // AppKit NSCollectionView.h specifies object indexPath vs NSInteger
        // index and NSInteger dropOperation. The installed 0.1.17 grid has no
        // acceptDrop implementation; protocol selector strings alone never arm
        // this wrapper. Future hosts must also supply this exact runtime ABI.
        let gridName = "collectionView:acceptDrop:indexPath:dropOperation:"
        if let method = mutationMethod(cls, gridName, encoding: "B48@0:8@16@24@32q40") {
            let selector = NSSelectorFromString(gridName)
            typealias Action = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, AnyObject, Int) -> Bool
            let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
            let hook: @convention(block) (AnyObject, AnyObject, AnyObject, AnyObject, Int) -> Bool = { object, grid, info, indexPath, operation in
                let refresh = (object as? NSViewController).flatMap(prepare)
                let accepted = original(object, selector, grid, info, indexPath, operation)
                if accepted { refresh?.begin() } else { refresh?.stop() }
                return accepted
            }
            method_setImplementation(method, imp_implementationWithBlock(hook))
        }
        let legacyName = "collectionView:acceptDrop:index:dropOperation:"
        if let method = mutationMethod(cls, legacyName, encoding: "B48@0:8@16@24q32q40") {
            let selector = NSSelectorFromString(legacyName)
            typealias Action = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, Int, Int) -> Bool
            let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
            let hook: @convention(block) (AnyObject, AnyObject, AnyObject, Int, Int) -> Bool = { object, grid, info, index, operation in
                let refresh = (object as? NSViewController).flatMap(prepare)
                let accepted = original(object, selector, grid, info, index, operation)
                if accepted { refresh?.begin() } else { refresh?.stop() }
                return accepted
            }
            method_setImplementation(method, imp_implementationWithBlock(hook))
        }
    }

    static func rename(controller: NSViewController, notification: NSNotification, mounts: [NativeMount])
        -> (from: NativeBadgeTarget, to: NativeBadgeTarget)? {
        guard let field = nativeField(controller, "renameField") as? NSTextField,
              notification.object as? NSTextField === field,
              nativeField(controller, "renameCancelled") as? Bool == false,
              let original = nativeField(controller, "renameOriginalName") as? String,
              field.stringValue != original, !field.stringValue.isEmpty, !field.stringValue.contains("/"),
              let node = nativeField(controller, "renamingNode"), let from = NativeBadges.target(node, mounts: mounts),
              !from.path.isEmpty else { return nil }
        let parent = from.path.split(separator: "/").dropLast().joined(separator: "/")
        let path = (parent.isEmpty ? "" : parent + "/") + field.stringValue
        guard NativeSelection.relativePath(path) == path else { return nil }
        return (from, NativeBadgeTarget(mountID: from.mountID, path: path))
    }
}

/// Only alerts synchronously opened by a wrapped newFolder/newFile action qualify.
/// Never inspect titles, invoke a private Swift closure, or replace the native
/// create/rename operation. NSAlert ABI comes from the SDK and is checked again
/// on the running class before a C function pointer is formed.
enum NativeNewFolderDialogs {
    private final class Context {
        let refresh: NativeOutlineRefresh
        weak var window: NSWindow?
        var sawDialog = false
        init(_ refresh: NativeOutlineRefresh, window: NSWindow?) { self.refresh = refresh; self.window = window }
    }
    private static var active: Context?
    private static var installed = Set<ObjectIdentifier>()

    static func perform(refresh: NativeOutlineRefresh, window: NSWindow?, action: () -> Void) {
        let previous = active
        let context = Context(refresh, window: window)
        active = context
        defer { active = previous }
        action()
        // Both 0.1.17 native FileBrowser actions use createNewItem for an untitled item
        // directly and refreshes/renames it. No dialog result exists on that path.
        if !context.sawDialog {
            if window?.attachedSheet == nil { refresh.begin() } else { refresh.stop() }
        }
    }

    private static func context(for alert: NSAlert, parent: NSWindow? = nil) -> Context? {
        guard Thread.isMainThread, let context = active, !context.sawDialog,
              context.window != nil, parent == nil || parent === context.window else { return nil }
        context.sawDialog = true
        // Error/confirmation alerts are not a folder-name submission.
        guard let accessory = alert.accessoryView,
              nativeDescendants(accessory, as: NSTextField.self).contains(where: { $0.isEditable }) else {
            context.refresh.stop(); return nil
        }
        return context
    }

    static func install(on cls: AnyClass = NSAlert.self) {
        guard installed.insert(ObjectIdentifier(cls)).inserted else { return }
        let modal = #selector(NSAlert.runModal)
        if let inherited = class_getInstanceMethod(cls, modal), let encoding = method_getTypeEncoding(inherited),
           String(cString: encoding) == "q16@0:8" {
            class_addMethod(cls, modal, method_getImplementation(inherited), encoding)
            if let method = class_getInstanceMethod(cls, modal) {
                typealias Action = @convention(c) (AnyObject, Selector) -> Int
                let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
                let hook: @convention(block) (NSAlert) -> Int = { alert in
                    let context = context(for: alert)
                    context?.refresh.waitForSubmission(in: alert.window)
                    let result = original(alert, modal)
                    context?.refresh.finishSubmission(accepted: result == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
                    return result
                }
                method_setImplementation(method, imp_implementationWithBlock(hook))
            }
        }
        let sheet = #selector(NSAlert.beginSheetModal(for:completionHandler:))
        if let inherited = class_getInstanceMethod(cls, sheet), let encoding = method_getTypeEncoding(inherited),
           String(cString: encoding) == "v32@0:8@16@?24" {
            class_addMethod(cls, sheet, method_getImplementation(inherited), encoding)
            if let method = class_getInstanceMethod(cls, sheet) {
                typealias Completion = @convention(block) (Int) -> Void
                typealias Action = @convention(c) (AnyObject, Selector, NSWindow, Completion?) -> Void
                let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
                let hook: @convention(block) (NSAlert, NSWindow, Completion?) -> Void = { alert, window, completion in
                    guard let context = context(for: alert, parent: window) else {
                        original(alert, sheet, window, completion); return
                    }
                    context.refresh.waitForSubmission(in: alert.window)
                    let submitted: Completion = { result in
                        context.refresh.finishSubmission(accepted: result == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
                        completion?(result)
                    }
                    original(alert, sheet, window, submitted)
                }
                method_setImplementation(method, imp_implementationWithBlock(hook))
            }
        }
    }
}
