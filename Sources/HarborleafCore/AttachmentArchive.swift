import CryptoKit
import Darwin
import Foundation

enum ArchiveError: LocalizedError {
    case invalid, changed, conflict, checksum, independentCopy, unavailable, missing, response(String, Int), transfer(String)
    case weChatTarget(String), weChatInactive, weChatExternal, unreadablePolicy(String)
    var errorDescription: String? {
        switch self {
        case .weChatTarget(let name):
            return HarborleafLanguage.selected.resolved == .english
                ? "WeChat already backs up to “\(name)”. This Mac can use only one destination. Deselect WeChat there before switching."
                : "微信已在「\(name)」设置备份。这台 Mac 的微信附件只能备份到一个连接。要换盘，请先在原连接取消勾选微信并保存。"
        case .unreadablePolicy(let name):
            return HarborleafLanguage.selected.resolved == .english
                ? "Could not check WeChat settings in “\(name)”. Check access and save its Archive Settings again."
                : "无法核对「\(name)」的微信备份设置。请检查访问权限并重新保存该连接的归档设置。"
        case .weChatInactive: return L("此连接的微信备份设置已变更或停用。请检查归档设置。")
        case .weChatExternal: return L("微信附件只能设置一个备份目标，不能同时备份到另一块硬盘。")
        case .invalid: return L("归档设置或路径无效。")
        case .changed: return L("本机文件已经变化，请重新扫描。")
        case .conflict: return L("原路径已有不同的文件。Harborleaf 没有覆盖它。")
        case .checksum: return L("归档的大小或校验值不匹配。")
        case .independentCopy: return L("移出原件需要另一块已连接的硬盘。")
        case .unavailable: return L("无法读取归档或附件目录。请检查访问权限。")
        case .missing: return L("找不到归档文件。")
        case let .response(method, code): return "WebDAV \(method): HTTP \(code)"
        case let .transfer(message): return message
        }
    }
}

public enum ArchiveSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case wechat, whatsapp, codex, claudeCode
    public var id: Self { self }
    public var isSessionSource: Bool { self == .codex || self == .claudeCode }
    public var title: String {
        switch self {
        case .wechat: return "WeChat"
        case .whatsapp: return "WhatsApp"
        case .codex: return "Codex"
        case .claudeCode: return "Claude Code"
        }
    }
    public var bundleID: String {
        switch self {
        case .wechat: return "com.tencent.xinWeChat"
        case .whatsapp: return "net.whatsapp.WhatsApp"
        case .codex: return "com.openai.codex"
        case .claudeCode: return "com.anthropic.claudefordesktop"
        }
    }
    func root(_ home: URL) -> URL {
        switch self {
        case .wechat:
            return home.appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files", isDirectory: true)
        case .whatsapp:
            return home.appendingPathComponent("Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media", isDirectory: true)
        case .codex, .claudeCode:
            if home == FileManager.default.homeDirectoryForCurrentUser,
               let configured = ProcessInfo.processInfo.environment[self == .codex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"],
               configured.hasPrefix("/") {
                return URL(fileURLWithPath: configured, isDirectory: true)
            }
            return home.appendingPathComponent(self == .codex ? ".codex" : ".claude", isDirectory: true)
        }
    }
    func accepts(_ path: String) -> Bool {
        guard let parts = ArchiveFiles.parts(path), let name = parts.last else { return false }
        if isSessionSource { return ArchiveSessionPath(parts, source: self) != nil }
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
        if isSessionSource { return ArchiveSessionPath.descend(p, source: self) }
        if self == .whatsapp { return true }
        if p.count == 2 { return p[1] == "msg" }
        if p.count == 3 { return ["file", "video", "attach"].contains(p[2]) }
        if p.count == 6 && p[2] == "attach" { return p[5] == "Img" }
        return p.count < 7
    }
    func media(_ path: String) -> ArchiveMedia {
        guard isSessionSource, let parts = ArchiveFiles.parts(path), let entry = ArchiveSessionPath(parts, source: self) else {
            return ArchiveMedia.classify(path)
        }
        return entry.media
    }
}

public enum ArchiveMedia: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case document, image, video, audio, session, resource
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
    func validate(allowInactive: Bool = false) throws {
        guard connectionID != nil, ArchiveFiles.parts(directory) != nil, allowInactive || !sources.isEmpty, !media.isEmpty,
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
    public internal(set) var session: ArchiveSessionMetadata? = nil
    public var id: String { source.rawValue + "/" + paths[0] }
    public var filename: String { ArchiveFiles.name(paths) }
    public var media: ArchiveMedia { source.media(paths[0]) }
    public var bytes: Int64 { stamp.size }
    public var estimatedRelease: Int64 { !source.isSessionSource && paths.count == stamp.links ? stamp.blocks * 512 : 0 }
}

