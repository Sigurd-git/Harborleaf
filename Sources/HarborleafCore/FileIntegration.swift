import Foundation
import Darwin
import OSLog

/// Public wire data only; session authentication and remote configuration stay private.
public struct TrashItem: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let originalPath: String
    public let trashedPath: String
    public let deletedAt: String
    public let size: Int64
    public let isDirectory: Bool
}

public enum FileIntegrationError: String, Error, LocalizedError, Sendable {
    case invalidRequest, invalidPath, invalidSession, unavailable, collision, invalidResponse, readOnly, needsNetwork, busy, forbidden, rejected
    case evictPinned, evictPinnedChildren, evictPending, evictConflict, evictInUse, evictProtected, evictFailed, notFound
    public var errorDescription: String? {
        switch self {
        case .invalidRequest: return L("请求格式或操作无效。")
        case .invalidPath: return L("只能操作 Harborleaf 文件夹里面的项目，而且不能删除整个连接的文件夹。")
        case .invalidSession: return L("没能确认这个连接的状态。请在 Harborleaf 里断开后重新连接。")
        case .unavailable: return L("这个连接现在没有连上。请在 Harborleaf 里点“连接”。")
        case .collision: return L("操作未完成：目标已存在或服务拒绝操作。恢复不会覆盖已有文件。")
        case .needsNetwork: return L("该目录尚未完整枚举，需要联网确认内容后才能执行操作。")
        case .busy: return L("项目正在使用或同步，请稍后重试。")
        case .evictPinned: return L("所选项目已设为“断网也能用”，也可能继承了上级文件夹的设置。对所选项目使用“不再保留在这台 Mac”，然后再腾出空间。")
        case .evictPinnedChildren: return L("文件夹里剩下的本机副本已单独设为“断网也能用”。对需要释放的子项选择“不再保留在这台 Mac”，再腾出空间。")
        case .evictPending: return L("文件还有待上传的修改。等上传完成后再腾出空间。")
        case .evictConflict: return L("文件有待处理的冲突。请在连接详情中选择要保留的版本，然后再腾出空间。")
        case .evictInUse: return L("本机副本正在使用或受恢复操作保护。请先关闭打开的文件，或等当前操作完成后再试。")
        case .evictProtected: return L("剩余本机副本受离线保留、待上传修改、冲突或占用保护。可分别选择子项查看原因。")
        case .evictFailed: return L("读取或释放本机缓存时出错。请重新查看所选文件的状态后再试。")
        case .notFound: return L("所选项目已移动或已删除。请刷新文件夹后重新选择。")
        case .forbidden: return L("文件服务拒绝该操作，项目已保留。")
        case .rejected: return L("文件服务未接受操作，项目已保留。")
        case .invalidResponse: return L("本机文件服务返回了无效数据。")
        case .readOnly: return L("此连接为只读，不能删除或恢复文件。")
        }
    }
}

public struct CacheEvictionResult: Codable, Sendable {
    public let released: Int
    public let releasedBytes: Int64
    public let pinned: Int
    public let pending: Int
    public let conflicts: Int
    public let inUse: Int
}

