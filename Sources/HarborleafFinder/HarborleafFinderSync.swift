import AppKit
import FinderSync
import OSLog

@objc(HarborleafFinderSync)
final class HarborleafFinderSync: FIFinderSync {
    private let defaults = UserDefaults(suiteName: FinderEnvironment.appGroup)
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
    private lazy var demandFile = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: FinderEnvironment.appGroup
    )?.appendingPathComponent("BadgeRequests").appendingPathComponent(sessionID + ".json")
    private var appliedBadges: [String: String] = [:]
    private var menuSelections: [Int: MenuSelection] = [:]
    private var nextMenuTag = 1

    override init() {
        super.init()
        onMain {
            record("init", detail: FinderEnvironment.appGroup)
            // Even an absent snapshot must register an empty directory set.
            reloadSnapshot(force: true)
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                self?.reloadSnapshot()
                self?.publishBadgeRequests()
            }
            timer.tolerance = 0.2
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    deinit { timer?.invalidate() }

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
            guard menuKind == .contextualMenuForItems else { return nil }
            reloadSnapshot()
            let paths = snapshot.selectedPaths(FIFinderSyncController.default().selectedItemURLs() ?? [])
            guard !paths.isEmpty else { return nil }
            recentSelection = (paths, Date())
            let menu = NSMenu(title: "Harborleaf")
            // Finder copies these items through XPC. Use explicit availability
            // rather than responder-chain validation in the receiving process.
            menu.autoenablesItems = false
            // The state is also readable here when another Finder extension
            // owns the icon badge, and when the selection is a whole connection.
            if let line = snapshot.statusLine(for: paths, stale: stale) {
                let header = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)
            }
            for action in FinderAction.allCases {
                let item = NSMenuItem(title: action.title(english: snapshot.english), action: #selector(performCommand(_:)), keyEquivalent: "")
                item.target = self
                // A command queued while the app is not running would run at
                // some later launch, long after the user chose it.
                item.isEnabled = !stale && paths.count <= FinderCommandQueue.maximumPaths &&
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
            guard let selection = menuSelections[sender.tag] else { return }
            // A root may disappear while the menu is open. Recheck current state.
            reloadSnapshot()
            let paths = selection.paths.filter(snapshot.contains)
            guard !stale, !paths.isEmpty, paths.count <= FinderCommandQueue.maximumPaths else { return }
            guard let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: FinderEnvironment.appGroup) else {
                record("commandError", detail: "app group container unavailable")
                return
            }
            do {
                let command = FinderCommand(action: selection.action, paths: paths)
                try FinderCommandQueue.enqueue(command, container: container, english: snapshot.english)
                record("commandQueued", paths: paths, detail: "\(command.action.rawValue) \(command.id.uuidString)")
            } catch {
                record("commandError", detail: error.localizedDescription)
            }
        }
    }

    private func publishBadgeRequests() {
        let now = Date()
        let selected = recentSelection.flatMap { now.timeIntervalSince($0.date) < 20 ? $0.paths : nil } ?? []
        let visible = stale ? [] : Array(Set(displayedURLs.keys).union(selected.filter(snapshot.contains)).sorted().prefix(1024))
        guard (visible != lastDemand || (!visible.isEmpty && now.timeIntervalSince(lastDemandWrite) >= 5)),
              let file = demandFile else { return }
        do {
            if visible.isEmpty {
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            } else {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                // Bound the shared payload even when Finder requests very long paths.
                var bytes = 2
                let bounded = visible.prefix { path in
                    bytes += path.utf8.count * 2 + 4
                    return bytes <= 262_144
                }
                try JSONEncoder().encode(Array(bounded)).write(to: file, options: .atomic)
            }
            lastDemand = visible
            lastDemandWrite = now
        } catch {
            record("badgeRequestWriteFailed")
        }
    }

    private func reloadSnapshot(force: Bool = false) {
        let data = defaults?.data(forKey: FinderEnvironment.snapshotKey)
        guard force || data != lastSnapshotData else {
            // Unchanged data can still age: the host stopped publishing.
            let nowStale = snapshot.isStale()
            if nowStale != stale {
                stale = nowStale
                for (path, url) in displayedURLs { applyBadge(to: url, path: path) }
                record("staleness", detail: nowStale ? "stale" : "fresh")
            }
            return
        }
        lastSnapshotData = data
        let updated: FinderSnapshot
        if let data {
            do {
                updated = try JSONDecoder().decode(FinderSnapshot.self, from: data).normalized()
            } catch {
                // Fail closed: malformed data must not preserve old menu authority.
                updated = .empty
                record("snapshotError", detail: error.localizedDescription)
            }
        } else {
            updated = .empty
        }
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
        stale ? "" : snapshot.badgeIdentifier(for: url)
    }

    private func record(_ event: String, paths: [String] = [], detail: String = "") {
        logger.notice("event=\(event, privacy: .public) session=\(self.sessionID, privacy: .public) pathCount=\(paths.count, privacy: .public) roots=\(self.snapshot.roots.count, privacy: .public) requested=\(self.displayedURLs.count, privacy: .public) detail=\(detail, privacy: .private) paths=\(paths.description, privacy: .private)")
        #if HARBORLEAF_FINDER_PROBE
        FinderProbeEvents.record(event, paths: paths, detail: detail)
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
