import AppKit
import FinderSync
import OSLog

@objc(HarborleafFinderSync)
final class HarborleafFinderSync: FIFinderSync {
    private static let authorized: Bool = {
        #if HARBORLEAF_FINDER_PROBE
        return true // The separately built probe uses its own isolated group.
        #else
        return Bundle.main.object(forInfoDictionaryKey: "HarborleafFinderIntegrationAuthorized") as? Bool == true
        #endif
    }()
    private let io = DispatchQueue(label: "com.sigurd.harborleaf.finder.io", qos: .utility)
    // Created and used only on io. Resolving the group itself can request permission.
    private lazy var access = FinderGroupAccess(authorized: Self.authorized, resolve: {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: FinderEnvironment.appGroup)
    })
    private var pollPending = false
    private var generation = 0 // Discard completions from a previous attempt.
    private var suspended = false
    private var cachedSnapshot = FinderSnapshot.empty // io only
    private let logger = Logger(subsystem: "com.sigurd.harborleaf.finder", category: "FinderSync")
    private let sessionID = UUID().uuidString
    private var snapshot = FinderSnapshot.empty
    private var lastSnapshotData: Data?
    private var stale = false
    private var timer: Timer?
    private var displayedURLs: [String: URL] = [:]
    private var lastDemand: [String] = []
    private var lastDemandWrite = Date.distantPast
    private var recentSelection: (paths: [String], date: Date)?
    private var appliedBadges: [String: String] = [:]
    private var menuSelections: [Int: MenuSelection] = [:]
    private var nextMenuTag = 1

    override init() {
        super.init()
        onMain {
            // Finder must start with no roots even when the package is ineligible.
            FIFinderSyncController.default().directoryURLs = []
            guard Self.authorized else { return }
            startPolling()
            record("init", detail: FinderEnvironment.appGroup)
        }
    }

    deinit { timer?.invalidate() }

    private func startPolling() {
        guard Self.authorized, timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }
        timer.tolerance = 0.2
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        poll(force: true)
    }

    // Finder callbacks never wait for a filesystem or privacy decision. While a
    // read is outstanding, ticks are coalesced instead of growing a queue.
    private func poll(force: Bool = false) {
        guard !pollPending else { return }
        pollPending = true
        let attempt = generation
        let now = Date()
        let selected = recentSelection.flatMap { now.timeIntervalSince($0.date) < 20 ? $0.paths : nil } ?? []
        let demand = Set(displayedURLs.keys).union(selected)
        io.async { [weak self] in
            guard let self else { return }
            var next = FinderSnapshot.empty
            do {
                next = try access.perform { container in
                    let state = try self.readSnapshot(in: container)
                    let visible = state.isStale() ? [] : Array(demand.filter(state.contains).sorted().prefix(1024))
                    try self.publishBadgeRequests(visible, in: container, now: now)
                    return state
                }
            } catch {
                if !access.isSuspended { logger.error("Finder refresh failed: \(error.localizedDescription, privacy: .private)") }
            }
            let result = next
            let paused = access.isSuspended
            DispatchQueue.main.async {
                guard self.generation == attempt else { return }
                self.pollPending = false
                if paused { self.pauseIntegration() }
                else { self.applySnapshot(result, force: force) }
            }
        }
    }

    private func pauseIntegration() {
        guard !suspended else { return }
        suspended = true
        generation += 1
        pollPending = false
        timer?.invalidate()
        timer = nil
        menuSelections.removeAll()
        recentSelection = nil
        applySnapshot(.empty)
        logger.notice("Finder integration paused; an explicit retry is required")
    }

    override var toolbarItemName: String { "Harborleaf" }
    override var toolbarItemToolTip: String { "Harborleaf" }
    override var toolbarItemImage: NSImage {
        NSImage(systemSymbolName: "leaf", accessibilityDescription: "Harborleaf") ?? NSImage(size: NSSize(width: 16, height: 16))
    }

    private var usesChinese: Bool { Locale.preferredLanguages.first?.hasPrefix("zh") == true }

    @objc private func retryIntegration(_ sender: NSMenuItem) {
        onMain {
            guard Self.authorized, suspended else { return }
            suspended = false
            generation += 1
            io.async { self.access.resume() }
            startPolling()
        }
    }

    override func beginObservingDirectory(at url: URL) {
        onMain { record("beginObserving", paths: [url.path]) }
    }

    override func endObservingDirectory(at url: URL) {
        onMain {
            // Finder has no per-file 'no longer visible' callback. Retain requests
            // for a browsing session, then drop its immediate children on end.
            let directory = FinderSnapshot.normalizedPath(url.path)
            for (path, itemURL) in displayedURLs where
                FinderSnapshot.normalizedPath(itemURL.deletingLastPathComponent().path) == directory {
                displayedURLs.removeValue(forKey: path)
                appliedBadges.removeValue(forKey: path)
            }
            record("endObserving", paths: [url.path])
        }
    }

    override func requestBadgeIdentifier(for url: URL) {
        onMain {
            // Only the memory snapshot is consulted here. No preferences reload,
            // directory enumeration, network, engine, or credential access.
            record("requestBadge", paths: [url.path], detail: badgeIdentifier(for: url))
            guard FinderSnapshot.isLocalFileURL(url), let path = FinderSnapshot.normalizedPath(url.path), snapshot.contains(path) else {
                record("requestBadgeIgnored", paths: [url.path], detail: "outside current roots or nonlocal file URL")
                return
            }
            displayedURLs[path] = url
            applyBadge(to: url, path: path, force: true)
        }
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        onMain {
            if menuKind == .toolbarItemMenu, Self.authorized {
                let menu = NSMenu(title: "Harborleaf")
                menu.autoenablesItems = false
                if suspended {
                    let item = menu.addItem(withTitle: usesChinese ? "重试 Finder 集成" : "Retry Finder Integration",
                                            action: #selector(retryIntegration(_:)), keyEquivalent: "")
                    item.target = self
                } else {
                    let item = menu.addItem(withTitle: usesChinese ? "Finder 集成已启用" : "Finder integration enabled",
                                            action: nil, keyEquivalent: "")
                    item.isEnabled = false
                }
                return menu
            }
            guard menuKind == .contextualMenuForItems, !suspended else { return nil }
            let paths = snapshot.selectedPaths(FIFinderSyncController.default().selectedItemURLs() ?? [])
            guard !paths.isEmpty else { return nil }
            recentSelection = (paths, Date())
            let menu = NSMenu(title: "Harborleaf")
            // Finder copies these items through XPC. Use explicit availability
            // rather than responder-chain validation in the receiving process.
            menu.autoenablesItems = false
            // The state is also readable here when another Finder extension
            // owns the icon badge, and when the selection is a whole connection.
            if let line = snapshot.statusLine(for: paths, stale: snapshot.isStale()) {
                let header = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)
            }
            for action in FinderAction.allCases {
                let item = NSMenuItem(title: action.title(english: snapshot.english), action: #selector(performCommand(_:)), keyEquivalent: "")
                item.target = self
                // A command queued while the app is not running would run at
                // some later launch, long after the user chose it.
                item.isEnabled = !snapshot.isStale() && paths.count <= FinderCommandQueue.maximumPaths &&
                    (action != .delete || !paths.contains(where: snapshot.roots.contains))
                // Freeze the actual selection from menu construction, never the
                // background target or a subsequently changed Finder selection.
                // Finder transports menu items through XPC. A private NSObject
                // in representedObject does not survive that copy; integer tags do.
                let tag = nextMenuTag
                nextMenuTag += 1
                item.tag = tag
                menuSelections[tag] = MenuSelection(action: action, paths: paths)
                menu.addItem(item)
            }
            if menuSelections.count > 256 {
                for tag in menuSelections.keys where tag < nextMenuTag - 256 {
                    menuSelections.removeValue(forKey: tag)
                }
            }
            record("menu", paths: paths)
            return menu
        }
    }

    @objc private func performCommand(_ sender: NSMenuItem) {
        onMain {
            guard Self.authorized, !suspended, let selection = menuSelections[sender.tag] else { return }
            let attempt = generation
            io.async { [weak self] in
                guard let self else { return }
                do {
                    try access.perform { container in
                        // A root or heartbeat may have changed since the menu opened.
                        let current = try self.readSnapshot(in: container)
                        let paths = selection.paths
                        guard !current.isStale(), !paths.isEmpty, paths.count <= FinderCommandQueue.maximumPaths,
                              paths.allSatisfy(current.contains),
                              selection.action != .delete || !paths.contains(where: current.roots.contains) else { return }
                        let command = FinderCommand(action: selection.action, paths: paths)
                        try FinderCommandQueue.enqueue(command, container: container, english: current.english)
                        DispatchQueue.main.async { self.record("commandQueued", paths: paths, detail: command.id.uuidString) }
                    }
                } catch {
                    let paused = access.isSuspended
                    DispatchQueue.main.async {
                        if paused && self.generation == attempt { self.pauseIntegration() }
                        self.record("commandError", detail: error.localizedDescription)
                    }
                }
            }
        }
    }

    // All three files (snapshot, badge demand, and queued commands) use the
    // same serial access gate. Only an absent file is equivalent to empty data.
    private func publishBadgeRequests(_ visible: [String], in container: URL, now: Date) throws {
        guard visible != lastDemand || (!visible.isEmpty && now.timeIntervalSince(lastDemandWrite) >= 5) else { return }
        let file = container.appendingPathComponent("BadgeRequests").appendingPathComponent(sessionID + ".json")
        if visible.isEmpty {
            do { try FileManager.default.removeItem(at: file) }
            catch where FinderGroupAccess.isMissing(error) { }
        } else {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var bytes = 2
            let bounded = visible.prefix { path in
                bytes += path.utf8.count * 2 + 4
                return bytes <= 262_144
            }
            try JSONEncoder().encode(Array(bounded)).write(to: file, options: .atomic)
        }
        lastDemand = visible
        lastDemandWrite = now
    }

    private func readSnapshot(in container: URL) throws -> FinderSnapshot {
        let data: Data?
        do { data = try Data(contentsOf: container.appendingPathComponent(FinderEnvironment.snapshotFileName)) }
        catch where FinderGroupAccess.isMissing(error) { data = nil }
        if data != lastSnapshotData {
            // Invalidate before decoding: malformed data must fail closed.
            cachedSnapshot = .empty
            lastSnapshotData = data
            if let data { cachedSnapshot = try JSONDecoder().decode(FinderSnapshot.self, from: data).normalized() }
        }
        return cachedSnapshot
    }

    private func applySnapshot(_ updated: FinderSnapshot, force: Bool = false) {
        guard force || updated != snapshot || stale != updated.isStale() else { return }
        let rootsChanged = force || snapshot.roots != updated.roots
        if force || snapshot.english != updated.english {
            let controller = FIFinderSyncController.default()
            for badge in FinderBadge.allCases {
                controller.setBadgeImage(BadgeImages.image(for: badge), label: badge.label(english: updated.english),
                                         forBadgeIdentifier: badge.rawValue)
            }
        }
        snapshot = updated
        stale = updated.isStale()
        // Clear removed-root badges while their old directory registration is
        // still active; only then publish the new directory set.
        for (path, url) in displayedURLs {
            applyBadge(to: url, path: path)
            if !snapshot.contains(path) {
                displayedURLs.removeValue(forKey: path)
                appliedBadges.removeValue(forKey: path)
            }
        }
        if rootsChanged {
            let controller = FIFinderSyncController.default()
            controller.directoryURLs = Set(snapshot.roots.map {
                URL(fileURLWithPath: $0, isDirectory: true)
            })
            record("directoryURLs", paths: controller.directoryURLs.map(\.path).sorted())
        }
        // Initial assignment must follow a real requestBadgeIdentifier callback.
        // Refresh only the URLs Finder requested, preserving their original URL
        // rather than synthesizing URLs for every item in the shared snapshot.
        record("snapshot", paths: snapshot.roots, detail: "badges=\(snapshot.badges.count)")
    }

    private func applyBadge(to url: URL, path: String, force: Bool = false) {
        let identifier = badgeIdentifier(for: url)
        guard force || appliedBadges[path] != identifier else { return }
        FIFinderSyncController.default().setBadgeIdentifier(identifier, for: url)
        appliedBadges[path] = identifier
        record("badgeApplied", paths: [path], detail: identifier)
    }

    /// An aged snapshot shows no badge rather than a possibly outdated one.
    private func badgeIdentifier(for url: URL) -> String {
        snapshot.isStale() ? "" : snapshot.badgeIdentifier(for: url)
    }

    private func record(_ event: String, paths: [String] = [], detail: String = "") {
        logger.notice("event=\(event, privacy: .public) session=\(self.sessionID, privacy: .public) pathCount=\(paths.count, privacy: .public) roots=\(self.snapshot.roots.count, privacy: .public) requested=\(self.displayedURLs.count, privacy: .public) detail=\(detail, privacy: .private) paths=\(paths.description, privacy: .private)")
        #if HARBORLEAF_FINDER_PROBE
        guard !suspended else { return }
        let attempt = generation
        io.async { [weak self] in
            guard let self else { return }
            do { try access.perform { try FinderProbeEvents.record(event, paths: paths, detail: detail, container: $0) } }
            catch {
                if access.isSuspended {
                    DispatchQueue.main.async { if self.generation == attempt { self.pauseIntegration() } }
                }
            }
        }
        #endif
    }

    private func onMain<T>(_ work: () -> T) -> T {
        if Thread.isMainThread { return work() }
        return DispatchQueue.main.sync(execute: work)
    }
}

