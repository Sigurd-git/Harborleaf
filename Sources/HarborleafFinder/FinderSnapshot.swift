import Foundation

enum FinderEnvironment {
    #if HARBORLEAF_FINDER_PROBE
    static let appGroup = "group.com.sigurd.harborleaf.probe.v02"
    #else
    static let appGroup = "group.com.sigurd.harborleaf"
    #endif
    static let snapshotKey = "finderSnapshot"
}

enum FinderBadge: String, Codable, CaseIterable {
    case ready, downloading, online, pending, conflict, error

    func label(english: Bool) -> String {
        switch self {
        case .ready: return english ? "Downloaded and Available Offline" : "已下载，断网也能用"
        case .downloading: return english ? "Downloading" : "正在下载"
        case .online: return english ? "Downloads When Opened" : "还没下载，打开时再下载"
        case .pending: return english ? "Waiting to Upload" : "等待上传"
        case .conflict: return english ? "Both Versions Changed" : "两边都改过，等你选择"
        case .error: return english ? "Upload Failed" : "上传出了问题"
        }
    }
}

/// The entire host-to-extension contract. Values in UserDefaults must be Data,
/// not a JSON string or a property-list dictionary. No mount or credential access.
struct FinderSnapshot: Codable, Equatable {
    /// A host that has not refreshed the snapshot for this long is treated as
    /// not running: old badges must not keep claiming files are up to date.
    static let staleAfter: TimeInterval = 60

    var roots: [String]
    var badges: [String: String]
    /// Seconds since 1970 of the host's last publish. Absent from older hosts,
    /// which are then never considered stale.
    var publishedAt: Double? = nil
    /// One short, already localized status line per mounted root.
    var summaries: [String: String]? = nil
    /// Absent in snapshots from versions before language selection.
    var language: String? = nil
    var english: Bool { language == "en" }

    static let empty = FinderSnapshot(roots: [], badges: [:])

    func normalized() -> FinderSnapshot {
        let normalizedRoots = Array(Set(roots.compactMap(Self.normalizedPath).filter { $0 != "/" })).sorted()
        var normalizedBadges: [String: String] = [:]
        for path in badges.keys.sorted() {
            guard let normalizedPath = Self.normalizedPath(path),
                  Self.contains(normalizedPath, roots: normalizedRoots),
                  let badge = badges[path], FinderBadge(rawValue: badge) != nil else { continue }
            normalizedBadges[normalizedPath] = badge
        }
        var normalizedSummaries: [String: String] = [:]
        for (path, text) in summaries ?? [:] {
            guard let root = Self.normalizedPath(path), normalizedRoots.contains(root),
                  !text.isEmpty, text.count <= 120, !text.contains(where: \.isNewline) else { continue }
            normalizedSummaries[root] = text
        }
        return FinderSnapshot(roots: normalizedRoots, badges: normalizedBadges, publishedAt: publishedAt,
                              summaries: normalizedSummaries.isEmpty ? nil : normalizedSummaries, language: language)
    }

    /// A clock set backwards must not make a live host look stale forever, so
    /// only a publish time in the past counts.
    func isStale(now: Date = Date()) -> Bool {
        guard let publishedAt else { return false }
        return now.timeIntervalSince1970 - publishedAt > Self.staleAfter
    }

    /// The line shown at the top of the Finder menu for the current selection.
    func statusLine(for paths: [String], stale: Bool) -> String? {
        if stale {
            return english ? "Harborleaf is not running. Status may be out of date." : "Harborleaf 没有在运行，状态可能不是最新的"
        }
        guard paths.count == 1, let path = paths.first else { return nil }
        if roots.contains(path), let summary = summaries?[path] { return summary }
        guard let badge = badges[path].flatMap(FinderBadge.init(rawValue:)) else { return nil }
        return (english ? "Status: " : "当前状态：") + badge.label(english: english)
    }

    func contains(_ path: String) -> Bool {
        guard let path = Self.normalizedPath(path) else { return false }
        return Self.contains(path, roots: roots)
    }

    func selectedPaths(_ urls: [URL]) -> [String] {
        Array(Set(urls.filter(Self.isLocalFileURL).compactMap { url in
            guard let path = Self.normalizedPath(url.path), contains(path) else { return nil }
            return path
        })).sorted()
    }

    func badgeIdentifier(for url: URL) -> String {
        guard Self.isLocalFileURL(url), let path = Self.normalizedPath(url.path), contains(path) else { return "" }
        return badges[path] ?? ""
    }

    static func isLocalFileURL(_ url: URL) -> Bool {
        url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost")
    }

    /// Pure lexical normalization. Never resolve symlinks, stat files, enumerate
    /// directories, or probe mounted paths in Finder callbacks.
    static func normalizedPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        var components: [Substring] = []
        for component in path.split(separator: "/") {
            if component == "." { continue }
            if component == ".." {
                if !components.isEmpty { components.removeLast() }
            } else {
                components.append(component)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    private static func contains(_ path: String, roots: [String]) -> Bool {
        roots.contains { root in root == "/" || path == root || path.hasPrefix(root + "/") }
    }
}
