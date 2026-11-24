import AppKit
import QuickLookUI
import ObjectiveC

/// Quick Look can resolve the host window/controller rather than visit a
/// transient responder inserted after an outline view. Route its public ObjC
/// control callbacks only for registered instances; unrelated instances retain
/// their original implementation. Associations are weak and cleared on end.
protocol NativePreviewControlTarget: AnyObject {
    func acceptsControl() -> Bool
    func beginControl(_ panel: QLPreviewPanel?, owner: NSObject)
    func endControl(_ panel: QLPreviewPanel?, owner: NSObject)
}

private final class NativePreviewControlReference: NSObject {
    weak var target: NativePreviewControlTarget?
    init(_ target: NativePreviewControlTarget) { self.target = target }
}

enum NativePreviewControlHooks {
    private static var association: UInt8 = 0
    private static var installed: UInt8 = 0

    static func target(for object: NSObject) -> NativePreviewControlTarget? {
        (objc_getAssociatedObject(object, &association) as? NativePreviewControlReference)?.target
    }
    static func bind(_ object: NSObject, to target: NativePreviewControlTarget) {
        objc_setAssociatedObject(object, &association, NativePreviewControlReference(target), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    static func unbind(_ object: NSObject, from target: NativePreviewControlTarget) {
        if self.target(for: object) === target { objc_setAssociatedObject(object, &association, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// Start at the actual first responder. A view may already accept Quick
    /// Look before AppKit reaches the view/window controller or our splice.
    /// Install on the concrete class so a host subclass override cannot win.
    static func bindRoute(_ candidates: [NSObject], to target: NativePreviewControlTarget) -> [NSObject] {
        var seen = Set<ObjectIdentifier>()
        let owners = candidates.filter { seen.insert(ObjectIdentifier($0)).inserted }
        for owner in owners {
            install(on: type(of: owner))
            bind(owner, to: target)
        }
        return owners
    }

    static func install(on cls: AnyClass) {
        guard objc_getAssociatedObject(cls, &installed) == nil else { return }
        for name in ["acceptsPreviewPanelControl:", "beginPreviewPanelControl:", "endPreviewPanelControl:"] {
            let selector = NSSelectorFromString(name)
            let method = class_getInstanceMethod(cls, selector)
            if let method {
                guard method_getNumberOfArguments(method) == 3,
                      let encoding = method_getTypeEncoding(method),
                      ["B", "c", "v"].contains(String(cString: encoding).prefix(1).description) else { continue }
            }
            let implementation = method.map(method_getImplementation)
            let replacement: IMP
            let fallbackEncoding = name.hasPrefix("accepts") ? "B@:@" : "v@:@"
            if name.hasPrefix("accepts") {
                typealias Accept = @convention(c) (AnyObject, Selector, QLPreviewPanel?) -> Bool
                let original = implementation.map { unsafeBitCast($0, to: Accept.self) }
                let hook: @convention(block) (NSObject, QLPreviewPanel?) -> Bool = { object, panel in
                    if let target = target(for: object) { return target.acceptsControl() }
                    return original?(object, selector, panel) ?? false
                }
                replacement = imp_implementationWithBlock(hook)
            } else {
                typealias Control = @convention(c) (AnyObject, Selector, QLPreviewPanel?) -> Void
                let original = implementation.map { unsafeBitCast($0, to: Control.self) }
                let hook: @convention(block) (NSObject, QLPreviewPanel?) -> Void = { object, panel in
                    if let target = target(for: object) {
                        if name.hasPrefix("begin") { target.beginControl(panel, owner: object) }
                        else { target.endControl(panel, owner: object) }
                    } else { original?(object, selector, panel) }
                }
                replacement = imp_implementationWithBlock(hook)
            }
            let added: Bool
            if let encoding = method.flatMap(method_getTypeEncoding) {
                added = class_addMethod(cls, selector, replacement, encoding)
            } else {
                added = fallbackEncoding.withCString { class_addMethod(cls, selector, replacement, $0) }
            }
            if !added {
                if let method { method_setImplementation(method, replacement) }
            }
        }
        objc_setAssociatedObject(cls, &installed, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}

/// A reversible splice preserves the original responder chain. Both references
/// from AppKit are unsafe/unretained; retain the saved successor until detached.
final class NativePreviewResponderLink {
    private weak var anchor: NSResponder?
    private weak var inserted: NSResponder?
    private var successor: NSResponder?

    @discardableResult
    func attach(_ responder: NSResponder, after anchor: NSResponder) -> Bool {
        detach()
        guard responder !== anchor else { return false }
        var cursor: NSResponder? = anchor
        var visited = Set<ObjectIdentifier>()
        while let current = cursor {
            guard visited.count < 256, visited.insert(ObjectIdentifier(current)).inserted, current !== responder else { return false }
            cursor = current.nextResponder
        }
        self.anchor = anchor; inserted = responder; successor = anchor.nextResponder
        responder.nextResponder = successor; anchor.nextResponder = responder
        return true
    }

    func detach() {
        if let inserted {
            var cursor = anchor
            var visited = Set<ObjectIdentifier>()
            while let current = cursor, visited.count < 256, visited.insert(ObjectIdentifier(current)).inserted {
                if current.nextResponder === inserted {
                    current.nextResponder = inserted.nextResponder
                    break
                }
                cursor = current.nextResponder
            }
            inserted.nextResponder = nil
        }
        anchor = nil; inserted = nil; successor = nil
    }
    deinit { detach() }
}

enum NativePreviewShortcut {
    static func matches(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.keyCode == 49 &&
            event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    }
    static func navigation(_ event: NSEvent) -> Bool {
        event.type == .keyDown && [123, 124, 125, 126].contains(event.keyCode) &&
            event.modifierFlags.intersection([.command, .control, .option]).isEmpty
    }
    static func escape(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.keyCode == 53 &&
            event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    }
    static func valid(_ items: [NativeOpenItem]) -> Bool {
        !items.isEmpty && items.count <= 256 && Set(items.map(\.key)).count == items.count &&
            items.allSatisfy { nativeValidMounts([$0.mount]) && !$0.path.isEmpty && NativeSelection.relativePath($0.path) == $0.path && !$0.generation.isEmpty }
    }
    static func nextIndex(_ current: Int, delta: Int, count: Int) -> Int? {
        guard count > 0, current >= 0, current < count, delta == -1 || delta == 1 else { return nil }
        if delta == -1 { return max(0, current - 1) }
        return current == count - 1 ? current : current + 1
    }
}

/// Preview also accepts folders, without changing Open's folder-navigation
/// policy. Resolve only explicit UI nodes through the same mount boundary.
enum NativePreviewCapture {
    static func capture(_ nodes: [Any], mounts: [NativeMount], roots: [String],
                        generation: (String) -> String?) -> NativeOpenCapture.Result {
        guard nodes.contains(where: { NativeOpenCapture.owns($0, roots: roots) }) else { return .native }
        guard !nodes.isEmpty, nodes.count <= 256 else { return .rejected("请选择最多 256 个项目。") }
        var result: [NativeOpenItem] = []
        var generations: [String: String] = [:]
        for node in nodes {
            if let url = (nativeField(node, "localURL") ?? nativeField(node, "url")) as? URL,
               url.path != url.standardizedFileURL.path { return .rejected("文件路径包含越界或非规范组件。") }
            guard NativeOpenCapture.owns(node, roots: roots),
                  let directory = nativeField(node, "isDirectory") as? Bool,
                  let target = NativeBadges.target(node, mounts: mounts), !target.path.isEmpty,
                  let mount = mounts.first(where: { $0.mountID == target.mountID }),
                  let identity = generations[mount.root] ?? generation(mount.root) else { return .rejected("请选择同一 CloudMount 文件视图内的普通文件或文件夹；整个连接的文件夹不能预览。") }
            generations[mount.root] = identity
            let item = NativeOpenItem(mount: mount, path: target.path, generation: identity, isDirectory: directory)
            if !result.contains(item) { result.append(item) }
        }
        return .files(result)
    }
}

final class NativePreviewTicket {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw bridgeError("预览已取消。") }
    }
}

/// Only metadata/status are requested here. This path does not call the
/// resolver's application query, NSWorkspace, read, download, or export APIs.
final class NativePreviewValidation {
    private let resolver: NativeOpenResolving
    private let worker = DispatchQueue(label: "com.sigurd.cloudmount.preview-validate", qos: .userInitiated)
    init(resolver: NativeOpenResolving) { self.resolver = resolver }

    @discardableResult
    func check(_ items: [NativeOpenItem], completion: @escaping (Error?) -> Void) -> NativePreviewTicket {
        let ticket = NativePreviewTicket()
        worker.async {
            var failure: Error?
            do {
                try ticket.check()
                guard NativePreviewShortcut.valid(items) else { throw bridgeError("预览选择无效，请选择最多 256 个普通文件或文件夹。") }
                try self.checkIdentity(items)
                for item in items {
                    try ticket.check()
                    let status = try self.resolver.status(item)
                    guard status.mountID == item.mount.mountID, status.root == item.mount.root,
                          status.initialized else { throw bridgeError("无法确认这个文件所在的连接。") }
                    let cached = status.cached.map { $0[item.path] == true } ?? (status.badges[item.path] == "ready")
                    // Identity-blocked mounts still serve complete cached bytes.
                    guard !status.identityBlocked || cached else {
                        throw bridgeError("这个连接的同步暂停了，「\(item.path)」还没有完整下载到这台 Mac，暂时不能预览。")
                    }
                    guard status.online || cached else { throw bridgeError("现在没有网络，「\(item.path)」还没有完整下载到这台 Mac，暂时不能预览。") }
                    try self.resolver.validateFile(item)
                    try self.checkIdentity([item])
                }
                try self.checkIdentity(items)
                try ticket.check()
            } catch { failure = error }
            DispatchQueue.main.async { completion(failure) }
        }
        return ticket
    }

    func identity(_ items: [NativeOpenItem], completion: @escaping (Error?) -> Void) {
        worker.async {
            let failure: Error?
            do { try self.checkIdentity(items); failure = nil } catch { failure = error }
            DispatchQueue.main.async { completion(failure) }
        }
    }

    private func checkIdentity(_ items: [NativeOpenItem]) throws {
        var checked: [String: String] = [:]
        for item in items {
            let identity = checked[item.mount.root] ?? resolver.generation(item.mount.root)
            guard identity == item.generation else {
                throw bridgeError("连接已断开或重新连接过，预览已停止。请重新选择文件。")
            }
            checked[item.mount.root] = identity
        }
    }
}

final class NativePreviewItem: NSObject, QLPreviewItem {
    let item: NativeOpenItem
    private let generation: (String) -> String?
    var available = true
    init(_ item: NativeOpenItem, generation: @escaping (String) -> String? = nativeMountGeneration) {
        self.item = item; self.generation = generation
    }
    // MNT_NOWAIT checks kernel state only; no NFS stat or file reads on main.
    var previewItemURL: URL? { available && generation(item.mount.root) == item.generation ? item.url : nil }
    var previewItemTitle: String? { item.url.lastPathComponent }
}

/// This responder is inserted *before* Sheru's controller, after the existing
/// first responder. Quick Look alone calls accepts/begin/end; never invoke those
/// callbacks manually or set panel properties without owning the panel.
final class NativePreviewSession: NSResponder, QLPreviewPanelDataSource, QLPreviewPanelDelegate, NativePreviewControlTarget {
    private(set) var items: [NativePreviewItem]
    weak var sourceWindow: NSWindow?
    private weak var sourceResponder: NSResponder?
    private weak var panel: QLPreviewPanel?
    private let link = NativePreviewResponderLink()
    private var eligible = true
    private var ending = false
    private var closing = false
    private var owners: [NSObject] = []
    private weak var controlOwner: NSObject?
    var onEnd: (() -> Void)?
    var onFailure: (() -> Void)?
    var onNavigate: ((NSEvent) -> Bool)?

    init(items: [NativeOpenItem], window: NSWindow?) {
        self.items = items.map { NativePreviewItem($0) }; sourceWindow = window
        super.init()
    }
    required init?(coder: NSCoder) { nil }

    func present() -> Bool {
        guard let window = sourceWindow, window.isVisible, window.attachedSheet == nil,
              let first = window.firstResponder else { return false }
        sourceResponder = first
        registerOwners(window)
        // Keep the reversible splice as an additional route for plain AppKit
        // chains; the host/window callbacks no longer depend on it being visited.
        _ = link.attach(self, after: first)
        guard let preview = QLPreviewPanel.shared() else { finish(); return false }
        panel = preview
        // Scan while the source still owns the key window, then scan again
        // after ordering. Both changes use Quick Look's real control callbacks.
        preview.updateController()
        preview.makeKeyAndOrderFront(nil)
        preview.updateController()
        DispatchQueue.main.async { [weak self, weak preview] in
            guard let self, !self.ending, let preview else { return }
            preview.updateController()
            if !self.controls(preview) { let failure = self.onFailure; self.close(); failure?() }
        }
        return true
    }

    private func registerOwners(_ window: NSWindow) {
        var candidates: [NSObject] = [window]
        if let first = window.firstResponder { candidates.append(first) }
        if let delegate = window.delegate as? NSObject { candidates.append(delegate) }
        if let controller = window.windowController {
            candidates.append(controller)
        }
        if let controller = NativeDeleteShortcut.controller(in: window) {
            var current: NSViewController? = controller
            for _ in 0..<32 {
                guard let value = current else { break }
                if NativeOpen.isHost(value) {
                    candidates.append(value)
                }
                current = value.parent
            }
        }
        if let controller = window.contentViewController {
            candidates.append(controller)
        }
        owners = NativePreviewControlHooks.bindRoute(candidates, to: self)
    }

    private func controls(_ panel: QLPreviewPanel) -> Bool {
        let current = panel.currentController as AnyObject?
        return current === self || owners.contains { current === $0 }
    }
    func acceptsControl() -> Bool { eligible && !items.isEmpty && sourceWindow?.isVisible == true }
    func beginControl(_ panel: QLPreviewPanel?, owner: NSObject) {
        guard eligible, let panel else { return }
        controlOwner = owner
        configure(panel)
    }
    func endControl(_ panel: QLPreviewPanel?, owner: NSObject) {
        // A controller handoff can begin on a new owner before a delayed end
        // from the old one. Only the owner that configured us may end us.
        guard controlOwner === owner else { return }
        releaseControl(panel)
    }

    var isVisible: Bool { panel?.isVisible == true }
    func matchesWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window === sourceWindow || window === panel
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        acceptsControl()
    }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard eligible, let panel else { return }
        controlOwner = self
        configure(panel)
    }
    private func configure(_ panel: QLPreviewPanel) {
        self.panel = panel
        panel.dataSource = self; panel.delegate = self
        panel.currentPreviewItemIndex = 0
        panel.reloadData()
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard controlOwner === self else { return }
        releaseControl(panel)
    }
    private func releaseControl(_ panel: QLPreviewPanel?) {
        if panel?.dataSource === self { panel?.dataSource = nil }
        if panel?.delegate as AnyObject? === self { panel?.delegate = nil }
        self.panel = nil
        finish()
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { items.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard items.indices.contains(index) else { return nil }
        return items[index]
    }
    /// The local event monitor also calls this because PDF/text Quick Look
    /// views can consume arrows before QLPreviewPanelDelegate sees the event.
    func handle(_ event: NSEvent) -> Bool {
        guard isVisible, matchesWindow(event.window ?? NSApp.keyWindow) else { return false }
        if NativePreviewShortcut.matches(event) || NativePreviewShortcut.escape(event) {
            if !event.isARepeat { close() }
            return true
        }
        guard NativePreviewShortcut.navigation(event) else { return false }
        // Finder's horizontal arrows browse a multi-selection within Quick
        // Look; other arrows go to the actual list/grid, preserving its order,
        // expanded tree, geometry and Shift selection behavior.
        if items.count > 1, [123, 124].contains(event.keyCode), !event.modifierFlags.contains(.shift),
           let panel, controls(panel) {
            let delta = event.keyCode == 123 ? -1 : 1
            if let index = NativePreviewShortcut.nextIndex(panel.currentPreviewItemIndex, delta: delta, count: items.count) {
                panel.currentPreviewItemIndex = index
            }
            return true
        }
        return onNavigate?(event) ?? false
    }
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event else { return false }
        return handle(event)
    }

    func replace(_ next: [NativeOpenItem]) {
        guard !ending, !closing, NativePreviewShortcut.valid(next) else { return }
        for item in items { item.available = false }
        items = next.map { NativePreviewItem($0) }
        if let panel, controls(panel) {
            panel.reloadData()
            panel.currentPreviewItemIndex = 0
        }
    }
    func windowWillClose(_ notification: Notification) { close() }

    func close() {
        guard !ending, !closing else { return }
        closing = true
        let restoreFocus = panel?.isKeyWindow == true
        eligible = false
        for item in items { item.available = false }
        if let panel, controls(panel) {
            panel.orderOut(nil)
            link.detach()
            panel.updateController() // causes Quick Look to invoke end itself
            // Some hosts defer the controller update. It is safe to clear our
            // own pointers while still controlling it, before releasing self.
            if controls(panel) {
                if panel.dataSource === self { panel.dataSource = nil }
                if panel.delegate as AnyObject? === self { panel.delegate = nil }
            }
        }
        finish()
        if restoreFocus, let window = sourceWindow, window.isVisible, window.attachedSheet == nil {
            window.makeKeyAndOrderFront(nil)
            if let view = sourceResponder as? NSView, view.window === window { window.makeFirstResponder(view) }
        }
    }

    private func finish() {
        guard !ending else { return }
        ending = true; eligible = false
        for item in items { item.available = false }
        link.detach()
        for owner in owners { NativePreviewControlHooks.unbind(owner, from: self) }
        owners = []; controlOwner = nil; onFailure = nil; onNavigate = nil
        let callback = onEnd; onEnd = nil
        callback?()
    }
}

final class NativePreview {
    static let shared = NativePreview()
    private var mounts: [NativeMount] = []
    private var roots: [String] = []
    private let validation: NativePreviewValidation
    private var session: NativePreviewSession?
    private var timer: Timer?
    private var checking = false
    private var pending = false
    private weak var pendingWindow: NSWindow?
    private var pendingJob: NativePreviewTicket?
    private var request = UUID()
    private weak var sourceController: NSViewController?
    private weak var sourceView: NSView?
    private var selectedItems: [NativeOpenItem] = []
    private var selectionJob: NativePreviewTicket?
    private var selectionRequest = UUID()
    private var selectionDebounce: DispatchWorkItem?

    init(resolver: NativeOpenResolving = NativeOpenResolver()) { validation = NativePreviewValidation(resolver: resolver) }

    func remember(_ next: [NativeMount]) {
        precondition(Thread.isMainThread)
        guard nativeValidMounts(next) else { return }
        for mount in next {
            if !roots.contains(mount.root) { roots.append(mount.root) }
        }
        mounts = next
        if roots.count > 512 { roots = Array(roots.suffix(512)) }
    }

    /// Called at the start of NativeOpen's local event monitor. True means only
    /// this CloudMount space press was consumed; all unrelated events pass on.
    func handle(event: NSEvent) -> Bool {
        guard Thread.isMainThread else { return false }
        if pending, (event.window ?? NSApp.keyWindow) === pendingWindow, NativePreviewShortcut.escape(event) {
            request = UUID(); pending = false; pendingJob?.cancel(); pendingJob = nil
            return true
        }
        if let session, session.isVisible, session.matchesWindow(event.window ?? NSApp.keyWindow) {
            // Keep text editing and terminal shortcuts with their own responder.
            if event.window === session.sourceWindow,
               NativeDeleteShortcut.controller(in: event.window) !== sourceController { return false }
            if session.handle(event) { return true }
        }
        guard NativePreviewShortcut.matches(event),
              !(event.window?.firstResponder is NSTextView) else { return false }
        guard let controller = NativeDeleteShortcut.controller(in: event.window ?? NSApp.keyWindow),
              !NativeDeleteShortcut.isEditing(in: controller) else { return false }
        guard let nodes = NativeOpenCapture.selectedNodes(in: controller) else {
            if let root = nativeField(controller, "root"), NativeOpenCapture.owns(root, roots: roots) {
                if !event.isARepeat { showError("无法确认当前文件选择，请重新选择文件。", window: controller.view.window) }
                return true
            }
            return false
        }
        switch NativePreviewCapture.capture(nodes, mounts: mounts, roots: roots, generation: nativeMountGeneration) {
        case .native: return false
        case .rejected(let message):
            if !event.isARepeat { showError(message, window: controller.view.window) }
        case .files(let items):
            guard !event.isARepeat else { return true }
            if pending {
                request = UUID(); pending = false; pendingJob?.cancel(); pendingJob = nil
                return true
            }
            guard let window = controller.view.window, window.attachedSheet == nil else { return true }
            pending = true; pendingWindow = window; let token = UUID(); request = token
            // AppKit may legitimately have no key window (e.g. after returning
            // from an external Open). Reject a changed key window, not nil.
            let keyWindowAtRequest = NSApp.keyWindow
            pendingJob = validation.check(items) { [weak self, weak window, weak controller, weak keyWindowAtRequest] error in
                guard let self, self.request == token else { return }
                self.pending = false; self.pendingJob = nil
                guard let window, let controller, window.isVisible, !NativeDeleteShortcut.isEditing(in: controller) else { return }
                // Selection/focus may change while local CLI status is running.
                guard NativeDeleteShortcut.controller(in: window) === controller,
                      let selected = NativeOpenCapture.selectedNodes(in: controller),
                      case .files(let current) = NativePreviewCapture.capture(selected, mounts: self.mounts, roots: self.roots, generation: nativeMountGeneration),
                      current == items, NSApp.keyWindow === keyWindowAtRequest else { return }
                if let error { self.showError(error.localizedDescription, window: window); return }
                self.present(items, window: window, controller: controller)
            }
        }
        return true
    }

    private func present(_ items: [NativeOpenItem], window: NSWindow, controller: NSViewController) {
        session?.close()
        let next = NativePreviewSession(items: items, window: window)
        session = next
        sourceController = controller
        sourceView = nativeDescendants(controller.view, as: NSOutlineView.self).first(where: { !$0.isHiddenOrHasHiddenAncestor }) ??
            nativeDescendants(controller.view, as: NSCollectionView.self).first(where: { !$0.isHiddenOrHasHiddenAncestor })
        selectedItems = items
        next.onNavigate = { [weak self, weak next] event in
            guard let self, let next, self.session === next, self.validSource(), let view = self.sourceView else { return false }
            view.keyDown(with: event)
            self.refreshSelection()
            return true
        }
        next.onFailure = { [weak self, weak window] in
            self?.showError("系统 Quick Look 未取得预览控制权，请重新选择文件。", window: window)
        }
        next.onEnd = { [weak self, weak next, weak window] in
            guard let self, self.session === next else { return }
            self.timer?.invalidate(); self.timer = nil; self.session = nil
            self.selectionRequest = UUID(); self.selectionJob?.cancel(); self.selectionJob = nil
            self.selectionDebounce?.cancel(); self.selectionDebounce = nil
            self.sourceController = nil; self.sourceView = nil; self.selectedItems = []
            // Quick Look exposes no render-completion callback. Recheck at the
            // session's end as well as during the entire visible lifetime.
            let endedRequest = self.request, endedSelection = self.selectionRequest
            self.validation.identity(next?.items.map(\.item) ?? items) { [weak self, weak window] error in
                guard let self, self.session == nil, !self.pending,
                      self.request == endedRequest, self.selectionRequest == endedSelection else { return }
                if let error { self.showError(error.localizedDescription, window: window) }
            }
        }
        guard next.present() else {
            next.close(); showError("系统 Quick Look 未取得预览控制权，请重新选择文件。", window: window); return
        }
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self, weak next] _ in
            guard let self, let next, self.session === next else { return }
            guard next.isVisible, next.sourceWindow?.isVisible == true else { next.close(); return }
            guard self.validSource() else { next.close(); return }
            self.refreshSelection()
            guard !self.checking else { return }
            self.checking = true
            self.validation.identity(next.items.map(\.item)) { [weak self, weak next] error in
                guard let self else { return }; self.checking = false
                guard let next, self.session === next else { return }
                if error != nil { next.close() }
            }
        }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }

    private func validSource() -> Bool {
        guard let controller = sourceController, let view = sourceView, let window = session?.sourceWindow,
              controller.view.window === window, view.window === window, !view.isHiddenOrHasHiddenAncestor,
              !NativeDeleteShortcut.isEditing(in: controller) else { return false }
        return true
    }

    /// Read only the current selection. Never enumerate a directory or retain
    /// a snapshot of row indexes: sorting and expansion remain owned by Sheru.
    private func refreshSelection() {
        guard let session, validSource(), let controller = sourceController,
              let nodes = NativeOpenCapture.selectedNodes(in: controller) else { return }
        guard case .files(let current) = NativePreviewCapture.capture(nodes, mounts: mounts, roots: roots, generation: nativeMountGeneration) else {
            session.close()
            return
        }
        guard current != selectedItems else { return }
        selectedItems = current
        selectionJob?.cancel(); selectionJob = nil
        selectionDebounce?.cancel()
        let token = UUID(); selectionRequest = token
        let work = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, self.session === session, self.selectionRequest == token else { return }
            self.selectionJob = self.validation.check(current) { [weak self, weak session] error in
                guard let self, let session, self.session === session, self.selectionRequest == token else { return }
                self.selectionJob = nil
                guard self.validSource() else { session.close(); return }
                // The UI may have changed before this asynchronous callback.
                guard let controller = self.sourceController,
                      let nodes = NativeOpenCapture.selectedNodes(in: controller),
                      case .files(let latest) = NativePreviewCapture.capture(nodes, mounts: self.mounts, roots: self.roots, generation: nativeMountGeneration),
                      latest == current else { self.refreshSelection(); return }
                if let error {
                    let window = session.sourceWindow
                    session.close(); self.showError(error.localizedDescription, window: window)
                    return
                }
                session.replace(current)
            }
        }
        selectionDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    private func showError(_ message: String, window: NSWindow?) {
        let alert = NSAlert(); alert.alertStyle = .warning
        alert.messageText = "CloudMount 无法预览"; alert.informativeText = message
        alert.addButton(withTitle: "好")
        if let window, window.isVisible, window.attachedSheet == nil { alert.beginSheetModal(for: window) }
    }
}
