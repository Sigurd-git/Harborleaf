import Foundation
import Security

public struct AppPaths: Sendable {
    public let root: URL
    public let mounts: URL
    public init(root: URL? = nil, mounts: URL? = nil) {
        self.root = root ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CloudMount", isDirectory: true)
        self.mounts = mounts ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("CloudMount", isDirectory: true)
    }
    public var profiles: URL { root.appendingPathComponent("connections.json") }
    public func cache(_ id: UUID) -> URL { root.appendingPathComponent("Cache/" + id.uuidString, isDirectory: true) }
    public func log(_ id: UUID) -> URL { root.appendingPathComponent("Logs/" + id.uuidString + ".log") }
    public func session(_ id: UUID) -> URL { root.appendingPathComponent("Sessions/" + id.uuidString + ".json") }
    public func offline(_ id: UUID) -> URL { root.appendingPathComponent("Offline/" + id.uuidString, isDirectory: true) }
    public func legacySession(_ id: UUID) -> URL { root.appendingPathComponent("Sessions/" + id.uuidString + ".legacy.json") }
    public func mount(_ profile: ConnectionProfile) -> URL { mounts.appendingPathComponent(profile.mountFolderName, isDirectory: true) }
    public func prepare() throws {
        for url in [root, mounts, root.appendingPathComponent("Cache"), root.appendingPathComponent("Offline"), root.appendingPathComponent("Logs"), root.appendingPathComponent("Sessions")] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }
}

public struct ProfileStore {
    public let paths: AppPaths
    public init(paths: AppPaths = AppPaths()) { self.paths = paths }
    public func load() throws -> [ConnectionProfile] {
        guard FileManager.default.fileExists(atPath: paths.profiles.path) else { return [] }
        let profiles = try JSONDecoder().decode([ConnectionProfile].self, from: Data(contentsOf: paths.profiles))
        guard Set(profiles.map(\.id)).count == profiles.count else { throw CloudMountError.invalid("连接文件包含重复 ID，已停止载入。") }
        return profiles
    }
    public func save(_ profiles: [ConnectionProfile]) throws {
        try paths.prepare()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try protectedAtomicWrite(encoder.encode(profiles), to: paths.profiles)
    }
}

public func protectedAtomicWrite(_ data: Data, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // .atomic creates the temporary sibling before rename; the containing directory is private.
    try data.write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
}

public struct SecretStore {
    private let service = "com.sigurd.cloudmount.credentials"
    public init() {}
    public func read(_ id: UUID) throws -> ConnectionSecret {
        var query = base(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return ConnectionSecret() }
        guard status == errSecSuccess, let data = result as? Data else { throw keychainError(status) }
        return try JSONDecoder().decode(ConnectionSecret.self, from: data)
    }
    public func save(_ secret: ConnectionSecret, for id: UUID) throws {
        let data = try JSONEncoder().encode(secret)
        let query = base(id)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query; item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw keychainError(added) }
        } else if status != errSecSuccess { throw keychainError(status) }
    }
    public func delete(_ id: UUID) throws {
        let status = SecItemDelete(base(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw keychainError(status) }
    }
    private func base(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id.uuidString]
    }
    private func keychainError(_ status: OSStatus) -> Error {
        CloudMountError.unavailable("钥匙串操作失败：" + ((SecCopyErrorMessageString(status, nil) as String?) ?? String(status)))
    }
}
