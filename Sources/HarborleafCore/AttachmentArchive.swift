import CryptoKit
import Darwin
import Foundation

enum ArchiveError: LocalizedError {
    case invalid, changed, conflict, checksum, independentCopy, unavailable, response(String, Int)
    var errorDescription: String? {
        switch self {
        case .invalid: return L("归档设置或路径无效。")
        case .changed: return L("本机文件已经变化，请重新扫描。")
        case .conflict: return L("原路径已有不同的文件。Harborleaf 没有覆盖它。")
        case .checksum: return L("归档的大小或校验值不匹配。")
        case .independentCopy: return L("移出原件需要另一块已连接的硬盘。")
        case .unavailable: return L("无法读取归档或附件目录。请检查访问权限。")
        case let .response(method, code): return "WebDAV \(method): HTTP \(code)"
        }
    }
}

public enum ArchiveSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case wechat, whatsapp
    public var id: Self { self }
    public var title: String { self == .wechat ? "WeChat" : "WhatsApp" }
    public var bundleID: String { self == .wechat ? "com.tencent.xinWeChat" : "net.whatsapp.WhatsApp" }
    func root(_ home: URL) -> URL {
        let path = self == .wechat ? "Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files" :
            "Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media"
        return home.appendingPathComponent(path, isDirectory: true)
    }
    func accepts(_ path: String) -> Bool {
        guard let parts = ArchiveFiles.parts(path), let name = parts.last else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        let documents = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "zip", "rar", "7z", "txt", "csv", "epub", "dmg", "pages", "numbers", "key", "gz"]
        if self == .whatsapp {
            return parts.count >= 4 && (documents + ["jpg", "jpeg", "png", "heic", "gif", "webp", "mp4", "mov", "m4v", "3gp", "opus", "m4a", "aac", "mp3"]).contains(ext)
        }
        guard parts.count >= 5, parts[1] == "msg" else { return false }
        switch parts[2] {
        case "file": return parts.count == 5 && documents.contains(ext)
        case "video": return parts.count == 5 && name.lowercased().hasSuffix("_raw.mp4")
        case "attach": return parts.count == 7 && parts[5] == "Img" && ext == "dat" && !name.lowercased().hasSuffix("_t.dat")
        default: return false
        }
    }
    func descend(_ p: [String]) -> Bool {
        if self == .whatsapp { return true }
        if p.count == 2 { return p[1] == "msg" }
        if p.count == 3 { return ["file", "video", "attach"].contains(p[2]) }
        if p.count == 6 && p[2] == "attach" { return p[5] == "Img" }
        return p.count < 7
    }
}

public enum ArchiveMedia: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case document, image, video, audio
    public var id: Self { self }
    static func classify(_ path: String) -> Self {
        let ext = (path as NSString).pathExtension.lowercased()
        if ["jpg", "jpeg", "png", "heic", "gif", "webp", "dat"].contains(ext) { return .image }
        if ["mp4", "mov", "m4v", "3gp"].contains(ext) { return .video }
        if ["opus", "m4a", "aac", "mp3"].contains(ext) { return .audio }
        return .document
    }
}

public struct ArchivePolicy: Codable, Equatable, Sendable {
    public var connectionID: UUID?
    public var directory = "Harborleaf-Archive"
    public var sources: Set<ArchiveSource> = []
    public var media: Set<ArchiveMedia> = Set(ArchiveMedia.allCases)
    public var minimumDays = 90
    public var minimumMiB = 1
    public var intervalHours = 24
    public var cacheHours = 24
    public var scheduled = false
    public init() {}
    func validate() throws {
        guard connectionID != nil, ArchiveFiles.parts(directory) != nil, !sources.isEmpty, !media.isEmpty,
              (1...3650).contains(minimumDays), (0...102_400).contains(minimumMiB),
              (1...720).contains(intervalHours), (1...720).contains(cacheHours) else { throw ArchiveError.invalid }
    }
    public func due(after date: Date?, now: Date = Date()) -> Bool {
        scheduled && (date.map { now.timeIntervalSince($0) >= Double(intervalHours) * 3600 } ?? true)
    }
}

struct ArchiveStamp: Codable, Equatable, Sendable {
    let device: Int32, inode: UInt64, size: Int64, blocks: Int64, links: Int
    let mtime: Int, mnanos: Int, ctime: Int, cnanos: Int
    init(_ s: stat) {
        device = s.st_dev; inode = s.st_ino; size = s.st_size; blocks = s.st_blocks
        links = Int(s.st_nlink); mtime = s.st_mtimespec.tv_sec; mnanos = s.st_mtimespec.tv_nsec
        ctime = s.st_ctimespec.tv_sec; cnanos = s.st_ctimespec.tv_nsec
    }
    var date: Date { Date(timeIntervalSince1970: Double(mtime) + Double(mnanos) / 1e9) }
    var key: String { "\(device):\(inode)" }
}

public struct ArchiveCandidate: Identifiable, Sendable {
    public let source: ArchiveSource
    public let paths: [String]
    let stamp: ArchiveStamp
    public var id: String { source.rawValue + "/" + paths[0] }
    public var filename: String { ArchiveFiles.name(paths) }
    public var bytes: Int64 { stamp.size }
    public var estimatedRelease: Int64 { paths.count == stamp.links ? stamp.blocks * 512 : 0 }
}