public struct IntegrationRequest: Decodable, Sendable {
    public let request: String
    public let mountID: UUID?
    public let path: String?
    public let paths: [String]?
    public let action: String?
    public let operationID: UUID?
    public let trashID: UUID?
    public let offset: UInt64?
    public let length: Int?

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 65_536,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["request", "mountID", "path", "paths", "action", "operationID", "trashID", "offset", "length"]) else {
            throw FileIntegrationError.invalidRequest
        }
        do { return try JSONDecoder().decode(Self.self, from: data) }
        catch { throw FileIntegrationError.invalidRequest }
    }

    func validate() throws {
        guard ["list", "status", "action", "read", "trash-list", "restore"].contains(request) else { throw FileIntegrationError.invalidRequest }
        if request != "list", mountID == nil { throw FileIntegrationError.invalidRequest }
        if let path { try FilePathSafety.validate(path) }
        if let paths {
            guard request == "status", !paths.isEmpty, paths.count <= 256 else { throw FileIntegrationError.invalidRequest }
            for path in paths { try FilePathSafety.validate(path) }
        }
        if request == "action" {
            guard let action, ["pin", "unpin", "evict", "sync", "delete"].contains(action), path != nil else { throw FileIntegrationError.invalidRequest }
            if action == "delete", path?.isEmpty != false { throw FileIntegrationError.invalidPath }
        } else if action != nil { throw FileIntegrationError.invalidRequest }
        if request == "read" {
            guard path?.isEmpty == false, (1...1_048_576).contains(length ?? 65_536),
                  (offset ?? 0) <= UInt64(Int64.max) else { throw FileIntegrationError.invalidRequest }
        } else if offset != nil || length != nil { throw FileIntegrationError.invalidRequest }
        if request == "restore" {
            guard operationID != nil || trashID != nil, operationID == nil || trashID == nil, path == nil else { throw FileIntegrationError.invalidRequest }
        } else if request == "action" && action == "delete" {
            guard trashID == nil else { throw FileIntegrationError.invalidRequest }
        } else if operationID != nil || trashID != nil { throw FileIntegrationError.invalidRequest }
        if ["status", "trash-list"].contains(request), path != nil { throw FileIntegrationError.invalidRequest }
        if request == "list", mountID == nil, path != nil { throw FileIntegrationError.invalidRequest }
    }
}

public struct IntegrationMount: Encodable, Sendable {
    public let mountID: UUID
    public let root: String
    public let readOnly: Bool
    public let state: String
}

public struct IntegrationFile: Encodable, Sendable {
    public let path: String
    public let size: Int64
    public let isDirectory: Bool
    public let state: String
}

public struct IntegrationStatus: Encodable, Sendable {
    public let mountID: UUID
    public let root: String
    public let online: Bool
    public let paused: Bool
    public let initialized: Bool
    public let identityBlocked: Bool
    public let readOnly: Bool
    public let queued: Int
    public let uploading: Int
    public let errors: Int
    public let conflicts: Int
    public let bytesUsed: Int64
    /// Mount-relative, allow-listed states for file-manager plugins. Reading
    /// these never enumerates NFS directories or downloads remote contents.
    public let badges: [String: String]
    /// Complete local file bytes, independent of pin and synchronization state.
    public let cached: [String: Bool]?
}

