import Foundation

public enum RemoteProtocol: String, Codable, CaseIterable, Sendable {
    case webdav, ftp, sftp
    public var title: String { rawValue == "webdav" ? "WebDAV" : rawValue.uppercased() }
    public var placeholder: String {
        switch self {
        case .webdav: return "https://server.example/dav/"
        case .ftp: return "ftp://server.example:21"
        case .sftp: return "sftp://server.example:22"
        }
    }
}

public enum PerformanceMode: String, Codable, CaseIterable, Sendable {
    case balanced, throughput, lowMemory
    public var title: String {
        switch self { case .balanced: return "均衡"; case .throughput: return "高吞吐"; case .lowMemory: return "低内存" }
    }
    public var transfers: Int { switch self { case .balanced: return 4; case .throughput: return 8; case .lowMemory: return 2 } }
    public var readStreams: Int { switch self { case .balanced: return 2; case .throughput: return 4; case .lowMemory: return 1 } }
    public var bufferMiB: Int { switch self { case .balanced: return 4; case .throughput: return 8; case .lowMemory: return 2 } }
    public var readAheadMiB: Int { switch self { case .balanced: return 32; case .throughput: return 64; case .lowMemory: return 8 } }
}

public struct ConnectionProfile: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: RemoteProtocol
    public var endpoint: String
    public var username: String
    public var remotePath: String
    public var privateKeyPath: String
    public var knownHostsPath: String
    public var hostKeys: String
    public var ftpTLS: Bool
    public var readOnly: Bool
    public var autoConnect: Bool
    public var performance: PerformanceMode
    public var cacheGiB: Int
    public var directoryCacheSeconds: Int
    // Optional so old profiles keep both their decoding and cache identity unchanged.
    public var openSSH: OpenSSHOptions?
    public var engineVersion: Int?
    /// Display/export name, independent of connection identity. Nil/empty follows name.
    public var mountName: String?
    /// Full local mount directory; never a remote directory. Nil/empty uses AppPaths.mounts.
    public var localMountPath: String?

    public init(id: UUID = UUID(), name: String = "", kind: RemoteProtocol = .webdav,
                endpoint: String = "", username: String = "", remotePath: String = "",
                privateKeyPath: String = "", knownHostsPath: String = "", hostKeys: String = "",
                ftpTLS: Bool = false, readOnly: Bool = false, autoConnect: Bool = false,
                performance: PerformanceMode = .balanced, cacheGiB: Int = 20, directoryCacheSeconds: Int = 30,
                openSSH: OpenSSHOptions? = nil, engineVersion: Int? = 2,
                mountName: String? = "", localMountPath: String? = "") {
        self.id = id; self.name = name; self.kind = kind; self.endpoint = endpoint
        self.username = username; self.remotePath = remotePath; self.privateKeyPath = privateKeyPath
        self.knownHostsPath = knownHostsPath; self.hostKeys = hostKeys; self.ftpTLS = ftpTLS
        self.readOnly = readOnly; self.autoConnect = autoConnect; self.performance = performance
        self.cacheGiB = cacheGiB; self.directoryCacheSeconds = directoryCacheSeconds
        self.openSSH = openSSH
        self.engineVersion = engineVersion
        self.mountName = mountName; self.localMountPath = localMountPath
    }

    public var remoteName: String { "cm_" + id.uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
    public var remote: String { remoteName + ":" + remotePath }
    public var serverURL: URL? { URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)) }
    public var usesOpenSSH: Bool { kind == .sftp && openSSH != nil }
    public var displayEndpoint: String { usesOpenSSH ? openSSH!.host : endpoint }
    public var remoteDirectoryDescription: String {
        remotePath.isEmpty ? (kind == .sftp ? "登录账户主目录" : "服务器根目录") : remotePath
    }
    public var mountFolderName: String {
        if let mountName, !mountName.isEmpty { return mountName }
        return NFSExportName.make(name)
    }
    var legacyMountFolderName: String {
        let safe = name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || " _-".unicodeScalars.contains($0) ? String($0) : "_" }.joined()
        return String(safe.prefix(64)) + "-" + id.uuidString.prefix(6)
    }
    public func validate(requireHostTrust: Bool = true) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CloudMountError.invalid("请输入连接名称。") }
        if let mountName, !mountName.isEmpty, !NFSExportName.isValid(mountName) {
            throw CloudMountError.invalid("挂载名称只能包含文字、数字、空格、下划线和短横线，不能以空格开头或结尾，且不能超过 255 字节。")
        }
        if let localMountPath, !localMountPath.isEmpty { try MountPathSafety.validateSyntax(expandedPath(localMountPath)) }
        guard !remotePath.contains("\0"), !remotePath.contains("\n"), !remotePath.contains("\r") else {
            throw CloudMountError.invalid("远端目录不能包含换行或空字符。")
        }
        guard (1...1024).contains(cacheGiB), (1...3600).contains(directoryCacheSeconds) else { throw CloudMountError.invalid("缓存大小或目录缓存时间超出范围。") }
        if usesOpenSSH {
            try openSSH!.validate()
            return
        }
        guard let url = serverURL, let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw CloudMountError.invalid("请输入完整服务器地址，用户名和密码请使用独立输入框。")
        }
        let allowed = kind == .webdav ? ["https", "http"] : [kind.rawValue]
        guard allowed.contains(scheme) else { throw CloudMountError.invalid("服务器地址的协议与所选类型不一致。") }
        if let port = url.port, !(1...65535).contains(port) { throw CloudMountError.invalid("端口必须在 1 到 65535 之间。") }
        if kind != .webdav && !["", "/"].contains(url.path) { throw CloudMountError.invalid("FTP / SFTP 的目录请填在远端目录输入框中。") }
        guard !remotePath.contains("\0"), !remotePath.contains("\n"), !endpoint.contains("\n"), !username.contains("\n") else { throw CloudMountError.invalid("连接参数不能包含换行或空字符。") }
        guard (1...1024).contains(cacheGiB), (1...3600).contains(directoryCacheSeconds) else { throw CloudMountError.invalid("缓存大小或目录缓存时间超出范围。") }
        if kind == .sftp {
            guard !username.isEmpty else { throw CloudMountError.invalid("SFTP 需要用户名。") }
            if !privateKeyPath.isEmpty && !FileManager.default.fileExists(atPath: expandedPath(privateKeyPath)) { throw CloudMountError.invalid("找不到 SSH 私钥文件。") }
            if requireHostTrust && hostKeys.isEmpty {
                guard !knownHostsPath.isEmpty, FileManager.default.fileExists(atPath: expandedPath(knownHostsPath)) else {
                    throw CloudMountError.invalid("请先验证 SFTP 主机密钥，或指定已有的 known_hosts 文件。")
                }
            }
        }
    }
}