public struct ArchiveRecord: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID, source: ArchiveSource, paths: [String], bytes: Int64, sha256: String, archived: Date
    let stamp: ArchiveStamp
    let target: String
    public var modified: Date { stamp.date }
    public var filename: String { ArchiveFiles.name(paths) }
    public func matches(_ query: String) -> Bool {
        let values = [filename, source.title, modified.formatted(.iso8601.year().month().day())] + paths
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { term in values.contains { $0.localizedStandardContains(String(term)) } }
    }
    func validate(_ key: String) throws {
        guard key == target, let first = paths.first, source.accepts(first), Set(paths).count == paths.count,
              paths.allSatisfy(source.accepts), paths.count <= stamp.links, bytes > 0, stamp.size == bytes,
              sha256.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw ArchiveError.invalid }
    }
}

public struct ArchiveListing: Sendable {
    public let candidates: [ArchiveCandidate]
    public let issues: [String]
}
public struct ArchiveRunReport: Sendable {
    public var uploaded = 0, unchanged = 0
    public var issues: [String] = []
}

enum ArchiveFiles {
    static func parts(_ path: String) -> [String]? {
        let parts = path.components(separatedBy: "/")
        guard parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("\\") && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else { return nil }
        return parts
    }
    static func name(_ paths: [String]) -> String {
        ((paths.first { !$0.hasSuffix("_h.dat") } ?? paths.first) as NSString?)?.lastPathComponent ?? ""
    }
    static func file(_ url: URL) throws -> ArchiveStamp? {
        var s = stat()
        if lstat(url.path, &s) != 0 {
            if errno == ENOENT { return nil }
            throw ArchiveError.unavailable
        }
        guard s.st_mode & S_IFMT == S_IFREG else { throw ArchiveError.invalid }
        return ArchiveStamp(s)
    }
    static func canonicalPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        for alias in ["/tmp", "/var"] where path == alias || path.hasPrefix(alias + "/") { return "/private" + path }
        return path
    }
    static func directory(_ url: URL) throws -> stat {
        var s = stat(), path = ""
        for component in canonicalPath(url).split(separator: "/") {
            path += "/" + component
            guard lstat(path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { throw ArchiveError.unavailable }
        }
        return s
    }
    static func digest(_ url: URL, expected: ArchiveStamp? = nil, copy: URL? = nil) throws -> (String, Int64) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ArchiveError.unavailable }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { throw ArchiveError.invalid }
        let start = ArchiveStamp(s)
        if let expected, start != expected { throw ArchiveError.changed }
        var output: FileHandle?
        if let copy {
            let out = open(copy.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard out >= 0 else { throw ArchiveError.conflict }
            output = FileHandle(fileDescriptor: out, closeOnDealloc: true)
        }
        defer { try? output?.close() }
        var hash = SHA256(), size: Int64 = 0
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk); size += Int64(chunk.count)
            try output?.write(contentsOf: chunk)
        }
        guard fstat(fd, &s) == 0, ArchiveStamp(s) == start, size == start.size else { throw ArchiveError.changed }
        try output?.synchronize()
        return (hex(hash.finalize()), size)
    }
    static func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
    static func key(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    static func scan(_ home: URL, _ policy: ArchivePolicy, now: Date) throws -> ArchiveListing {
        try policy.validate()
        let age = now.addingTimeInterval(-Double(policy.minimumDays) * 86_400), minimum = Int64(policy.minimumMiB) * 1_048_576
        var groups: [String: ArchiveCandidate] = [:], issues = Set<String>()
        for source in ArchiveSource.allCases where policy.sources.contains(source) {
            let root = source.root(home)
            let issue = source.title + ": " + ArchiveError.unavailable.localizedDescription
            guard (try? directory(root)) != nil,
                  let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                     options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in issues.insert(issue); return true })
            else { issues.insert(issue); continue }
            let prefix = canonicalPath(root) + "/"
            for case let url as URL in entries {
                try Task.checkCancellation()
                let full = canonicalPath(url)
                guard full.hasPrefix(prefix) else { continue }
                let path = String(full.dropFirst(prefix.count))
                guard let p = parts(path), let kind = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      kind.isSymbolicLink != true else { entries.skipDescendants(); continue }
                if kind.isDirectory == true {
                    if !source.descend(p) { entries.skipDescendants() }
                    continue
                }
                guard source.accepts(path), policy.media.contains(ArchiveMedia.classify(path)), let stamp = try? file(url), stamp.size > 0,
                      stamp.size >= minimum, stamp.date <= age else { continue }
                let id = source.rawValue + ":" + stamp.key
                let paths = (groups[id]?.paths ?? []) + [path]
                groups[id] = ArchiveCandidate(source: source, paths: paths.sorted(), stamp: stamp)
            }
        }
        return ArchiveListing(candidates: groups.values.sorted { ($0.stamp.date, $0.id) < ($1.stamp.date, $1.id) }, issues: issues.sorted())
    }
}
