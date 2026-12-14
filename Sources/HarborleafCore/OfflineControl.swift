import Foundation
import OSLog

struct OfflineAction: Codable, Sendable {
    var action: String
    var path: String?
    var source: String?
    var operationID: String?
    var resolution: String?
    var serverSHA256: String?
    var localSHA256: String?
    var token: String?
    var excluded: [String]?

    func validate() throws {
        guard ["pin", "unpin", "evict", "pause", "resume", "retry", "sync", "import", "resolve", "flush", "shutdown", "delete", "restore", "export", "reviewImages", "resolveImages",
               "reviewDeleteRemainder", "confirmDeleteRemainder"].contains(action) else {
            throw HarborleafError.invalid(L("未知离线服务操作。"))
        }
        if ["reviewDeleteRemainder", "confirmDeleteRemainder"].contains(action) {
            guard let operationID, UUID(uuidString: operationID) != nil, path == nil else { throw FileIntegrationError.invalidRequest }
            if action == "confirmDeleteRemainder" {
                guard let token, token.count == 64, token.allSatisfy(\.isHexDigit), (excluded ?? []).count <= 2000 else { throw FileIntegrationError.invalidRequest }
                for path in excluded ?? [] { try OfflineControl.validatePath(path) }
            }
        } else if token != nil || excluded != nil { throw FileIntegrationError.invalidRequest }
        if action == "export" {
            guard let path else { throw FileIntegrationError.invalidPath }
            try MountPathSafety.validateSyntax(path)
        } else if let path { try OfflineControl.validatePath(path) }
        if ["pin", "unpin", "evict", "sync", "import", "delete"].contains(action), path == nil {
            throw HarborleafError.invalid(L("该操作需要连接根目录内的相对路径。"))
        }
        if action == "delete" {
            guard path?.isEmpty == false else { throw FileIntegrationError.invalidPath }
            guard let operationID, UUID(uuidString: operationID) != nil else { throw FileIntegrationError.invalidRequest }
        }
        if action == "restore" {
            guard let operationID, UUID(uuidString: operationID) != nil, path == nil else { throw FileIntegrationError.invalidRequest }
        }
        if action == "import" {
            guard let source, source.hasPrefix("/"), !source.contains("\0"),
                  !source.contains("\n"), !source.contains("\r"),
                  !source.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else {
                throw HarborleafError.invalid(L("导入源必须是本地绝对路径。"))
            }
        } else if source != nil { throw HarborleafError.invalid(L("只有导入操作接受本地源路径。")) }
        if ["reviewImages", "resolveImages"].contains(action) {
            guard let operationID, UUID(uuidString: operationID) != nil else { throw FileIntegrationError.invalidRequest }
            if action == "resolveImages" {
                guard ["keepLocal", "keepRemote", "keepBoth"].contains(resolution ?? ""),
                      [serverSHA256, localSHA256].allSatisfy({ $0?.count == 64 && $0!.allSatisfy({ $0.isHexDigit }) }) else { throw FileIntegrationError.invalidRequest }
            }
        }
        if action == "resolve" {
            guard let operationID, UUID(uuidString: operationID) != nil,
                  let resolution, !resolution.isEmpty, resolution.count <= 64,
                  resolution.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "_-".unicodeScalars.contains($0) }) else {
                throw HarborleafError.invalid(L("冲突处理需要有效的操作 UUID 和处理方式。"))
            }
        }
    }
}

