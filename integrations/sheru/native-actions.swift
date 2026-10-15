import AppKit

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

/// Capture identity rather than row numbers: a refreshed, sorted listing has
/// new node objects. Expanding the old objects cannot restore that listing.
struct NativeOutlineState {
    let expanded: Set<NativeBadgeTarget>
    let selected: Set<NativeBadgeTarget>
    let scrollOrigin: NSPoint

    init(outline: NSOutlineView, mounts: [NativeMount], deleted: Set<NativeBadgeTarget>) {
        var expanded = Set<NativeBadgeTarget>(), selected = Set<NativeBadgeTarget>()
        for row in 0..<min(outline.numberOfRows, 16_384) {
            guard let node = outline.item(atRow: row), let target = NativeBadges.target(node, mounts: mounts),
                  !deleted.contains(where: { $0.mountID == target.mountID && ($0.path == target.path || target.path.hasPrefix($0.path + "/")) }) else { continue }
            if outline.isItemExpanded(node) { expanded.insert(target) }
            if outline.selectedRowIndexes.contains(row) { selected.insert(target) }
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
        if !selectedRows.isEmpty { outline.selectRowIndexes(selectedRows, byExtendingSelection: false) }
        outline.scroll(scrollOrigin)
        return found == expanded
    }
}

final class NativeOutlineRefresh {
    private weak var window: NSWindow?
    private let root: NativeBadgeTarget
    private let mounts: [NativeMount]
    private let state: NativeOutlineState
    private let deleted: Set<NativeBadgeTarget>
    private let previousOutline: ObjectIdentifier
    private let previousRoot: ObjectIdentifier?
    private let generation: String
    private var timer: Timer?
    private var userInput: Any?
    private var started = ProcessInfo.processInfo.systemUptime

    init?(controller: NSViewController, selection: NativeSelection, mounts: [NativeMount]) {
        guard let window = controller.view.window,
              let node = nativeField(controller, "root"), let root = NativeBadges.target(node, mounts: mounts),
              let outline = nativeDescendants(controller.view, as: NSOutlineView.self).first else { return nil }
        self.window = window; self.root = root; self.mounts = mounts
        deleted = Set(selection.deletionPaths.map { NativeBadgeTarget(mountID: selection.mount.mountID, path: $0) })
        state = NativeOutlineState(outline: outline, mounts: mounts, deleted: deleted)
        previousOutline = ObjectIdentifier(outline)
        previousRoot = Mirror(reflecting: node).displayStyle == .class ? ObjectIdentifier(node as AnyObject) : nil
        generation = selection.generation
    }

    func begin() {
        started = ProcessInfo.processInfo.systemUptime
        userInput = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
            self?.stop(); return event
        }
        // The timer retains this short-lived restoration across an asynchronous
        // provider refresh. Navigation, user input, remount or timeout cancels it.
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in self.step() }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }

    private func step() {
        guard ProcessInfo.processInfo.systemUptime - started < 8, let window, window.isVisible,
              let mount = mounts.first(where: { $0.mountID == root.mountID }),
              nativeMountGeneration(mount.root) == generation, let content = window.contentView else { stop(); return }
        for outline in nativeDescendants(content, as: NSOutlineView.self) {
            guard let controller = outline.delegate as? NSViewController,
                  let node = nativeField(controller, "root"), NativeBadges.target(node, mounts: mounts) == root else { continue }
            let rootIdentity = Mirror(reflecting: node).displayStyle == .class ? ObjectIdentifier(node as AnyObject) : nil
            let visibleTargets = Set((0..<min(outline.numberOfRows, 16_384)).compactMap { row in
                outline.item(atRow: row).flatMap { NativeBadges.target($0, mounts: mounts) }
            })
            let refreshed = ObjectIdentifier(outline) != previousOutline || rootIdentity != previousRoot || deleted.isDisjoint(with: visibleTargets)
            guard refreshed else { return }
            if state.restore(outline, mounts: mounts) { stop() }
            return
        }
        // A replacement browser may not exist during its asynchronous load.
    }

    private func stop() {
        timer?.invalidate(); timer = nil
        if let userInput { NSEvent.removeMonitor(userInput); self.userInput = nil }
    }

    deinit { stop() }
}
