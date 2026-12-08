import CodexZstd
import Darwin
import Foundation

public struct ArchiveSessionMetadata: Codable, Equatable, Sendable {
    public let title: String
    public let project: String?
    public let sessionID: String
    public let started: Date?

    var isValid: Bool {
        !title.isEmpty && title.utf8.count <= 240 && (project?.utf8.count ?? 0) <= 1_024 &&
            ArchiveSessionPath.identifier(sessionID) == sessionID
    }
}

struct ArchiveSessionPath: Equatable {
    let id: String
    let projectFolder: String?
    let media: ArchiveMedia
    let compressed: Bool

    init?(_ parts: [String], source: ArchiveSource) {
        guard let folder = parts.first, let name = parts.last else { return nil }
        let extensionName = (name as NSString).pathExtension.lowercased()
        let stem = (name as NSString).deletingPathExtension
        switch source {
        case .codex:
            switch folder {
            case "sessions", "archived_sessions":
                let compressed = Self.isCompressed(name)
                let jsonl = compressed ? stem : name
                let rolloutStem = (jsonl as NSString).deletingPathExtension
                guard (jsonl as NSString).pathExtension.lowercased() == "jsonl", rolloutStem.hasPrefix("rollout-"),
                      (folder == "sessions" ? parts.count == 5 && Self.codexDateFolders(Array(parts.dropLast())) : parts.count == 2)
                else { return nil }
                // A reverted thread may append `_<rollout-id>` to its original thread ID.
                let rollout = rolloutStem.dropFirst("rollout-".count)
                guard rollout.count >= 56, rollout[rollout.index(rollout.startIndex, offsetBy: 19)] == "-",
                      Self.timestampName(String(rollout.prefix(19))) else { return nil }
                let ids = rollout.dropFirst(20).split(separator: "_", omittingEmptySubsequences: false)
                guard let first = ids.first, ids.count <= 2, ids.allSatisfy({ Self.identifier(String($0)) != nil }),
                      let id = Self.identifier(String(first)) else { return nil }
                self.init(id, nil, .session, compressed: compressed)
            case "generated_images":
                guard parts.count == 3, let id = Self.identifier(parts[1]),
                      ["png", "jpg", "jpeg", "webp", "gif"].contains(extensionName) else { return nil }
                self.init(id, nil, .resource)
            default: return nil
            }
        case .claudeCode:
            switch folder {
            case "projects":
                if parts.count == 3, extensionName == "jsonl", let id = Self.identifier(stem) {
                    self.init(id, parts[1], .session)
                } else {
                    guard parts.count == 5, let id = Self.identifier(parts[2]) else { return nil }
                    switch parts[3] {
                    case "subagents":
                        guard stem.hasPrefix("agent-"), ["jsonl", "json"].contains(extensionName) else { return nil }
                    case "tool-results":
                        guard ["txt", "json"].contains(extensionName) else { return nil }
                    default: return nil
                    }
                    self.init(id, parts[1], .resource)
                }
            case "file-history":
                guard parts.count == 3, let id = Self.identifier(parts[1]),
                      name.range(of: #"^[0-9a-fA-F]+@v[0-9]+$"#, options: .regularExpression) != nil else { return nil }
                self.init(id, nil, .resource)
            default: return nil
            }
        default: return nil
        }
    }

    private init(_ id: String, _ projectFolder: String?, _ media: ArchiveMedia, compressed: Bool = false) {
        self.id = id
        self.projectFolder = projectFolder
        self.media = media
        self.compressed = compressed
    }

    static func isCompressed(_ path: String) -> Bool { path.lowercased().hasSuffix(".jsonl.zst") }

    static func identifier(_ value: String) -> String? {
        UUID(uuidString: value)?.uuidString.lowercased()
    }

    static func descend(_ parts: [String], source: ArchiveSource) -> Bool {
        guard let folder = parts.first else { return false }
        switch (source, folder) {
        case (.codex, "sessions"): return codexDateFolders(parts)
        case (.codex, "archived_sessions"): return parts.count == 1
        case (.codex, "generated_images"), (.claudeCode, "file-history"):
            return parts.count == 1 || (parts.count == 2 && identifier(parts[1]) != nil)
        case (.claudeCode, "projects"):
            if parts.count <= 2 { return true }
            guard parts.count <= 4, identifier(parts[2]) != nil else { return false }
            return parts.count == 3 || ["subagents", "tool-results"].contains(parts[3])
        default: return false
        }
    }

    private static func codexDateFolders(_ parts: [String]) -> Bool {
        guard parts.count <= 4 else { return false }
        return zip(parts.dropFirst(), [4, 2, 2]).allSatisfy { value, length in
            value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) }
        }
    }

    private static func timestampName(_ value: String) -> Bool {
        value.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil
    }
}