/// All actions verify the authenticated service identity first. No host/path
/// input can redirect this client outside its fixed IPv4 loopback origin.
struct OfflineControl: Sendable {
    let port: UInt16
    let token: String
    let volumeID: UUID
    let pid: Int32
    private let session: URLSession
    private static let largeResponseThreshold = 16 * 1024 * 1024
    private static let logger = Logger(subsystem: "com.sigurd.harborleaf", category: "OfflineControl")
    private static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 1800
        return URLSession(configuration: configuration, delegate: LoopbackDelegate(), delegateQueue: nil)
    }()

    init(port: UInt16, token: String, volumeID: UUID, pid: Int32, session: URLSession? = nil) {
        self.port = port; self.token = token; self.volumeID = volumeID; self.pid = pid
        self.session = session ?? Self.shared
    }

    static func validatePath(_ path: String) throws {
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0"), !path.contains("\n"), !path.contains("\r"),
              !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." }),
              path.isEmpty || !path.split(separator: "/", omittingEmptySubsequences: false).contains("") else {
            throw HarborleafError.invalid(L("路径必须是连接根目录内的相对路径，不能包含 . 或 ..。"))
        }
    }

    func request(_ endpoint: String, body: Data? = nil, timeout: TimeInterval = 5) throws -> URLRequest {
        guard port > 0, pid > 0, token.count >= 32,
              token.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/=_-").contains($0) }),
              ["status", "action", "trash", "finder-status"].contains(endpoint), (body?.count ?? 0) <= 1_048_576,
              timeout > 0, timeout <= 1800 else {
            throw HarborleafError.invalid(L("离线控制地址、认证或请求大小无效。"))
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/\(endpoint)")!)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    private func call<T: Decodable>(_ endpoint: String, body: Data? = nil, timeout: TimeInterval = 5,
                                    query: [URLQueryItem] = [], as: T.Type = T.self) async throws -> T {
        var request = try request(endpoint, body: body, timeout: timeout)
        if !query.isEmpty {
            var components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            components.queryItems = query
            request.url = components.url
        }
        let (data, response) = try await session.data(for: request)
        let large = data.count > Self.largeResponseThreshold
        if large && endpoint != "status" { throw OversizedResponse() }
        guard let http = response as? HTTPURLResponse, http.url?.host == "127.0.0.1", http.url?.port == Int(port),
              (200..<300).contains(http.statusCode) else {
            // Never echo arbitrary remote diagnostics: they may contain secrets.
            if (response as? HTTPURLResponse)?.statusCode == 401 {
                throw HarborleafError.engine(L("离线控制认证失败（unauthorized）。"))
            }
            if (response as? HTTPURLResponse)?.statusCode == 409 {
                switch (try? JSONDecoder().decode(ControlError.self, from: data))?.code {
                case "identity_changed": throw HarborleafError.invalid(L("SSH 设置和上次连接时仍然不一样，所以还不能继续同步。如果只是换了计算节点、文件夹还是原来那个，请选“核对并恢复同步”。"))
                case "exists": throw FileIntegrationError.collision
                case "needs_network": throw FileIntegrationError.needsNetwork
                case "image_unavailable": throw HarborleafError.engine(L("无法读取图片。请确认图片完整且格式受支持，或在 Finder 中查看。"))
                case "conflict_changed": throw HarborleafError.engine(L("图片版本已经变化，请重新比较后再选择。"))
                case "folder_not_empty": throw DeleteRemainderError.folderNotEmpty
                case "remainder_changed": throw DeleteRemainderError.changed
                case "remainder_too_large": throw DeleteRemainderError.tooLarge
                case "busy": throw FileIntegrationError.busy
                case "forbidden": throw FileIntegrationError.forbidden
                case "read_only": throw FileIntegrationError.readOnly
                case "not_found": throw FileIntegrationError.notFound
                case "evict_pinned": throw FileIntegrationError.evictPinned
                case "evict_pinned_children": throw FileIntegrationError.evictPinnedChildren
                case "evict_pending": throw FileIntegrationError.evictPending
                case "evict_conflict": throw FileIntegrationError.evictConflict
                case "evict_in_use": throw FileIntegrationError.evictInUse
                case "evict_protected": throw FileIntegrationError.evictProtected
                case "evict_failed": throw FileIntegrationError.evictFailed
                case "storage_failed": throw HarborleafError.engine(L("存储操作未完成。请刷新用量，再检查本机可用空间。"))
                default: throw FileIntegrationError.rejected
                }
            }
            throw HarborleafError.engine(L("离线控制失败，请检查服务状态后重试。"))
        }
        if large {
            Self.logger.warning("Offline status is \(data.count, privacy: .public) bytes; use a scoped status query for repeated requests.")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func status() async throws -> OfflineStatus { try await status(query: []) }

    func summaryStatus(includeTransfers: Bool = false) async throws -> OfflineStatus {
        try await status(query: [.init(name: "desktop", value: "1"), .init(name: "transfers", value: includeTransfers ? "1" : "0")])
    }

    func presentationStatus() async throws -> OfflineStatus {
        // Older helpers ignore mac=1 and honor the scoped desktop query.
        try await status(query: [.init(name: "mac", value: "1"), .init(name: "desktop", value: "1"),
                                 .init(name: "transfers", value: "1")])
    }

    func finderBadges(paths: [String]) async throws -> [String: String] {
        guard !paths.isEmpty, paths.count <= 256 else { return [:] }
        for path in paths { try Self.validatePath(path) }
        let body = try JSONEncoder().encode(["paths": paths])
        let status: OfflineStatus = try await call("finder-status", body: body, timeout: 2)
        try verifyIdentity(status)
        let requested = Set(paths)
        return (status.badges ?? [:]).filter { requested.contains($0.key) }
    }

    private func status(query: [URLQueryItem]) async throws -> OfflineStatus {
        let status: OfflineStatus = try await call("status", query: query)
        try verifyIdentity(status)
        return status
    }

    private func verifyIdentity(_ status: OfflineStatus) throws {
        guard status.version == 2, status.pid == pid, status.volumeID == volumeID else {
            throw HarborleafError.engine(L("离线服务版本、PID 或卷 ID 与会话不一致，拒绝操作。"))
        }
    }

    @discardableResult
    func action(_ action: OfflineAction) async throws -> CacheEvictionResult? {
        try action.validate()
        _ = try await summaryStatus()
        let timeout: TimeInterval
        switch action.action {
        case "import", "delete", "evict": timeout = 1800
        // Keeping the local version can snapshot a large file or recheck a remote folder.
        case "resolve" where action.resolution == "keepLocal": timeout = 1800
        case "resolveImages": timeout = 180
        // Explicit refresh can wait on a remote directory listing.
        case "resume", "sync": timeout = 30
        default: timeout = 5
        }
        let result: ActionResult = try await call("action", body: JSONEncoder().encode(action), timeout: timeout)
        guard result.ok else { throw HarborleafError.engine(L("离线服务未确认操作成功。")) }
        return result.eviction
    }

    func applyTextMerge(_ operationID: String, serverHash: String, localHash: String, text: String) async throws {
        guard UUID(uuidString: operationID) != nil,
              [serverHash, localHash].allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) else { throw FileIntegrationError.invalidRequest }
        _ = try await summaryStatus()
        var request = try request("action", body: Data(), timeout: 1800)
        var components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "action", value: "mergeText"), URLQueryItem(name: "operationID", value: operationID),
                                 URLQueryItem(name: "serverSHA256", value: serverHash), URLQueryItem(name: "localSHA256", value: localHash)]
        request.url = components.url; request.httpBody = nil
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("merge.txt")
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw FileIntegrationError.invalidRequest }
        try Data(text.utf8).write(to: file)
        let (data, response) = try await session.upload(for: request, fromFile: file)
        guard let http = response as? HTTPURLResponse, http.url?.host == "127.0.0.1", http.url?.port == Int(port),
              (200..<300).contains(http.statusCode), data.count <= 16_777_216,
              let result = try? JSONDecoder().decode(ActionResult.self, from: data), result.ok else {
            throw HarborleafError.engine(L("未能保存合并稿，文件可能已变化或服务不支持此操作。请重新比较后重试。"))
        }
    }

    func reviewImages(_ operationID: String) async throws -> ImageReview {
        let action = OfflineAction(action: "reviewImages", operationID: operationID)
        try action.validate()
        _ = try await summaryStatus()
        struct Result: Decodable { let ok: Bool; let review: ImageReview? }
        let result: Result = try await call("action", body: JSONEncoder().encode(action), timeout: 180)
        guard result.ok, let review = result.review else { throw FileIntegrationError.invalidResponse }
        return review
    }

    func storage(_ action: StorageAction) async throws -> StorageReport {
        struct Result: Decodable { let ok: Bool; let storage: StorageReport }
        let status = try await summaryStatus()
        guard action == .report || !status.identityBlocked else {
            throw HarborleafError.pending(L("请先核对连接身份，再清理本机数据。"))
        }
        let result: Result
        do {
            result = try await call("action", body: JSONEncoder().encode(["action": action.rawValue]),
                                    timeout: action == .report ? 30 : 180)
        } catch FileIntegrationError.rejected {
            throw HarborleafError.unavailable(L("当前离线服务不支持存储管理。请在同步完成后安全断开，再重新连接。"))
        }
        guard result.ok else { throw FileIntegrationError.invalidResponse }
        try result.storage.validate()
        return result.storage
    }

    /// Lists what the server still holds in a folder whose deletion was refused. Reads only.
    func reviewDeleteRemainder(_ operationID: String) async throws -> DeleteRemainder {
        let action = OfflineAction(action: "reviewDeleteRemainder", operationID: operationID)
        try action.validate()
        _ = try await summaryStatus()
        struct Result: Decodable { let ok: Bool; let remainder: DeleteRemainder? }
        let result: Result = try await call("action", body: JSONEncoder().encode(action), timeout: 90)
        guard result.ok, let remainder = result.remainder, remainder.operationID.caseInsensitiveCompare(operationID) == .orderedSame,
              Set(remainder.entries.map(\.path)).count == remainder.entries.count else { throw FileIntegrationError.invalidResponse }
        try Self.validatePath(remainder.path)
        for entry in remainder.entries {
            try Self.validatePath(entry.path)
            guard entry.path.hasPrefix(remainder.path + "/") else { throw FileIntegrationError.invalidResponse }
        }
        return remainder
    }

    /// Deletes exactly the reviewed listing minus the excluded paths. The
    /// service refuses when the server no longer matches what was reviewed.
    func confirmDeleteRemainder(_ operationID: String, token: String, excluded: [String]) async throws -> DeleteRemainderResult {
        let action = OfflineAction(action: "confirmDeleteRemainder", operationID: operationID, token: token, excluded: excluded)
        try action.validate()
        _ = try await summaryStatus()
        struct Result: Decodable { let ok: Bool; let result: DeleteRemainderResult? }
        let result: Result = try await call("action", body: JSONEncoder().encode(action), timeout: 90)
        guard result.ok, let outcome = result.result else { throw FileIntegrationError.invalidResponse }
        return outcome
    }

    func exportChanges(to parent: URL) async throws -> OfflineExportReceipt {
        let action = OfflineAction(action: "export", path: parent.path)
        try action.validate()
        _ = try await summaryStatus()
        let receipt: OfflineExportReceipt
        do {
            receipt = try await call("action", body: JSONEncoder().encode(action), timeout: 1800)
        } catch FileIntegrationError.rejected {
            throw HarborleafError.engine(L("未能完成导出。请选择可写的本机文件夹，并核对可用空间。"))
        }
        let directory = URL(fileURLWithPath: receipt.directory, isDirectory: true).standardizedFileURL
        guard receipt.ok, receipt.directory.hasPrefix("/"), receipt.completeFiles >= 0, receipt.incompleteFiles >= 0,
              directory.deletingLastPathComponent().path == parent.standardizedFileURL.path else {
            throw FileIntegrationError.invalidResponse
        }
        return receipt
    }

    func trashList() async throws -> [TrashItem] {
        _ = try await summaryStatus()
        let result: TrashResult = try await call("trash")
        let items = result.items ?? []
        guard Set(items.map(\.id)).count == items.count else { throw FileIntegrationError.invalidResponse }
        for item in items {
            guard UUID(uuidString: item.id) != nil, !item.originalPath.isEmpty, item.size >= 0 else { throw FileIntegrationError.invalidResponse }
            try Self.validatePath(item.originalPath)
            try Self.validatePath(item.trashedPath)
        }
        return items
    }

    private struct TrashResult: Decodable { let items: [TrashItem]? }
    private struct OversizedResponse: LocalizedError {
        var errorDescription: String? { L("离线控制响应超过大小限制。") }
    }

    private struct ControlError: Decodable { let code: String? }
    private struct ActionResult: Decodable { let ok: Bool; let eviction: CacheEvictionResult? }
    private final class LoopbackDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