public struct ConnectionSecret: Codable, Equatable, Sendable {
    public var password: String
    public var keyPassphrase: String
    public init(password: String = "", keyPassphrase: String = "") { self.password = password; self.keyPassphrase = keyPassphrase }
}

public enum MountPhase: String, Codable, Sendable {
    case disconnected, connecting, mounted, draining, recovering, failed
    public var title: String {
        switch self {
        case .disconnected: return "未连接"; case .connecting: return "连接中"; case .mounted: return "已挂载"
        case .draining: return "等待写回"; case .recovering: return "恢复中"; case .failed: return "需要处理"
        }
    }
}

public struct UploadItem: Codable, Identifiable, Equatable, Sendable {
    public var name: String
    public var id: Int64
    public var size: Int64
    public var expiry: Double
    public var tries: Int
    public var delay: Double
    public var uploading: Bool
}

public struct OfflineTransfer: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var path: String
    public var kind: String
    public var state: String
    public var bytes: Int64
    public var total: Int64
    public var tries: Int
    public var error: String
    public var isDirectory: Bool
    public init(id: String, path: String, kind: String, state: String, bytes: Int64 = 0, total: Int64 = 0, tries: Int = 0, error: String = "", isDirectory: Bool = false) {
        self.id = id; self.path = path; self.kind = kind; self.state = state
        self.bytes = bytes; self.total = total; self.tries = tries; self.error = error
        self.isDirectory = isDirectory
    }
    private enum CodingKeys: String, CodingKey { case id, path, kind, state, bytes, total, tries, error, isDirectory }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id); path = try values.decode(String.self, forKey: .path)
        kind = try values.decode(String.self, forKey: .kind); state = try values.decode(String.self, forKey: .state)
        bytes = try values.decode(Int64.self, forKey: .bytes); total = try values.decode(Int64.self, forKey: .total)
        tries = try values.decode(Int.self, forKey: .tries); error = try values.decodeIfPresent(String.self, forKey: .error) ?? ""
        isDirectory = try values.decodeIfPresent(Bool.self, forKey: .isDirectory) ?? false
    }
}

