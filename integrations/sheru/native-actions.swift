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
        guard found == expanded, selectedRows.count == selected.count else { return false }
        outline.selectRowIndexes(selectedRows, byExtendingSelection: false)
        outline.scroll(scrollOrigin)
        return true
    }
}

final class NativeOutlineRefresh {
    private static let pending = NSMapTable<NSView, NativeOutlineRefresh>(keyOptions: .weakMemory, valueOptions: .weakMemory)
    private weak var window: NSWindow?
    private weak var controller: NSViewController?
    private weak var container: NSView?
    private let root: NativeOutlineRoot
    private let mounts: [NativeMount]
    private let state: NativeOutlineState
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

    convenience init?(controller: NSViewController, selection: NativeSelection, mounts: [NativeMount]) {
        self.init(controller: controller, mounts: mounts,
                  deleted: Set(selection.deletionPaths.map { NativeBadgeTarget(mountID: selection.mount.mountID, path: $0) }))
    }

    init?(controller: NSViewController, mounts: [NativeMount], deleted: Set<NativeBadgeTarget> = [],
          renamed: (from: NativeBadgeTarget, to: NativeBadgeTarget)? = nil,
          mountGenerations: @escaping () -> [String: String] = nativeMountGenerations) {
        guard let window = controller.view.window,
              let node = nativeField(controller, "root"), let root = NativeOutlineRoot(node, mounts: mounts),
              let outline = nativeDescendants(controller.view, as: NSOutlineView.self).first,
              outline.numberOfRows <= 16_384 else { return nil }
        self.window = window; self.controller = controller; self.container = controller.view.superview
        self.root = root; self.mounts = mounts; self.mountGenerations = mountGenerations
        let current = mountGenerations()
        generations = Dictionary(uniqueKeysWithValues: mounts.compactMap { mount in current[mount.root].map { (mount.root, $0) } })
        guard !generations.isEmpty else { return nil }
        state = NativeOutlineState(outline: outline, mounts: mounts, deleted: deleted, renamed: renamed)
        previousRows = Self.rows(outline, mounts: mounts)
        guard !previousRows.isEmpty else { return nil }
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

    func begin() {
        guard !stopped, timer == nil else { return }
        if let scope = container ?? controller?.view {
            Self.pending.object(forKey: scope)?.stop()
            Self.pending.setObject(self, forKey: scope)
        }
        started = ProcessInfo.processInfo.systemUptime
        userInput = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
            self?.handleInput(event)
            return event
        }
        // The timer retains this short-lived restoration across an asynchronous
        // provider refresh. Navigation, user input, remount or timeout cancels it.
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in self.step() }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }

    func handleInput(_ event: NSEvent) {
        if let window, event.window === window { stop() }
    }

    func step(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !stopped else { return }
        let current = mountGenerations()
        guard now - started < 8, let window, window.contentView != nil,
              generations.allSatisfy({ current[$0.key] == $0.value }) else { stop(); return }
        // Never search the whole window: a second tab/pane can show the same
        // root. The host replaces the browser inside its existing container.
        if let controller, controller.view.window === window,
           let node = nativeField(controller, "root"), NativeOutlineRoot(node, mounts: mounts) != root { stop(); return }
        let content = container ?? controller?.view
        guard let content, content.window === window else { stop(); return }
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
            if state.restore(outline, mounts: mounts) { stop() }
            return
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
    /// Other menu operations/dialogs and drag/drop are deliberately not hooked.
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