package enum ArchiveSessions {
    typealias File = (record: ArchiveSessionPath, path: String, url: URL, stamp: ArchiveStamp)

    static func candidates(_ files: [File], source: ArchiveSource, root: URL,
                           media: Set<ArchiveMedia>) throws -> [String: ArchiveCandidate] {
        guard !files.isEmpty, !media.isDisjoint(with: [.session, .resource]) else { return [:] }
        var groups: [String: ArchiveCandidate] = [:]
        var owners: [String: [(file: File, metadata: ArchiveSessionMetadata)]] = [:]
        let names = source == .codex ? codexTitles(root) : [:]
        for file in files where file.record.media == .session {
            try Task.checkCancellation()
            guard let metadata = try? read(file, source: source, named: names[file.record.id]) else { continue }
            owners[file.record.id, default: []].append((file, metadata))
            if media.contains(.session) { append(file, source, metadata, to: &groups) }
        }
        for file in files where file.record.media == .resource {
            try Task.checkCancellation()
            let folder = file.record.projectFolder
            let options = (owners[file.record.id] ?? []).filter { folder == nil || $0.file.record.projectFolder == folder }
            // A Claude Code file-history directory identifies its project only by session ID.
            guard source != .claudeCode || Set(options.map { $0.file.record.projectFolder }).count == 1,
                  let owner = options.max(by: { ($0.file.stamp.date, $0.file.path) < ($1.file.stamp.date, $1.file.path) }) else { continue }
            append(file, source, owner.metadata, to: &groups)
        }
        return groups
    }

    private static func append(_ file: File, _ source: ArchiveSource, _ metadata: ArchiveSessionMetadata,
                               to groups: inout [String: ArchiveCandidate]) {
        let key = [source.rawValue, file.record.id, file.record.projectFolder ?? "", file.record.media.rawValue,
                   file.record.compressed ? "zstd" : "", file.stamp.key]
            .joined(separator: "\u{0}")
        let paths = (groups[key]?.paths ?? []) + [file.path]
        groups[key] = ArchiveCandidate(source: source, paths: paths.sorted(), stamp: file.stamp, session: metadata)
    }

    private static func read(_ file: File, source: ArchiveSource, named: String?) throws -> ArchiveSessionMetadata? {
        let (head, tail) = try slices(file.url, expected: file.stamp, prefixSize: 1_048_576,
                                      suffixSize: source == .codex ? 0 : 524_288, compressed: file.record.compressed)
        var project: String?, started: Date?, prompt: String?, title = named
        if source == .codex {
            let firstLine = head.prefix { $0 != 10 }
            guard let first = jsonObject(firstLine) else { return nil }
            let payload: [String: Any]
            if first["type"] as? String == "session_meta", let modern = first["payload"] as? [String: Any] {
                payload = modern
            } else if first["type"] == nil, date(first["timestamp"] as? String) != nil {
                payload = first
            } else { return nil }
            guard let id = payload["id"] as? String, ArchiveSessionPath.identifier(id) == file.record.id else { return nil }
            project = clean(payload["cwd"] as? String, limit: 1_024)
            started = date(payload["timestamp"] as? String ?? first["timestamp"] as? String)
            if title == nil {
                for bytes in head.split(separator: 10).dropFirst() {
                    guard let line = jsonObject(bytes) else { continue }
                    let type = line["type"] as? String
                    let body = line["payload"] as? [String: Any] ?? line
                    if type == "event_msg", body["type"] as? String == "user_message" {
                        prompt = clean(body["message"] as? String, limit: 240)
                    } else if (type == "response_item" || type == "message"), body["role"] as? String == "user" {
                        prompt = messageText(body["content"], types: ["input_text", "text"])
                    }
                    if let value = prompt, isPrompt(value) { break }
                    prompt = nil
                }
            }
        } else {
            let belongs: ([String: Any]) -> Bool = { line in
                (line["sessionId"] as? String).flatMap(ArchiveSessionPath.identifier) == file.record.id
            }
            let entries = jsonLines(head).filter(belongs)
            guard !entries.isEmpty else { return nil }
            project = entries.lazy.compactMap { clean($0["cwd"] as? String, limit: 1_024) }.first
            started = entries.lazy.compactMap { date($0["timestamp"] as? String) }.first
            let customTitle: ([String: Any]) -> String? = { line in
                line["type"] as? String == "custom-title" ? clean(line["customTitle"] as? String, limit: 240) : nil
            }
            title = jsonLines(tail).reversed().lazy.filter(belongs).compactMap(customTitle).first ??
                entries.reversed().lazy.compactMap(customTitle).first
            prompt = entries.lazy.compactMap { line -> String? in
                guard line["type"] as? String == "user", line["isSidechain"] as? Bool != true,
                      line["isMeta"] as? Bool != true, line["isCompactSummary"] as? Bool != true,
                      let message = line["message"] as? [String: Any],
                      let candidate = messageText(message["content"], types: ["text"]), isPrompt(candidate) else { return nil }
                return candidate
            }.first
        }
        return ArchiveSessionMetadata(title: title ?? prompt ?? file.record.id, project: project,
                                      sessionID: file.record.id, started: started)
    }

    private static func codexTitles(_ root: URL) -> [String: String] {
        let url = root.appendingPathComponent("session_index.jsonl")
        guard let (head, tail) = try? slices(url, prefixSize: 1_048_576, suffixSize: 1_048_576) else { return [:] }
        var result: [String: String] = [:]
        for line in jsonLines(head) + jsonLines(tail) {
            guard let id = (line["id"] as? String).flatMap(ArchiveSessionPath.identifier),
                  let title = clean(line["thread_name"] as? String, limit: 240) else { continue }
            result[id] = title
        }
        return result
    }

    private static func messageText(_ content: Any?, types: Set<String>) -> String? {
        if let text = content as? String { return clean(text, limit: 240) }
        return (content as? [[String: Any]])?.lazy.compactMap { item in
            guard let type = item["type"] as? String, types.contains(type) else { return nil }
            return clean(item["text"] as? String, limit: 240)
        }.first
    }

    private static func isPrompt(_ value: String) -> Bool {
        !["# AGENTS.md", "<environment_context>", "<permissions", "<local-command", "<command-name>", "<system-reminder>"].contains { value.hasPrefix($0) }
    }

    private static func clean(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let bounded = String(decoding: value.utf8.prefix(limit - 2), as: UTF8.self)
        let text = bounded.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
            .filter { !$0.isEmpty }.joined(separator: " ")
        return text.isEmpty ? nil : text
    }

    private static func date(_ value: String?) -> Date? {
        guard let value else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = format.date(from: value) { return date }
        format.formatOptions = [.withInternetDateTime]
        return format.date(from: value)
    }

    private static func jsonLines(_ data: Data) -> [[String: Any]] {
        data.split(separator: 10).compactMap(jsonObject)
    }

    private static func jsonObject(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    package static func previewPrefix(_ url: URL, bytes: Int) throws -> Data {
        try slices(url, prefixSize: bytes, suffixSize: 0, compressed: ArchiveSessionPath.isCompressed(url.lastPathComponent)).0
    }

    private static func slices(_ url: URL, expected: ArchiveStamp? = nil,
                               prefixSize: Int, suffixSize: Int, compressed: Bool = false) throws -> (Data, Data) {
        _ = try ArchiveFiles.directory(url.deletingLastPathComponent())
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ArchiveError.unavailable }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { throw ArchiveError.invalid }
        let start = ArchiveStamp(s)
        if let expected, start != expected { throw ArchiveError.changed }
        var head: Data
        if compressed {
            head = Data(count: prefixSize)
            var written = 0
            let status = head.withUnsafeMutableBytes { harborleaf_zstd_prefix(fd, $0.baseAddress, prefixSize, &written) }
            guard status == 0 else { throw ArchiveError.invalid }
            head.count = written
        } else {
            head = try input.read(upToCount: prefixSize) ?? Data()
        }
        var tail = Data()
        if suffixSize > 0, start.size > head.count {
            let offset = max(0, start.size - Int64(suffixSize))
            try input.seek(toOffset: UInt64(offset))
            tail = try input.read(upToCount: suffixSize) ?? Data()
            // An arbitrary seek may start in a partial JSON record.
            if offset > 0 { tail = tail.firstIndex(of: 10).map { Data(tail.suffix(from: $0 + 1)) } ?? Data() }
        }
        guard fstat(fd, &s) == 0, ArchiveStamp(s) == start else { throw ArchiveError.changed }
        return (head, tail)
    }
}
