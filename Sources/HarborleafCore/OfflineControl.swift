import Foundation

/// The wire response is an object, not an RC envelope. Nil Go slices/maps are
/// accepted as empty; identity fields must always be present.
struct OfflineStatus: Codable, Sendable {
    struct TransferPresentation: Codable, Sendable {
        var queued: Int
        var uploading: Int
        var errors: Int
        var retrying: Int
        var verifying: Int
        var needsAttention: Int
        var nextAttemptAt: Int64?
        var transfers: [OfflineTransfer]
        var badgeOverrides: [String: String]? = nil
    }

    var version: Int
    var pid: Int32
    var volumeID: UUID
    var online: Bool
    var paused: Bool
    var initialized: Bool
    var identityBlocked: Bool
    var bytesUsed: Int64
    var queued: Int
    var uploading: Int
    var errors: Int
    var outOfSpace: Bool
    var speed: Double
    var bytesTransferred: Int64
    var pinTotal: Int
    var pinReady: Int
    var conflicts: Int
    var conditionalWrites: Bool
    var lastError: String
    var transfers: [OfflineTransfer]?
    var badges: [String: String]?
    var cached: [String: Bool]?
    var retrying: Int? = nil
    var verifying: Int? = nil
    var needsAttention: Int? = nil
    var nextAttemptAt: Int64? = nil
    var missingPins: [String]? = nil
    var freeBytes: Int64? = nil
    var minimumFreeBytes: Int64? = nil
    var spaceShortfallBytes: Int64? = nil
    var lastSaveFailedAt: Int64? = nil
    var lastSaveFailureCode: String? = nil
    var lastSaveFailurePath: String? = nil
    var transferPresentation: TransferPresentation? = nil

    func snapshot(mountPath: String, phase: MountPhase, migrationMessage: String = "") -> MountSnapshot {
        let presentation = transferPresentation
        let displayedBadges = (badges ?? [:]).merging(presentation?.badgeOverrides ?? [:]) { _, visible in visible }
        var snapshot = MountSnapshot(phase: phase, message: "",
            mountPath: mountPath, bytesUsed: bytesUsed,
            queued: presentation?.queued ?? queued, uploading: presentation?.uploading ?? uploading, errors: presentation?.errors ?? errors,
            outOfSpace: outOfSpace, speed: speed, bytesTransferred: bytesTransferred, lastError: lastError,
            online: online, paused: paused, initialized: initialized, identityBlocked: identityBlocked,
            pinTotal: pinTotal, pinReady: pinReady, conflicts: conflicts, conditionalWrites: conditionalWrites,
            transferItems: presentation?.transfers ?? transfers ?? [], badges: displayedBadges, engineVersion: 2, migrationMessage: migrationMessage)
        if let presentation {
            snapshot.retrying = presentation.retrying
            snapshot.verifying = presentation.verifying
            snapshot.needsAttention = presentation.needsAttention
            snapshot.nextAttemptAt = presentation.nextAttemptAt
            snapshot.unfilteredLocalChanges = queued > 0 || uploading > 0 || errors > 0 || conflicts > 0
        } else {
            snapshot.retrying = retrying
            snapshot.verifying = verifying
            snapshot.needsAttention = needsAttention
            snapshot.nextAttemptAt = nextAttemptAt
        }
        snapshot.missingPins = missingPins
        snapshot.freeBytes = freeBytes; snapshot.minimumFreeBytes = minimumFreeBytes; snapshot.spaceShortfallBytes = spaceShortfallBytes
        snapshot.cached = cached
        snapshot.lastSaveFailedAt = lastSaveFailedAt
        snapshot.lastSaveFailureCode = lastSaveFailureCode
        snapshot.lastSaveFailurePath = lastSaveFailurePath
        return snapshot
    }
}

struct OfflineAction: Codable, Sendable {
    var action: String
    var path: String?
    var source: String?
    var operationID: String?
    var resolution: String?

    func validate() throws {
        guard ["pin", "unpin", "evict", "pause", "resume", "retry", "sync", "import", "resolve", "flush", "shutdown", "delete", "restore", "export"].contains(action) else {
            throw HarborleafError.invalid(L("未知离线服务操作。"))
        }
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
              ["status", "action", "trash"].contains(endpoint), (body?.count ?? 0) <= 1_048_576,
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

    private func call<T: Decodable>(_ endpoint: String, body: Data? = nil, timeout: TimeInterval = 5, as: T.Type = T.self) async throws -> T {
        let (data, response) = try await session.data(for: request(endpoint, body: body, timeout: timeout))
        guard data.count <= 16_777_216 else { throw HarborleafError.engine(L("离线控制响应超过大小限制。")) }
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
                default: throw FileIntegrationError.rejected
                }
            }
            throw HarborleafError.engine(L("离线控制失败，请检查服务状态后重试。"))
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func status() async throws -> OfflineStatus {
        let status: OfflineStatus = try await call("status")
        guard status.version == 2, status.pid == pid, status.volumeID == volumeID else {
            throw HarborleafError.engine(L("离线服务版本、PID 或卷 ID 与会话不一致，拒绝操作。"))
        }
        return status
    }

    @discardableResult
    func action(_ action: OfflineAction) async throws -> CacheEvictionResult? {
        try action.validate()
        _ = try await status()
        let timeout: TimeInterval = ["import", "delete", "evict"].contains(action.action) ? 1800 : (action.action == "resume" ? 30 : 5)
        let result: ActionResult = try await call("action", body: JSONEncoder().encode(action), timeout: timeout)
        guard result.ok else { throw HarborleafError.engine(L("离线服务未确认操作成功。")) }
        return result.eviction
    }

    func exportChanges(to parent: URL) async throws -> OfflineExportReceipt {
        let action = OfflineAction(action: "export", path: parent.path)
        try action.validate()
        _ = try await status()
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
        _ = try await status()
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

    private struct ControlError: Decodable { let code: String? }
    private struct ActionResult: Decodable { let ok: Bool; let eviction: CacheEvictionResult? }
    private final class LoopbackDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