/// This actor performs filesystem work away from MainActor. Its public API never
/// returns journals, authentication headers, server diagnostics, or credentials.
public actor FileIntegration {
    private let paths: AppPaths
    public init(paths: AppPaths = AppPaths()) { self.paths = paths }

    private func session(_ id: UUID) throws -> OfflineEngineSession {
        let record = try FileSessionReader(paths: paths).read(id)
        var info = proc_bsdinfo()
        guard record.owned,
              proc_pidinfo(record.pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size,
              info.pbi_uid == getuid(), record.everMounted,
              LegacyMountEngine.mounted(record.mountPath, exportName: record.exportName) else { throw FileIntegrationError.unavailable }
        return record
    }

    public func trashList(_ id: UUID) async throws -> [TrashItem] {
        let record = try session(id)
        do { return try await record.control.trashList() }
        catch let error as FileIntegrationError { throw error }
        catch { throw FileIntegrationError.unavailable }
    }

    public func delete(_ id: UUID, path: String, operationID: UUID) async throws {
        try await performAction(id, action: "delete", path: path, operationID: operationID)
    }

    public func restore(_ id: UUID, operationID: UUID) async throws {
        let record = try session(id)
        guard !record.readOnly else { throw FileIntegrationError.readOnly }
        let items: [TrashItem]
        do { items = try await record.control.trashList() }
        catch let error as FileIntegrationError { throw error }
        catch { throw FileIntegrationError.unavailable }
        if let item = items.first(where: { UUID(uuidString: $0.id) == operationID }) {
            try FilePathSafety.check(item.originalPath, root: URL(fileURLWithPath: record.mountPath, isDirectory: true), allowMissing: true)
        }
        do { try await record.control.action(.init(action: "restore", operationID: operationID.uuidString)) }
        catch let error as FileIntegrationError { throw error }
        catch { throw FileIntegrationError.unavailable }
    }

    @discardableResult
    public func performAction(_ id: UUID, action: String, path: String, operationID: UUID? = nil) async throws -> CacheEvictionResult? {
        guard ["pin", "unpin", "evict", "sync", "delete"].contains(action) else { throw FileIntegrationError.invalidRequest }
        guard operationID == nil || action == "delete" else { throw FileIntegrationError.invalidRequest }
        try FilePathSafety.validate(path)
        if action == "delete", path.isEmpty { throw FileIntegrationError.invalidPath }
        let record = try session(id)
        if action == "delete", record.readOnly { throw FileIntegrationError.readOnly }
        let root = URL(fileURLWithPath: record.mountPath, isDirectory: true)
        // Control-plane deletion bypasses the NFS client's own unlink, so its
        // cached directory can still point to the deleted file handle. Refresh
        // only this parent, keeping the fast cache policy for ordinary I/O.
        let directory = action == "delete" ? try MountDirectoryRefresh(path: path, root: root, exportName: record.exportName) : nil
        defer { directory?.close() }
        try directory?.refresh()
        // A committed delete may have removed the path before the response was
        // received. The store checks the durable operation ID before lookup.
        try FilePathSafety.check(path, root: root, allowMissing: action == "delete")
        let id = action == "delete" ? (operationID ?? UUID()) : nil
        let eviction: CacheEvictionResult?
        do { eviction = try await record.control.action(.init(action: action, path: path, operationID: id?.uuidString)) }
        catch {
            // A lost HTTP response may follow a committed local deletion.
            try? directory?.refresh()
            throw (error as? FileIntegrationError) ?? .unavailable
        }
        // The durable service acknowledgment is authoritative. A concurrent
        // unmount/cache-refresh failure must not report an accepted delete as
        // rejected (or cause a fresh delete ID to be used on a replacement).
        do { try directory?.refresh() }
        catch { Logger(subsystem: "com.sigurd.harborleaf", category: "FileIntegration").warning("Accepted deletion; NFS parent cache refresh unavailable") }
        return eviction
    }

    public func handle(_ input: Data) async -> Data {
        do {
            let request = try IntegrationRequest.decode(input)
            try request.validate()
            return try await execute(request)
        } catch { return Self.failure(error) }
    }

    public nonisolated static func failure(_ error: Error) -> Data {
        let safe = (error as? FileIntegrationError) ?? .unavailable
        return (try? JSONEncoder().encode(Failure(ok: false, error: .init(code: safe.rawValue, message: safe.errorDescription ?? L("操作失败。"))))) ?? Data("{\"ok\":false}".utf8)
    }

    private func execute(_ request: IntegrationRequest) async throws -> Data {
        if request.request == "list", request.mountID == nil {
            let reader = FileSessionReader(paths: paths)
            var mounts: [IntegrationMount] = []
            for id in try reader.ids() {
                guard let record = try? session(id), (try? await record.control.summaryStatus()) != nil else { continue }
                mounts.append(.init(mountID: id, root: record.mountPath, readOnly: record.readOnly, state: "mounted"))
            }
            return try result(mounts)
        }
        guard let id = request.mountID else { throw FileIntegrationError.invalidRequest }
        switch request.request {
        case "trash-list": return try result(TrashList(items: try await trashList(id)))
        case "restore":
            guard let operationID = request.operationID ?? request.trashID else { throw FileIntegrationError.invalidRequest }
            try await restore(id, operationID: operationID)
            return try result(Acknowledgement())
        case "action":
            guard let action = request.action, let path = request.path else { throw FileIntegrationError.invalidRequest }
            let operationID = action == "delete" ? (request.operationID ?? UUID()) : nil
            let eviction = try await performAction(id, action: action, path: path, operationID: operationID)
            return try result(Acknowledgement(operationID: operationID, eviction: eviction))
        default: break
        }
        let record = try session(id)
        let status: OfflineStatus
        do {
            status = try await (request.request == "read" ? record.control.summaryStatus() : record.control.status())
        } catch { throw FileIntegrationError.unavailable }
        let root = URL(fileURLWithPath: record.mountPath, isDirectory: true)
        if request.request == "status" {
            return try result(IntegrationStatus(mountID: id, root: record.mountPath, online: status.online, paused: status.paused,
                initialized: status.initialized, identityBlocked: status.identityBlocked, readOnly: record.readOnly,
                queued: status.queued, uploading: status.uploading, errors: status.errors, conflicts: status.conflicts,
                bytesUsed: status.bytesUsed, badges: Self.integrationBadges(status.badges ?? [:], paths: request.paths),
                cached: status.cached.map { Self.integrationCached($0, paths: request.paths) }))
        }
        let path = request.path ?? ""
        try FilePathSafety.check(path, root: root)
        if request.request == "read" {
            let descriptor = try FilePathSafety.open(path, root: root)
            defer { close(descriptor) }
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { throw FileIntegrationError.invalidPath }
            let offset = request.offset ?? 0
            var bytes = [UInt8](repeating: 0, count: request.length ?? 65_536)
            let count = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, off_t(offset)) }
            guard count >= 0 else { throw FileIntegrationError.unavailable }
            let data = Data(bytes.prefix(count))
            return try result(ReadResult(path: path, offset: offset, bytesRead: count,
                size: metadata.st_size, eof: offset + UInt64(count) >= UInt64(max(0, metadata.st_size)), dataBase64: data.base64EncodedString()))
        }
        guard request.request == "list" else { throw FileIntegrationError.invalidRequest }
        let descriptor = try FilePathSafety.open(path, root: root)
        defer { close(descriptor) }
        let entries = try FilePathSafety.entries(descriptor)
        var files: [IntegrationFile] = []
        for name in entries {
            let relative = path.isEmpty ? name : path + "/" + name
            try FilePathSafety.validate(relative)
            var metadata = stat()
            if fstatat(descriptor, name, &metadata, AT_SYMLINK_NOFOLLOW) != 0 {
                // NFS may retain a readdir entry after a committed delete.
                // A vanished child must not make the whole directory fail.
                if errno == ENOENT || errno == ESTALE { continue }
                throw FileIntegrationError.unavailable
            }
            guard metadata.st_mode & S_IFMT != S_IFLNK else { throw FileIntegrationError.invalidPath }
            let badge = status.badges?[relative] ?? "unknown"
            let allowed = ["ready", "downloading", "pending", "synced", "cached", "online", "offline", "pinned", "pinning", "queued", "uploading", "conflict", "error", "dirty", "unknown"]
            files.append(.init(path: relative, size: metadata.st_size, isDirectory: metadata.st_mode & S_IFMT == S_IFDIR,
                               state: allowed.contains(badge) ? badge : "unknown"))
        }
        return try result(DirectoryResult(mountID: id, root: record.mountPath, path: path, items: files))
    }

    static func integrationCached(_ cached: [String: Bool], paths: [String]? = nil) -> [String: Bool] {
        var result: [String: Bool] = [:]
        for path in paths ?? Array(cached.keys) {
            if !path.isEmpty, let complete = cached[path], (try? FilePathSafety.validate(path)) != nil {
                result[path] = complete
            }
        }
        return result
    }

    static func integrationBadges(_ badges: [String: String], paths: [String]? = nil) -> [String: String] {
        let allowed: Set<String> = ["ready", "downloading", "online", "pending", "conflict", "error"]
        var result: [String: String] = [:]
        for path in paths ?? Array(badges.keys) {
            if let state = badges[path], allowed.contains(state), (try? FilePathSafety.validate(path)) != nil {
                result[path] = state
            }
        }
        return result
    }

    private func result<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder().encode(Success(ok: true, result: value)) }
    private struct Success<T: Encodable>: Encodable { let ok: Bool; let result: T }
    private struct Failure: Encodable {
        let ok: Bool; let error: Detail
        struct Detail: Encodable { let code: String; let message: String }
    }
    private struct Acknowledgement: Encodable { let accepted = true; var operationID: UUID? = nil; var eviction: CacheEvictionResult? = nil }
    private struct TrashList: Encodable { let items: [TrashItem] }
    private struct DirectoryResult: Encodable { let mountID: UUID; let root: String; let path: String; let items: [IntegrationFile] }
    private struct ReadResult: Encodable { let path: String; let offset: UInt64; let bytesRead: Int; let size: Int64; let eof: Bool; let dataBase64: String }
}

