import Foundation
import Security
import Darwin

public struct AppPaths: Sendable {
    public let root: URL
    public let mounts: URL
    public init(root: URL? = nil, mounts: URL? = nil) {
        self.root = root ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Harborleaf", isDirectory: true)
        self.mounts = mounts ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Harborleaf", isDirectory: true)
    }
    public var profiles: URL { root.appendingPathComponent("connections.json", isDirectory: false) }
    public func cache(_ id: UUID) -> URL { root.appendingPathComponent("Cache/" + id.uuidString, isDirectory: true) }
    public func log(_ id: UUID) -> URL { root.appendingPathComponent("Logs/" + id.uuidString + ".log", isDirectory: false) }
    public func session(_ id: UUID) -> URL { root.appendingPathComponent("Sessions/" + id.uuidString + ".json", isDirectory: false) }
    public func offline(_ id: UUID) -> URL { root.appendingPathComponent("Offline/" + id.uuidString, isDirectory: true) }
    public func legacySession(_ id: UUID) -> URL { root.appendingPathComponent("Sessions/" + id.uuidString + ".legacy.json", isDirectory: false) }
    public func connectionCacheLocations(_ id: UUID) -> [URL] { [offline(id), cache(id)] }

    func requireDetached(_ profile: ConnectionProfile) throws {
        var info = stat()
        let journal = session(profile.id)
        try MountPathSafety.checkAncestors(journal, includeLeaf: false)
        guard lstat(journal.path, &info) != 0, errno == ENOENT,
              !LegacyMountEngine.hasMountConflict(mount(profile).path) else {
            throw HarborleafError.pending(L("这个连接还连着，或者还没有完全断开。请先点“断开连接”再删除。"))
        }
    }

    /// Only called after the profile is removed. Return any paths that could
    /// not be moved so the UI can report the partial cleanup accurately.
    public func trashConnectionCache(_ profile: ConnectionProfile) -> [String] {
        trashConnectionCache(profile) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    }

    func trashConnectionCache(_ profile: ConnectionProfile, moveToTrash: (URL) throws -> Void) -> [String] {
        do {
            try requireDetached(profile)
            guard try !ProfileStore(paths: self).load().contains(where: { $0.id == profile.id }) else {
                throw HarborleafError.pending(L("这个连接还在列表里，所以没有移走它已下载的文件。"))
            }
        } catch { return [error.localizedDescription] }
        return connectionCacheLocations(profile.id).compactMap { url in
            do {
                guard !LegacyMountEngine.hasMountConflict(url.path) else {
                    throw HarborleafError.pending(L("这个文件夹里还有连着的连接。"))
                }
                try MountPathSafety.checkAncestors(url, includeLeaf: true)
                var info = stat()
                if lstat(url.path, &info) == 0 {
                    try moveToTrash(url)
                } else if errno != ENOENT {
                    throw HarborleafError.unavailable(L("没能检查已下载文件所在的文件夹。"))
                }
                return nil
            } catch { return "\(url.path)\n\(error.localizedDescription)" }
        }
    }
    public func mount(_ profile: ConnectionProfile) -> URL {
        if let path = profile.localMountPath, !path.isEmpty { return MountPathSafety.localURL(expandedPath(path)) }
        return mounts.appendingPathComponent(profile.mountFolderName, isDirectory: true)
    }

    /// Old direct-child journals remain valid after a display-name change. A
    /// custom root must additionally match the saved profile with this UUID.
    func validSessionMountPath(_ path: String, id: UUID) -> Bool {
        do {
            try MountPathSafety.validateSyntax(path)
            let url = URL(fileURLWithPath: path, isDirectory: true)
            try MountPathSafety.validateLocation(url, paths: self)
            try MountPathSafety.checkAncestors(url, includeLeaf: !LegacyMountEngine.anyMount(path))
            if MountPathSafety.localURL(url.deletingLastPathComponent().path).path == MountPathSafety.localURL(mounts.path).path { return true }
            guard let profile = try ProfileStore(paths: self).load().first(where: { $0.id == id }),
                  let custom = profile.localMountPath, !custom.isEmpty else { return false }
            try MountPathSafety.validateSyntax(expandedPath(custom))
            return MountPathSafety.localURL(mount(profile).path).path == MountPathSafety.localURL(path).path
        } catch { return false }
    }