private final class MenuSelection: NSObject {
    let action: FinderAction
    let paths: [String]

    init(action: FinderAction, paths: [String]) {
        self.action = action
        self.paths = paths
    }
}

// Queue-confined. Only extension-private preferences are touched when paused;
// no container lookup, snapshot read, badge write, or command can get past it.
final class FinderGroupAccess {
    private let authorized: Bool
    private let defaults: UserDefaults
    private let resolve: () -> URL?
    private var container: URL?
    private static let deniedKey = "HarborleafFinderGroupAccessDenied"
    private(set) var isSuspended: Bool

    init(authorized: Bool, defaults: UserDefaults = .standard, resolve: @escaping () -> URL?) {
        self.authorized = authorized
        self.defaults = defaults
        self.resolve = resolve
        isSuspended = authorized && defaults.bool(forKey: Self.deniedKey)
    }

    func perform<T>(_ operation: (URL) throws -> T) throws -> T {
        // Finder and Open/Save panels can host separate instances. Honor a
        // sibling’s denial before attempting a group operation in this process.
        if authorized && !isSuspended { isSuspended = defaults.bool(forKey: Self.deniedKey) }
        guard authorized, !isSuspended else { throw CocoaError(.fileReadNoPermission) }
        do {
            if container == nil { container = resolve() }
            guard let container else { throw CocoaError(.fileReadNoPermission) }
            return try operation(container)
        } catch {
            if Self.isDenied(error) {
                isSuspended = true
                container = nil
                defaults.set(true, forKey: Self.deniedKey)
            }
            throw error
        }
    }

    // Only an explicit menu action in this extension may release its latch.
    func resume() {
        guard authorized, isSuspended else { return }
        defaults.removeObject(forKey: Self.deniedKey)
        isSuspended = false
    }

    static func isMissing(_ error: Error) -> Bool {
        !isDenied(error) && matches(error, cocoa: [NSFileNoSuchFileError, NSFileReadNoSuchFileError], posix: [Int(ENOENT)])
    }

    private static func isDenied(_ error: Error) -> Bool {
        matches(error, cocoa: [NSFileReadNoPermissionError, NSFileWriteNoPermissionError], posix: [Int(EPERM), Int(EACCES)])
    }

    private static func matches(_ error: Error, cocoa: Set<Int>, posix: Set<Int>) -> Bool {
        var current: NSError? = error as NSError
        var seen: Set<ObjectIdentifier> = []
        while let next = current, seen.insert(ObjectIdentifier(next)).inserted {
            if (next.domain == NSCocoaErrorDomain && cocoa.contains(next.code)) ||
                (next.domain == NSPOSIXErrorDomain && posix.contains(next.code)) { return true }
            current = next.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}