/// Directory descriptors keep journal reads from following substituted symlinks.
struct FileSessionReader {
    let paths: AppPaths
    private func directory() throws -> Int32 {
        let root = Darwin.open(paths.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw FileIntegrationError.invalidSession }
        defer { close(root) }
        try verify(root, directory: true)
        let sessions = openat(root, "Sessions", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard sessions >= 0 else { throw FileIntegrationError.invalidSession }
        do { try verify(sessions, directory: true); return sessions }
        catch { close(sessions); throw error }
    }
    private func verify(_ descriptor: Int32, directory: Bool) throws {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_uid == getuid(), metadata.st_mode & 0o077 == 0,
              metadata.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || (metadata.st_nlink == 1 && metadata.st_size > 0 && metadata.st_size <= 65_536) else { throw FileIntegrationError.invalidSession }
    }
    func ids() throws -> [UUID] {
        // Absence is normal before the first mount. Never create directories.
        if !FileManager.default.fileExists(atPath: paths.root.path) { return [] }
        let descriptor = try directory(); defer { close(descriptor) }
        guard let stream = fdopendir(dup(descriptor)) else { throw FileIntegrationError.invalidSession }
        defer { closedir(stream) }
        var ids: [UUID] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))), name == id.uuidString + ".json" { ids.append(id) }
        }
        return ids.sorted { $0.uuidString < $1.uuidString }
    }
    func read(_ id: UUID) throws -> OfflineEngineSession {
        let directory = try directory(); defer { close(directory) }
        let descriptor = openat(directory, id.uuidString + ".json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw FileIntegrationError.invalidSession }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try verify(descriptor, directory: false)
        let record: OfflineEngineSession
        do {
            let data = try handle.read(upToCount: 65_537) ?? Data()
            guard data.count <= 65_536 else { throw FileIntegrationError.invalidSession }
            record = try JSONDecoder().decode(OfflineEngineSession.self, from: data)
        } catch { throw FileIntegrationError.invalidSession }
        guard record.engineVersion == 2, record.id == id, record.pid > 0,
              paths.validSessionMountPath(record.mountPath, id: id),
              record.storePath == paths.offline(id).path, record.nfsPort > 0, record.controlPort > 0,
              record.nfsPort != record.controlPort, !record.processBirth.isEmpty,
              record.identity.count == 64, record.exportName.map(NFSExportName.isValid) ?? true else { throw FileIntegrationError.invalidSession }
        do { _ = try record.control.request("status") } catch { throw FileIntegrationError.invalidSession }
        return record
    }
}