    /// Check before launching a service, and again immediately before mount.
    /// Mounted NFS roots are never enumerated (a dead server can block stat).
    func prepareMountDirectory(_ path: String, id: UUID) throws {
        try MountPathSafety.validateSyntax(path)
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try MountPathSafety.validateLocation(url, paths: self)
        try checkMountReservations(path, excluding: id)
        guard !LegacyMountEngine.hasMountConflict(path) else { throw HarborleafError.pending(L("Finder 里的这个位置已经被别的磁盘占用了，请在高级选项里换一个位置。")) }
        try MountPathSafety.checkAncestors(url, includeLeaf: true)
        let parent = url.deletingLastPathComponent()
        var metadata = stat()
        guard lstat(parent.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else {
            throw HarborleafError.invalid(L("你选的位置的上一级文件夹不存在，请先把它建好。"))
        }
        if lstat(path, &metadata) == 0 {
            guard metadata.st_mode & S_IFMT == S_IFDIR,
                  try FileManager.default.contentsOfDirectory(atPath: path).isEmpty else {
                throw HarborleafError.invalid(L("Finder 中的位置必须是一个空文件夹，不能是文件，也不能是里面已经有东西的文件夹。"))
            }
        } else {
            guard errno == ENOENT else { throw HarborleafError.invalid(L("没能检查你选的 Finder 中的位置。")) }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
    }

    func checkMountReservations(_ path: String, excluding id: UUID) throws {
        let directory = root.appendingPathComponent("Sessions", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        struct Reservation: Decodable { let id: UUID; let mountPath: String }
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
            guard file.pathExtension == "json", let otherID = UUID(uuidString: file.deletingPathExtension().lastPathComponent), otherID != id else { continue }
            let record = try JSONDecoder().decode(Reservation.self, from: Data(contentsOf: file))
            guard record.id == otherID else { throw HarborleafError.pending(L("其他连接的会话 ID 无法校验，请先处理原记录。")) }
            try MountPathSafety.validateSyntax(record.mountPath)
            guard !MountPathSafety.isSameOrDescendant(path, of: record.mountPath),
                  !MountPathSafety.isSameOrDescendant(record.mountPath, of: path) else {
                throw HarborleafError.pending(L("另一个连接还在用这个位置。请先断开那个连接，或者换一个位置。"))
            }
        }
    }

    func sessionMountPath(_ id: UUID) throws -> String? {
        guard FileManager.default.fileExists(atPath: session(id).path) else { return nil }
        struct Location: Decodable { let id: UUID; let mountPath: String }
        let record = try JSONDecoder().decode(Location.self, from: Data(contentsOf: session(id)))
        guard record.id == id, validSessionMountPath(record.mountPath, id: id) else {
            throw HarborleafError.pending(L("连接会话的挂载位置无法校验，请先处理原记录。"))
        }
        return record.mountPath
    }
    public func prepare() throws {
        for url in [root, mounts, root.appendingPathComponent("Cache", isDirectory: true), root.appendingPathComponent("Offline", isDirectory: true), root.appendingPathComponent("Logs", isDirectory: true), root.appendingPathComponent("Sessions", isDirectory: true)] {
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
        var profiles = try JSONDecoder().decode([ConnectionProfile].self, from: Data(contentsOf: paths.profiles))
        guard Set(profiles.map(\.id)).count == profiles.count else { throw HarborleafError.invalid(L("连接文件包含重复 ID，已停止载入。")) }
        // Both keys absent identifies the old schema. Freeze its former path
        // in memory; no disk write or mount movement occurs during load.
        struct LegacyLocation: Decodable { let id: UUID; let mountPath: String }
        for index in profiles.indices where profiles[index].mountName == nil && profiles[index].localMountPath == nil {
            profiles[index].localMountPath = paths.mounts.appendingPathComponent(profiles[index].legacyMountFolderName, isDirectory: true).path
            if let data = try? Data(contentsOf: paths.session(profiles[index].id)),
               let record = try? JSONDecoder().decode(LegacyLocation.self, from: data), record.id == profiles[index].id,
               (try? MountPathSafety.validateSyntax(record.mountPath)) != nil,
               MountPathSafety.localURL(URL(fileURLWithPath: record.mountPath, isDirectory: true).deletingLastPathComponent().path).path == MountPathSafety.localURL(paths.mounts.path).path {
                profiles[index].localMountPath = record.mountPath
            }
            profiles[index].mountName = NFSExportName.make(profiles[index].name)
        }
        return profiles
    }
    public func save(_ profiles: [ConnectionProfile]) throws {
        let previous = try load()
        for profile in profiles {
            if let old = previous.first(where: { $0.id == profile.id }),
               old.mountFolderName != profile.mountFolderName || old.localMountPath != profile.localMountPath,
               FileManager.default.fileExists(atPath: paths.session(profile.id).path) {
                throw HarborleafError.pending(L("请先点“断开连接”，再修改 Finder 中的名称或位置。"))
            }
        }
        try validateMounts(profiles)
        try paths.prepare()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try protectedAtomicWrite(encoder.encode(profiles), to: paths.profiles)
    }

    /// Removing a detached connection never reads its cache or contacts the server.
    public func removeDetached(_ profile: ConnectionProfile, deleteCredentials: () throws -> Void,
                               restoreCredentials: () throws -> Void) throws -> [ConnectionProfile] {
        try paths.requireDetached(profile)
        let previous = try load()
        guard previous.first(where: { $0.id == profile.id }) == profile else {
            throw HarborleafError.invalid(L("连接已变化，请重新执行删除。"))
        }
        let updated = previous.filter { $0.id != profile.id }
        try validateMounts(updated)
        try deleteCredentials()
        do { try save(updated) }
        catch {
            var messages = [error.localizedDescription]
            do { try save(previous) }
            catch { messages.append(L("连接文件回滚失败：\(error.localizedDescription)")) }
            do { try restoreCredentials() }
            catch { messages.append(L("凭据回滚失败：\(error.localizedDescription)")) }
            throw HarborleafError.unavailable(messages.joined(separator: "\n"))
        }
        return updated
    }

    public func validateMounts(_ profiles: [ConnectionProfile]) throws {
        guard Set(profiles.map(\.id)).count == profiles.count else { throw HarborleafError.invalid(L("连接文件包含重复 ID。")) }
        var destinations: [(ConnectionProfile, String)] = []
        for profile in profiles {
            if let name = profile.mountName, !name.isEmpty, !NFSExportName.isValid(name) { throw HarborleafError.invalid(L("Finder 中的名称不能用。请只用文字、数字、空格、下划线和短横线。")) }
            if let custom = profile.localMountPath, !custom.isEmpty { try MountPathSafety.validateSyntax(expandedPath(custom)) }
            let url = try paths.sessionMountPath(profile.id).map { URL(fileURLWithPath: $0, isDirectory: true) } ?? paths.mount(profile)
            try MountPathSafety.validateLocation(url, paths: paths)
            try paths.checkMountReservations(url.path, excluding: profile.id)
            let path = MountPathSafety.comparisonKey(url.path)
            for (other, otherPath) in destinations {
                guard path != otherPath, !path.hasPrefix(otherPath + "/"), !otherPath.hasPrefix(path + "/") else {
                    throw HarborleafError.invalid(L("“\(profile.name)”与“\(other.name)”在 Finder 中的位置相同。请在高级选项里给其中一个换个名称或位置。"))
                }
            }
            destinations.append((profile, path))
        }
        for profile in profiles {
            let url = try paths.sessionMountPath(profile.id).map { URL(fileURLWithPath: $0, isDirectory: true) } ?? paths.mount(profile)
            try MountPathSafety.checkAncestors(url, includeLeaf: !LegacyMountEngine.anyMount(url.path))
        }
    }
}

enum MountPathSafety {
    /// Conservative safety comparisons only. Never resolves links or probes a
    /// filesystem; session ownership still requires the exact kernel path.
    static func comparisonKey(_ path: String) -> String {
        var components: [Substring] = []
        for component in path.split(separator: "/") {
            if component == "." { continue }
            if component == ".." { if !components.isEmpty { components.removeLast() } }
            else { components.append(component) }
        }
        let normalized = ("/" + components.joined(separator: "/")).precomposedStringWithCanonicalMapping.lowercased()
        for alias in ["/var", "/tmp", "/etc"] where normalized == alias || normalized.hasPrefix(alias + "/") {
            return "/private" + normalized
        }
        return normalized
    }

    static func samePath(_ first: String, _ second: String) -> Bool {
        comparisonKey(first) == comparisonKey(second)
    }

    static func isSameOrDescendant(_ path: String, of root: String) -> Bool {
        let child = comparisonKey(path), parent = comparisonKey(root)
        return child == parent || (parent == "/" ? child.hasPrefix("/") : child.hasPrefix(parent + "/"))
    }

    /// Pure inspection plan from one MNT_NOWAIT snapshot. Exclude a mounted
    /// leaf even when the caller requested it, before any URL append or lstat.
    static func ancestorInspectionPaths(_ path: String, includeLeaf: Bool,
                                        mounts: [(path: String, filesystem: String)]) throws -> [String] {
        try validateSyntax(path)
        guard !mounts.contains(where: { $0.filesystem == "nfs" && !samePath(path, $0.path) && isSameOrDescendant(path, of: $0.path) }) else {
            throw HarborleafError.invalid(L("Finder 中的位置不能选在另一个连接的文件夹里面。"))
        }
        let canonical = localURL(path).path
        var components = canonical.split(separator: "/")
        if !includeLeaf || mounts.contains(where: { samePath(path, $0.path) }) { components.removeLast() }
        var current = "", result: [String] = []
        for component in components {
            current += "/" + component
            result.append(current)
        }
        return result
    }

    /// macOS presents these root-owned system aliases as /var, /tmp and /etc
    /// even after Foundation's resolvingSymlinksInPath. Preserve all other
    /// spelling so a user-created symlink is rejected rather than followed.
    static func localURL(_ path: String) -> URL {
        let lowercase = path.lowercased()
        for alias in ["/var", "/tmp", "/etc"] where lowercase == alias || lowercase.hasPrefix(alias + "/") {
            return URL(fileURLWithPath: "/private" + alias + path.dropFirst(alias.count), isDirectory: true)
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func validateSyntax(_ path: String) throws {
        guard path.hasPrefix("/"), path.split(separator: "/").count >= 2, path.utf8.count < Int(MAXPATHLEN),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw HarborleafError.invalid(L("Finder 中的位置要写完整路径（以 / 或 ~/ 开头），不能包含 . 或 .. 这样的片段。"))
        }
    }

    static func validateLocation(_ url: URL, paths: AppPaths) throws {
        try validateSyntax(url.path)
        let canonical = localURL(url.path), target = canonical.path
        let home = localURL(FileManager.default.homeDirectoryForCurrentUser.path).path
        let mountRoot = localURL(paths.mounts.path).path, dataRoot = localURL(paths.root.path).path
        let defaultChild = canonical.deletingLastPathComponent().path == mountRoot
        guard target != mountRoot, target != home, !home.hasPrefix(target + "/"),
              target != dataRoot, (defaultChild || !target.hasPrefix(dataRoot + "/")), !dataRoot.hasPrefix(target + "/") else {
            throw HarborleafError.invalid(L("请选一个专门给它用的文件夹。不能直接用你的个人文件夹、~/Harborleaf 本身，或 Harborleaf 存放数据的文件夹。"))
        }
    }

    static func checkAncestors(_ url: URL, includeLeaf: Bool) throws {
        let paths = try ancestorInspectionPaths(url.path, includeLeaf: includeLeaf, mounts: LegacyMountEngine.mountLocations())
        for path in paths {
            var metadata = stat()
            if lstat(path, &metadata) == 0 {
                guard metadata.st_mode & S_IFMT == S_IFDIR else { throw HarborleafError.invalid(L("Finder 中的位置和它的上级文件夹都必须是真正的文件夹，不能是替身（符号链接）或文件。")) }
            } else {
                guard errno == ENOENT else { throw HarborleafError.invalid(L("没能检查你选的位置的上一级文件夹。")) }
                break
            }
        }
    }
}

public func protectedAtomicWrite(_ data: Data, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // .atomic creates the temporary sibling before rename; the containing directory is private.
    try data.write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
}

public struct SecretStore {
    private let service: String
    public init(service: String = "com.sigurd.harborleaf.credentials") { self.service = service }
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
        HarborleafError.unavailable(L("钥匙串操作失败：") + ((SecCopyErrorMessageString(status, nil) as String?) ?? String(status)))
    }
}
