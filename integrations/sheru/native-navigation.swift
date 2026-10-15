import AppKit
import ObjectiveC
import OSLog

/// Stored Location cases verified from Sheru 0.1.17's Swift reflection metadata:
/// local(URL), remote(nodeId: String, path: String). No memory offsets are used.
enum NativeNavigationLocation: Equatable {
    case local(String)
    case remote(String, String)

    init?(_ value: Any) {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .enum, let entry = mirror.children.first else { return nil }
        if entry.label == "local", let url = entry.value as? URL, url.isFileURL {
            self = .local(url.standardizedFileURL.path)
        } else if entry.label == "remote", let id = nativeField(entry.value, "nodeId") as? String,
                  let path = nativeField(entry.value, "path") as? String {
            self = .remote(id, path)
        } else { return nil }
    }

    static func root(_ node: Any) -> Self? {
        if let provider = nativeField(node, "provider"), let id = nativeField(provider, "id") as? String,
           let path = nativeField(node, "path") as? String { return .remote(id, path) }
        if let url = (nativeField(node, "localURL") ?? nativeField(node, "url")) as? URL, url.isFileURL {
            return .local(url.standardizedFileURL.path)
        }
        return nil
    }

    func belongsToCloudMount(roots: [String]) -> Bool {
        switch self {
        case .remote(let id, _): return id == "cloudmount" || id.hasPrefix("cloudmount/")
        case .local(let path): return roots.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
    }
}

/// A paste belongs to the location requested when the user pressed Paste,
/// not the old browser still visible during an asynchronous directory load.
struct NativePasteIntent {
    let location: NativeNavigationLocation
    let loadGeneration: Int
    let clipboardGeneration: Int
    let started: TimeInterval

    enum Decision: Equatable { case wait, ready, cancel }
    func decision(location: NativeNavigationLocation?, root: NativeNavigationLocation?,
                  loadGeneration: Int?, clipboardGeneration: Int, now: TimeInterval,
                  valid: Bool, loading: Bool) -> Decision {
        guard valid, now >= started, now - started < 8, location == self.location,
              loadGeneration == self.loadGeneration, clipboardGeneration == self.clipboardGeneration else { return .cancel }
        return !loading && root == self.location ? .ready : .wait
    }
}

final class NativeNavigation {
    static let shared = NativeNavigation()
    static let logger = Logger(subsystem: "com.sigurd.cloudmount", category: "SheruNavigation")
    private(set) var roots: [String] = []
    private var mounts: [NativeMount] = []
    private(set) var generations: [String: String] = [:]
    private var sampled = -Double.infinity
    private var jobs: [ObjectIdentifier: NativePendingPaste] = [:]

    func remember(_ mounts: [NativeMount], generations: [UUID: String] = [:]) {
        guard nativeValidMounts(mounts) else { return }
        self.mounts = mounts
        for mount in mounts where !roots.contains(mount.root) { roots.append(mount.root) }
        if roots.count > 512 { roots = Array(roots.suffix(512)) }
        // Keep the generation authenticated by this event bound to its mount UUID.
        // Sampling the kernel here could bind an old event to a replacement mount.
        self.generations = Dictionary(uniqueKeysWithValues: mounts.compactMap { mount in
            guard let generation = generations[mount.mountID], !generation.isEmpty else { return nil }
            return (mount.root, generation)
        })
        sampled = ProcessInfo.processInfo.systemUptime
        // Keep known roots when disconnected so stale views fail closed.
        if mounts.isEmpty { for job in Array(jobs.values) { job.stop() }; jobs.removeAll() }
    }

    static func mount(for location: NativeNavigationLocation, mounts: [NativeMount]) -> NativeMount? {
        switch location {
        case .local(let path): return NativeSelection.local(url: URL(fileURLWithPath: path), mounts: mounts)?.0
        case .remote(let id, let path): return NativeSelection.remote(provider: id, path: path, mounts: mounts)?.0
        }
    }

    static func identitiesMatch(_ expected: [String: String], current: [String: String]) -> Bool {
        !expected.isEmpty && expected.allSatisfy { !$0.value.isEmpty && current[$0.key] == $0.value }
    }

    static func host(_ browser: NSViewController) -> NSViewController? {
        var parent = browser.parent
        for _ in 0..<16 {
            guard let current = parent else { break }
            if String(reflecting: type(of: current)) == "Sheru.ContentViewController" { return current }
            parent = current.parent
        }
        return nil
    }