/// Refuse all symlinks for CLI file operations, using openat for each component.
/// The Go store repeats path validation before committing any action.
/// This applies only to the verified Harborleaf NFS export. Store.Chmod is a
/// no-op stat: an unchanged-mode SETATTR gets current WCC attributes into the
/// kernel without changing permissions, timestamps, or the remote queue.
/// readdir/fsync alone can reuse a warm directory cache and leave stale handles.
private struct MountDirectoryRefresh {
    let descriptor: Int32
    let mode: mode_t

    init(path: String, root: URL, exportName: String?) throws {
        let parent = path.split(separator: "/").dropLast().joined(separator: "/")
        let opened = try FilePathSafety.open(parent, root: root, allowMissing: true)
        // Retrying a committed subtree deletion can find the parent gone too.
        guard opened >= 0 else { descriptor = -1; mode = 0; return }
        var attributes = stat()
        var filesystem = statfs()
        guard fstat(opened, &attributes) == 0 else {
            Darwin.close(opened); throw FileIntegrationError.invalidPath
        }
        // A former directory can now be a regular file. The old child path
        // cannot exist, but its durable delete receipt must remain retryable.
        if attributes.st_mode & S_IFMT == S_IFREG {
            Darwin.close(opened); descriptor = -1; mode = 0; return
        }
        guard attributes.st_mode & S_IFMT == S_IFDIR, fstatfs(opened, &filesystem) == 0 else {
            Darwin.close(opened); throw FileIntegrationError.invalidPath
        }
        func string<T>(_ value: inout T) -> String {
            withUnsafePointer(to: &value) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) }
            }
        }
        guard string(&filesystem.f_fstypename) == "nfs",
              string(&filesystem.f_mntonname) == root.path,
              string(&filesystem.f_mntfromname) == NFSExportName.source(exportName) else {
            Darwin.close(opened); throw FileIntegrationError.invalidSession
        }
        descriptor = opened
        mode = attributes.st_mode & 0o7777
    }

    func refresh() throws {
        if descriptor >= 0, fchmod(descriptor, mode) != 0 { throw FileIntegrationError.unavailable }
    }
    func close() { if descriptor >= 0 { Darwin.close(descriptor) } }
}