public struct ArchiveRecord: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID, source: ArchiveSource, paths: [String], bytes: Int64, sha256: String, archived: Date
    let stamp: ArchiveStamp
    let target: String
    public internal(set) var session: ArchiveSessionMetadata? = nil
    var wechatMigration: WeChatArchiveMigration? = nil
    package var hasWeChatMigration: Bool { wechatMigration != nil }
    var manifest: ArchiveManifestFile {
        ArchiveManifestFile(id: id, compressedCodex: source == .codex && paths.first.map(ArchiveSessionPath.isCompressed) == true)
    }
    public var modified: Date { stamp.date }
    public var filename: String { ArchiveFiles.name(paths) }
    public var media: ArchiveMedia { paths.first.map(source.media) ?? .document }
    public func matches(_ query: String) -> Bool {
        ArchiveSearch(query).rank(self) != nil
    }
    func validate(_ key: String) throws {
        guard key == target, let first = paths.first, source.accepts(first), Set(paths).count == paths.count,
              paths.allSatisfy(source.accepts), paths.count <= stamp.links, bytes > 0, stamp.size == bytes,
              sha256.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw ArchiveError.invalid }
        if let migration = wechatMigration {
            guard source == .wechat, id != migration.originalID, !migration.paths.isEmpty,
                  Set(migration.paths).count == migration.paths.count, migration.paths.allSatisfy(WeChatMessageTemp.accepts)
            else { throw ArchiveError.invalid }
        }
        if source.isSessionSource {
            guard let session, session.isValid,
                  let firstPath = ArchiveFiles.parts(first).flatMap({ ArchiveSessionPath($0, source: source) }),
                  firstPath.id == session.sessionID,
                  paths.allSatisfy({ ArchiveFiles.parts($0).flatMap { ArchiveSessionPath($0, source: source) } == firstPath })
            else { throw ArchiveError.invalid }
        } else if session != nil { throw ArchiveError.invalid }
    }
}

struct ArchiveManifestFile: Hashable {
    static let extensions = ["json", "codex-zstd"]
    let id: UUID
    let compressedCodex: Bool
    var filename: String { id.uuidString + (compressedCodex ? ".codex-zstd" : ".json") }
    var remotePath: String { "records/" + filename }

    init(id: UUID, compressedCodex: Bool) {
        self.id = id
        self.compressedCodex = compressedCodex
    }

    init?(filename: String) {
        // Older apps list only .json manifests. Keep new path types out of their catalog.
        let name = filename as NSString
        guard Self.extensions.contains(name.pathExtension),
              let id = UUID(uuidString: name.deletingPathExtension), id.uuidString == name.deletingPathExtension else { return nil }
        self.init(id: id, compressedCodex: name.pathExtension == "codex-zstd")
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

public enum ArchiveBytePhase: String, Sendable { case upload, verify, verifyStaged, verifyFinal }
typealias ArchiveByteSink = @Sendable (ArchiveBytePhase, Int64) -> Void

public enum ArchiveProgress: Sendable {
    case scanning(source: ArchiveSource, checked: Int)
    case readingSessions(source: ArchiveSource, files: Int)
    case indexing(total: Int)
    case preparing
    case copying(index: Int, total: Int, name: String, bytes: Int64)
    case sending(index: Int, total: Int, name: String, bytes: Int64)
    case fileBytes(index: Int, total: Int, name: String, phase: ArchiveBytePhase, done: Int64, size: Int64)
    case saved(ArchiveRecord)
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

    static func scan(_ home: URL, _ policy: ArchivePolicy, now: Date,
                     progress: (@Sendable (ArchiveProgress) -> Void)? = nil) throws -> ArchiveListing {
        try policy.validate()
        let age = now.addingTimeInterval(-Double(policy.minimumDays) * 86_400), minimum = Int64(policy.minimumMiB) * 1_048_576
        var groups: [String: ArchiveCandidate] = [:], issues = Set<String>()
        for source in ArchiveSource.allCases where policy.sources.contains(source) {
            try Task.checkCancellation()
            progress?(.scanning(source: source, checked: 0))
            let root = source.root(home)
            let issue = source.title + ": " + ArchiveError.unavailable.localizedDescription
            guard (try? directory(root)) != nil,
                  let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                     options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in issues.insert(issue); return true })
            else { issues.insert(issue); continue }
            let prefix = canonicalPath(root) + "/"
            var sessionFiles: [(record: ArchiveSessionPath, path: String, url: URL, stamp: ArchiveStamp)] = []
            var checked = 0, nextUpdate = ProcessInfo.processInfo.systemUptime + 0.35
            for case let url as URL in entries {
                try Task.checkCancellation()
                checked += 1
                if checked.isMultiple(of: 64), ProcessInfo.processInfo.systemUptime >= nextUpdate {
                    nextUpdate = ProcessInfo.processInfo.systemUptime + 0.35
                    progress?(.scanning(source: source, checked: checked))
                }
                let full = canonicalPath(url)
                guard full.hasPrefix(prefix) else { continue }
                let path = String(full.dropFirst(prefix.count))
                guard let p = parts(path), let kind = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      kind.isSymbolicLink != true else { entries.skipDescendants(); continue }
                if kind.isDirectory == true {
                    if !source.descend(p) { entries.skipDescendants() }
                    continue
                }
                if source.isSessionSource {
                    if let entry = ArchiveSessionPath(p, source: source), let stamp = try? file(url),
                       stamp.size > 0, stamp.date <= age,
                       entry.media == .session || (policy.media.contains(.resource) && stamp.size >= minimum) {
                        sessionFiles.append((entry, path, url, stamp))
                    }
                    continue
                }
                guard source.accepts(path), policy.media.contains(ArchiveMedia.classify(path)), let stamp = try? file(url), stamp.size > 0,
                      stamp.size >= minimum, stamp.date <= age else { continue }
                let id = source.rawValue + ":" + stamp.key
                let paths = (groups[id]?.paths ?? []) + [path]
                groups[id] = ArchiveCandidate(source: source, paths: paths.sorted(), stamp: stamp)
            }
            if !sessionFiles.isEmpty { progress?(.readingSessions(source: source, files: sessionFiles.count)) }
            let sessionGroups = try ArchiveSessions.candidates(sessionFiles, source: source, root: root, media: policy.media)
            groups.merge(sessionGroups) { _, new in new }
        }
        return ArchiveListing(candidates: groups.values.sorted { ($0.stamp.date, $0.id) < ($1.stamp.date, $1.id) }, issues: issues.sorted())
    }
}