    @discardableResult
    func paste(_ browser: NSViewController, invoke: @escaping (NSViewController) -> Void) -> Bool {
        guard !NativeDeleteShortcut.isEditing(in: browser) else { return false }
        let oldRoot = nativeField(browser, "root").flatMap(NativeNavigationLocation.root)
        let host = Self.host(browser)
        let location = host.flatMap { nativeField($0, "currentLocation") }.flatMap(NativeNavigationLocation.init)
        guard oldRoot?.belongsToCloudMount(roots: roots) == true || location?.belongsToCloudMount(roots: roots) == true else { return false }
        guard let host, let location, let generation = nativeField(host, "remoteLoadGeneration") as? Int,
              let window = browser.view.window else {
            Self.notice("无法确认粘贴目标目录，请重新打开目标目录后再粘贴。", window: browser.view.window)
            return true
        }
        let protectedLocation = location.belongsToCloudMount(roots: roots) ? location : oldRoot
        guard nativeSnapshotIsFresh(sampled, maximumAge: 35), let protectedLocation,
              let mount = Self.mount(for: protectedLocation, mounts: mounts),
              let generationID = generations[mount.root],
              Self.identitiesMatch([mount.root: generationID], current: nativeMountGenerations()) else {
            Self.notice("目标连接已卸载或状态已变化，未执行粘贴。请重新挂载并打开目标目录。", window: window)
            return true
        }
        Self.logger.notice("Paste captured deferred=\(oldRoot != location, privacy: .public)")
        let key = ObjectIdentifier(host)
        // One pending keyboard/menu paste per pane. Key repeats do not queue
        // duplicate writes, and another paste replaces the old request.
        jobs[key]?.stop(); jobs.removeValue(forKey: key)
        let intent = NativePasteIntent(location: location, loadGeneration: generation,
            clipboardGeneration: NSPasteboard.general.changeCount, started: ProcessInfo.processInfo.systemUptime)
        let job = NativePendingPaste(host: host, window: window, intent: intent, mountIdentity: [mount.root: generationID], invoke: invoke) { [weak self] in
            self?.jobs.removeValue(forKey: key)
        }
        jobs[key] = job; job.begin()
        return true
    }

    static func notice(_ message: String, window: NSWindow?) {
        guard let window, window.isVisible, window.attachedSheet == nil else { return }
        let alert = NSAlert(); alert.messageText = "CloudMount 粘贴未执行"; alert.informativeText = message
        alert.addButton(withTitle: "好"); alert.beginSheetModal(for: window)
    }

    static func install(on cls: AnyClass) {
        for name in ["paste:", "pasteAndMove:"] {
            let selector = NSSelectorFromString(name)
            guard let inherited = class_getInstanceMethod(cls, selector), let encoding = method_getTypeEncoding(inherited),
                  String(cString: encoding) == "v24@0:8@16" else { continue }
            class_addMethod(cls, selector, method_getImplementation(inherited), encoding)
            guard let method = class_getInstanceMethod(cls, selector) else { continue }
            typealias Action = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
            let hook: @convention(block) (AnyObject, AnyObject?) -> Void = { object, sender in
                if let browser = object as? NSViewController,
                   Self.shared.paste(browser, invoke: { target in original(target, selector, nil) }) { return }
                original(object, selector, sender)
            }
            method_setImplementation(method, imp_implementationWithBlock(hook))
        }
    }
}

private final class NativePendingPaste {
    private weak var host: NSViewController?
    private weak var window: NSWindow?
    private let intent: NativePasteIntent
    private let invoke: (NSViewController) -> Void
    private var complete: (() -> Void)?
    private var timer: Timer?
    private var monitor: Any?
    private let mountIdentity: [String: String]

    init(host: NSViewController, window: NSWindow, intent: NativePasteIntent, mountIdentity: [String: String],
         invoke: @escaping (NSViewController) -> Void, complete: @escaping () -> Void) {
        self.host = host; self.window = window; self.intent = intent; self.mountIdentity = mountIdentity; self.invoke = invoke; self.complete = complete
    }
    func begin() {
        step()
        guard complete != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if let self, event.window === self.window, NativePreviewShortcut.escape(event) { self.stop(); return nil }
            return event
        }
        let timer = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in self?.step() }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    func step() {
        guard let host, let window, window.isVisible, host.view.window === window,
              window.attachedSheet == nil else { stop(); return }
        let active = nativeField(host, "activeBrowser") as? NSViewController
        let root = active.flatMap { nativeField($0, "root") }.flatMap(NativeNavigationLocation.root)
        let current = nativeField(host, "currentLocation").flatMap(NativeNavigationLocation.init)
        let generation = nativeField(host, "remoteLoadGeneration") as? Int
        let loading = (nativeField(host, "loadingOverlay") as? NSView).map { !$0.isHidden } ?? true
        let editing = active.map(NativeDeleteShortcut.isEditing) ?? false
        let decision = intent.decision(location: current, root: root, loadGeneration: generation,
            clipboardGeneration: NSPasteboard.general.changeCount, now: ProcessInfo.processInfo.systemUptime,
            valid: !editing && NativeNavigation.identitiesMatch(mountIdentity, current: nativeMountGenerations()), loading: loading)
        switch decision {
        case .ready:
            guard let active, active.view.window === window else { stop(); return }
            NativeNavigation.logger.notice("Paste dispatched after destination match")
            stop(); invoke(active)
        case .wait: break
        case .cancel:
            NativeNavigation.logger.notice("Pending paste cancelled before dispatch")
            let timeout = ProcessInfo.processInfo.systemUptime - intent.started >= 8
            stop()
            if timeout { NativeNavigation.notice("目标目录尚未加载完成，未向任何目录粘贴。请加载完成后重试。", window: window) }
        }
    }
    func stop() {
        timer?.invalidate(); timer = nil
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        let callback = complete; complete = nil; callback?()
    }
    deinit { timer?.invalidate(); if let monitor { NSEvent.removeMonitor(monitor) } }
}