public enum FilePathSafety {
    static func entries(_ descriptor: Int32) throws -> [String] {
        let duplicate = dup(descriptor)
        guard duplicate >= 0 else { throw FileIntegrationError.unavailable }
        guard let stream = fdopendir(duplicate) else { close(duplicate); throw FileIntegrationError.invalidPath }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw FileIntegrationError.unavailable }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            names.append(name)
            guard names.count <= 10_000 else { throw FileIntegrationError.invalidResponse }
        }
        return names.sorted()
    }
    public static func validate(_ path: String) throws {
        guard path.utf8.count <= 4096 else { throw FileIntegrationError.invalidPath }
        do { try OfflineControl.validatePath(path) } catch { throw FileIntegrationError.invalidPath }
    }
    public static func relativePath(_ fullPath: String, root: String) throws -> String {
        guard fullPath == root || fullPath.hasPrefix(root + "/") else { throw FileIntegrationError.invalidPath }
        let relative = fullPath == root ? "" : String(fullPath.dropFirst(root.count + 1))
        try validate(relative)
        return relative
    }
    static func check(_ path: String, root: URL, allowMissing: Bool = false) throws {
        let descriptor = try open(path, root: root, allowMissing: allowMissing)
        if descriptor >= 0 { close(descriptor) }
    }
    static func open(_ path: String, root: URL, allowMissing: Bool = false) throws -> Int32 {
        try validate(path)
        var descriptor = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw FileIntegrationError.invalidPath }
        let components = path.split(separator: "/").map(String.init)
        for (index, component) in components.enumerated() {
            let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (index < components.count - 1 ? O_DIRECTORY : 0)
            let next = openat(descriptor, component, flags)
            let failure = errno
            var attributes = stat()
            // ENOTDIR also means a former parent was replaced by a file. Do not
            // treat a symlink rejected by O_NOFOLLOW/O_DIRECTORY as missing.
            let replacedParent = next < 0 && allowMissing && failure == ENOTDIR &&
                fstatat(descriptor, component, &attributes, AT_SYMLINK_NOFOLLOW) == 0 && attributes.st_mode & S_IFMT == S_IFREG
            close(descriptor)
            if next < 0 {
                if allowMissing && (failure == ENOENT || replacedParent) { return -1 }
                throw FileIntegrationError.invalidPath
            }
            descriptor = next
        }
        return descriptor
    }
}