public struct MountSnapshot: Codable, Sendable {
    public var phase: MountPhase
    public var message: String
    public var mountPath: String
    public var bytesUsed: Int64
    public var queued: Int
    public var uploading: Int
    public var errors: Int
    public var outOfSpace: Bool
    public var speed: Double
    public var bytesTransferred: Int64
    public var queue: [UploadItem]
    public var lastError: String
    public var online: Bool
    public var paused: Bool
    public var initialized: Bool
    public var identityBlocked: Bool
    public var pinTotal: Int
    public var pinReady: Int
    public var conflicts: Int
    public var conditionalWrites: Bool
    public var transferItems: [OfflineTransfer]
    public var badges: [String: String]
    public var engineVersion: Int
    public var migrationMessage: String
    public init(phase: MountPhase = .disconnected, message: String = "", mountPath: String = "", bytesUsed: Int64 = 0,
                queued: Int = 0, uploading: Int = 0, errors: Int = 0, outOfSpace: Bool = false, speed: Double = 0,
                bytesTransferred: Int64 = 0, queue: [UploadItem] = [], lastError: String = "",
                online: Bool = false, paused: Bool = false, initialized: Bool = false, identityBlocked: Bool = false,
                pinTotal: Int = 0, pinReady: Int = 0, conflicts: Int = 0, conditionalWrites: Bool = false,
                transferItems: [OfflineTransfer] = [], badges: [String: String] = [:], engineVersion: Int = 1, migrationMessage: String = "") {
        self.phase = phase; self.message = message; self.mountPath = mountPath; self.bytesUsed = bytesUsed
        self.queued = queued; self.uploading = uploading; self.errors = errors; self.outOfSpace = outOfSpace
        self.speed = speed; self.bytesTransferred = bytesTransferred; self.queue = queue; self.lastError = lastError
        self.online = online; self.paused = paused; self.initialized = initialized; self.identityBlocked = identityBlocked
        self.pinTotal = pinTotal; self.pinReady = pinReady; self.conflicts = conflicts; self.conditionalWrites = conditionalWrites
        self.transferItems = transferItems; self.badges = badges; self.engineVersion = engineVersion; self.migrationMessage = migrationMessage
    }
    public var hasPendingWrites: Bool { queued > 0 || uploading > 0 || errors > 0 || outOfSpace || conflicts > 0 }
}

public enum CloudMountError: LocalizedError {
    case invalid(String), engine(String), pending(String), unavailable(String)
    public var errorDescription: String? {
        switch self { case .invalid(let text), .engine(let text), .pending(let text), .unavailable(let text): return text }
    }
}

public func expandedPath(_ path: String) -> String { (path as NSString).expandingTildeInPath }
