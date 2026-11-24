import Foundation

enum FinderEnvironment {
    #if CLOUDMOUNT_FINDER_PROBE
    static let appGroup = "group.com.sigurd.cloudmount.probe.v02"
    #else
    static let appGroup = "group.com.sigurd.cloudmount"
    #endif
    static let snapshotKey = "finderSnapshot"
}

enum FinderBadge: String, Codable, CaseIterable {
    case ready, downloading, online, pending, conflict, error

    var label: String {
        switch self {
        case .ready: return "已下载，断网也能用"
        case .downloading: return "正在下载"
        case .online: return "还没下载，打开时再下载"
        case .pending: return "等待上传"
        case .conflict: return "两边都改过，等你选择"
        case .error: return "上传出了问题"
        }
    }
}

/// The entire host-to-extension contract. Values in UserDefaults must be Data,
/// not a JSON string or a property-list dictionary. No mount or credential access.
struct FinderSnapshot: Codable, Equatable {
    var roots: [String]
    var badges: [String: String]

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
        return FinderSnapshot(roots: normalizedRoots, badges: normalizedBadges)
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
