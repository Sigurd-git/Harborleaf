import Foundation
import CryptoKit
import Darwin

public extension PerformanceMode {
    /// Offline queue budget; legacy rclone retains its existing transfers value.
    var offlineTransfers: Int {
        switch self { case .balanced: return 8; case .throughput: return 16; case .lowMemory: return 2 }
    }

    var offlineTransferDescription: String {
        let maximum = offlineTransfers >= 4 ? min(32, offlineTransfers * 2) : offlineTransfers
        return maximum == offlineTransfers
            ? L("最多 \(maximum) 路传输")
            : L("起始 \(offlineTransfers) 路，自动调整至最多 \(maximum) 路传输")
    }
}

/// No remote configuration or credentials are allowed in the durable journal.
struct OfflineEngineSession: Codable, Equatable, Sendable {
    var engineVersion = 2
    var id: UUID
    var pid: Int32 = 0
    var processBirth = ""
    var nfsPort: UInt16
    var controlPort: UInt16
    var token: String
    var mountPath: String
    var exportName: String? = nil
    var binaryPath: String
    var identity: String
    var storePath: String
    var readOnly: Bool
    var everMounted = false
    var initialized = false
    var migrationPending = false
    var phase: MountPhase = .connecting
    var message = ""
    var startupDiagnosisCode: String? = nil
    var control: OfflineControl { OfflineControl(port: controlPort, token: token, volumeID: id, pid: pid) }
    var owned: Bool { LegacyMountEngine.owned(pid: pid, birth: processBirth, binaryPath: binaryPath) }

    var startupDiagnosis: ConnectionDiagnosis? {
        guard !initialized, !everMounted, let startupDiagnosisCode else { return nil }
        return ConnectionDiagnosis(rawValue: startupDiagnosisCode)
    }
}

struct OfflineServiceConfiguration: Encodable, Sendable {
    let version = 2
    let ignoreFinderMetadata = FinderMetadataPreference.enabled
    let volumeID: UUID
    let identity: String
    let storePath: String
    let mountPath: String
    let token: String
    let readOnly: Bool
    let cacheBytes: Int64
    let minFreeBytes: Int64 = 2 * 1024 * 1024 * 1024
    let directoryTTLSeconds: Int
    let transfers: Int
    let remote: Remote
    var exportName: String? = nil
    /// Bounded per-stream budget; zero keeps the service's previous behavior.
    var readAheadBytes: Int64 = 0
    struct Remote: Encodable, Sendable {
        let kind: String
        let name: String
        let root: String
        let options: [String: String]
        var sshIdentity: [String: String]? = nil
    }
}

/// A display/export alias only. Never changes the virtual root or mount path.
enum NFSExportName {
    private static func allowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber: return true
        default: return " _-".unicodeScalars.contains(scalar)
        }
    }

    static func isValid(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 &&
            name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
            name.unicodeScalars.allSatisfy(allowed)
    }

    static func make(_ name: String) -> String {
        let safe = name.unicodeScalars.map {
            allowed($0) ? String($0) : "_"
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        var result = String(safe.prefix(64))
        while result.utf8.count > 255 { result.removeLast() }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? "Harborleaf" : result
    }

    static func forSession(previous: OfflineEngineSession?, profile: ConnectionProfile, mountPath: String) -> String {
        if let saved = previous?.exportName { return saved }
        // Upgrade an old journal from its original mount name, not a later
        // profile rename. New connections use the current friendly name.
        guard previous != nil else { return profile.mountFolderName }
        let component = URL(fileURLWithPath: mountPath, isDirectory: true).lastPathComponent
        let suffix = "-" + profile.id.uuidString.prefix(6)
        return make(component.hasSuffix(suffix) ? String(component.dropLast(suffix.count)) : component)
    }

    static func source(_ name: String?) -> String { "127.0.0.1:/" + (name ?? "") }

    static func matches(source: String, filesystem: String, exportName: String?) -> Bool {
        guard filesystem == "nfs" else { return false }
        if source == self.source(nil) { return true }
        guard let exportName, isValid(exportName) else { return false }
        return source == self.source(exportName)
    }
}

private final class OfflineRuntime {
    var record: OfflineEngineSession
    var savedRecord: OfflineEngineSession?
    var process: Process?
    var value: MountSnapshot
    init(_ record: OfflineEngineSession, process: Process? = nil) {
        self.record = record; self.process = process
        self.value = MountSnapshot(phase: record.phase, mountPath: record.mountPath, initialized: record.initialized, engineVersion: 2)
    }
}

/// Serializes routing as well as lifecycle changes per volume. The two services
/// never concurrently own a journal, mount, or cache for the same connection.
public actor MountEngine {
    private let binaryURL: URL
    private let offlineBinaryURL: URL?
    private let paths: AppPaths
    private let legacy: LegacyMountEngine
    private let automaticMonitoring: Bool
    private var offline: [UUID: OfflineRuntime] = [:]
    private var failures: [UUID: MountSnapshot] = [:]
    private var legacyMigration: [UUID: String] = [:]
    private var legacyIDs: Set<UUID> = []
    private var invalidJournals: Set<UUID> = []
    private var detachedIDs: Set<UUID> = []
    private var busy: Set<UUID> = []
    private var observing: Set<UUID> = []
    private var disconnects: [UUID: Task<Void, Error>] = [:]
    private var monitor: Task<Void, Never>?

    public init(binaryURL: URL, offlineBinaryURL: URL? = nil, paths: AppPaths = AppPaths(), automaticMonitoring: Bool = true) {
        self.binaryURL = binaryURL; self.offlineBinaryURL = offlineBinaryURL; self.paths = paths
        self.automaticMonitoring = automaticMonitoring
        // All ejects go through the wrapper so routing and migration metadata
        // are updated even when only the legacy binary is available.
        self.legacy = LegacyMountEngine(binaryURL: binaryURL, paths: paths, automaticMonitoring: false)
    }
    deinit { monitor?.cancel() }

    public func activeIDs() -> [UUID] {
        Array(legacyIDs.union(offline.keys).union(invalidJournals)).sorted { $0.uuidString < $1.uuidString }
    }
    public func hasSession(_ id: UUID) -> Bool { offline[id] != nil || invalidJournals.contains(id) || legacyIDs.contains(id) }
    public func canReconnect(_ id: UUID) -> Bool {
        guard !busy.contains(id), disconnects[id] == nil, !invalidJournals.contains(id), !detachedIDs.contains(id) else { return false }
        if let runtime = offline[id] { return offlineBinaryURL != nil && !runtime.record.owned }
        do {
            if try sessionVersion(id) == 2 {
                guard offlineBinaryURL != nil else { return false }
                let record = try readOffline(id); try validate(record, id: id)
                return !record.owned
            }
            guard let record = try readLegacy(id) else { return true }
            try validateLegacy(record, id: id)
            return !LegacyMountEngine.owned(record)
        } catch { return false }
    }

    public func connect(_ profile: ConnectionProfile, secret: ConnectionSecret) async throws {
        try profile.validate()
        try ProfileStore(paths: paths).validateMounts(try ProfileStore(paths: paths).load().filter { $0.id != profile.id } + [profile])
        guard disconnects[profile.id] == nil, busy.insert(profile.id).inserted else { throw HarborleafError.pending(L("该连接正在处理。")) }
        defer { busy.remove(profile.id); startMonitor() }
        try await waitForObservation(profile.id)
        guard !invalidJournals.contains(profile.id) else { throw HarborleafError.engine(L("会话无法校验，请先处理原记录。")) }
        detachedIDs.remove(profile.id)
        failures.removeValue(forKey: profile.id)
        guard profile.engineVersion == nil || [1, 2].contains(profile.engineVersion!) else { throw HarborleafError.invalid(L("连接引擎版本无效。")) }
        let version = try sessionVersion(profile.id)
        if version == 2 {
            guard offlineBinaryURL != nil else { throw HarborleafError.unavailable(L("此连接需要离线服务程序，不能交给旧引擎。")) }
            if profile.engineVersion == 1 {
                let failed = try readOffline(profile.id); try validate(failed, id: profile.id)
                guard !failed.owned, !failed.initialized, !failed.everMounted, !LegacyMountEngine.anyMount(failed.mountPath),
                      let backup = try readLegacyBackup(profile.id) else {
                    throw HarborleafError.pending(L("只有已退出、尚未初始化且从未挂载的离线服务可以回退旧引擎。"))
                }
                // Explicit fallback preserves the entire Go store, including a
                // baseline committed immediately before a pre-status crash.
                try protectedAtomicWrite(JSONEncoder().encode(backup), to: paths.session(profile.id))
                offline.removeValue(forKey: profile.id)
                legacyMigration[profile.id] = L("离线基线尚未确认；已选择旧引擎回退，旧缓存和离线存储均保留，迁移尚未完成。")
                try await connectLegacy(profile, secret: secret)
                return
            }
            try await connectOffline(profile, secret: secret)
            return
        }
        let legacySession = try readLegacy(profile.id)
        if let legacySession { try validateLegacy(legacySession, id: profile.id) }
        let cache = paths.cache(profile.id)
        let dirty = try await Task.detached { try CacheInspector.hasPendingWrites(in: cache) }.value
        if offlineBinaryURL == nil || profile.engineVersion == 1 || dirty ||
            legacySession.map({ LegacyMountEngine.owned($0) || LegacyMountEngine.anyMount($0.mountPath) || !$0.jobs.isEmpty }) == true {
            if offlineBinaryURL != nil {
                legacyMigration[profile.id] = L("旧服务或缓存仍在使用；请安全断开并排空写回后再迁移到离线引擎。")
            }
            try await connectLegacy(profile, secret: secret)
            return
        }
        if let legacySession {
            // Keep the old journal for an uninitialized-service fallback and keep
            // its mount path even when the display name was subsequently changed.
            guard legacySession.id == profile.id, LegacyMountEngine.compatibleBinary(legacySession.binaryPath, with: binaryURL),
                  paths.validSessionMountPath(legacySession.mountPath, id: profile.id) else { throw HarborleafError.engine(L("旧会话身份或路径无效，拒绝迁移。")) }
            try protectedAtomicWrite(Data(contentsOf: paths.session(profile.id)), to: paths.legacySession(profile.id))
        }
        try await legacy.releaseForMigration(profile.id)
        legacyIDs = Set(await legacy.activeIDs())
        let fallbackRecord = try readLegacyBackup(profile.id)
        do {
            try await connectOffline(profile, secret: secret, legacyMountPath: legacySession?.mountPath)
        } catch {
            let failure = error
            // Only a fully stopped, never-initialized service can yield ownership.
            if offline[profile.id] == nil, fallbackRecord != nil,
               try sessionVersion(profile.id) != 2 {
                legacyMigration[profile.id] = L("离线初始目录基线未成功；已保留旧缓存并回退旧引擎，迁移尚未完成。")
                failures.removeValue(forKey: profile.id)
                try await connectLegacy(profile, secret: secret)
                return
            }
            throw failure
        }
    }

    private func connectLegacy(_ profile: ConnectionProfile, secret: ConnectionSecret) async throws {
        do { try await legacy.connect(profile, secret: secret) }
        catch { legacyIDs = Set(await legacy.activeIDs()); throw error }
        legacyIDs = Set(await legacy.activeIDs())
    }

    public func recover(_ profiles: [ConnectionProfile]) async {
        var oldProfiles: [ConnectionProfile] = []
        for profile in profiles where !busy.contains(profile.id) && disconnects[profile.id] == nil {
            guard offline[profile.id] == nil else { continue }
            do {
                guard let version = try sessionVersion(profile.id) else { continue }
                if version != 2 {
                    if let record = try readLegacy(profile.id) { try validateLegacy(record, id: profile.id) }
                    oldProfiles.append(profile)
                    if offlineBinaryURL != nil { legacyMigration[profile.id] = L("旧连接已保留；请安全断开、排空写回后迁移。") }
                    continue
                }
                busy.insert(profile.id)
                defer { busy.remove(profile.id) }
                let record = try readOffline(profile.id); try validate(record, id: profile.id)
                let runtime = OfflineRuntime(record); offline[profile.id] = runtime
                failures.removeValue(forKey: profile.id)
                // Recovery only authenticates a live child. It never reads Keychain,
                // computes SSH configuration, launches a child or mounts a volume.
                if record.owned { _ = try await observe(runtime) }
                else {
                    runtime.record.phase = .failed
                    runtime.record.message = record.startupDiagnosis?.message
                        ?? L("离线服务已退出；存储及原 NFS 端口已保留，可重新连接恢复。")
                }
            } catch {
                if let runtime = offline[profile.id] { fail(runtime, error) }
                else {
                    invalidJournals.insert(profile.id)
                    failures[profile.id] = MountSnapshot(phase: .failed, message: error.localizedDescription, engineVersion: 2)
                }
            }
        }
        await legacy.recover(oldProfiles)
        legacyIDs = Set(await legacy.activeIDs())
        startMonitor()
    }

    public func snapshot(_ id: UUID) async -> MountSnapshot {
        if let runtime = offline[id] {
            if !busy.contains(id), disconnects[id] == nil, observing.insert(id).inserted {
                defer { observing.remove(id) }
                do {
                    try Task.checkCancellation()
                    _ = try await observe(runtime)
                } catch {
                    if !Task.isCancelled { fail(runtime, error) }
                }
            }
            var value = runtime.value
            value.phase = runtime.record.phase; value.mountPath = runtime.record.mountPath
            if !runtime.record.message.isEmpty { value.message = runtime.record.message }
            value.migrationMessage = migrationMessage(runtime.record)
            return value
        }
        if let failure = failures[id] { return failure }
        var value = await legacy.snapshot(id)
        value.engineVersion = 1; value.migrationMessage = legacyMigration[id] ?? ""
        return value
    }

    public func finderBadges(_ id: UUID, paths: [String]) async throws -> [String: String] {
        guard let runtime = offline[id], runtime.record.phase == .mounted,
              runtime.record.owned, disconnects[id] == nil else { return [:] }
        let badges = try await runtime.record.control.finderBadges(paths: paths)
        guard offline[id] === runtime, runtime.record.phase == .mounted, disconnects[id] == nil else { return [:] }
        return badges
    }

    public func disconnect(_ id: UUID, timeout: TimeInterval = 120) async throws {
        try await disconnect(id, timeout: timeout, confirmAdministratorRetry: nil)
    }

    public func disconnect(_ id: UUID, timeout: TimeInterval, confirmAdministratorRetry: MountUnmount.ConfirmAdministratorRetry?) async throws {
        if let task = disconnects[id] { return try await Self.awaitDisconnect(task) }
        let task = Task { try await self.disconnectOwned(id, timeout: timeout, confirmAdministratorRetry: confirmAdministratorRetry) }
        disconnects[id] = task
        defer { disconnects.removeValue(forKey: id) }
        try await Self.awaitDisconnect(task)
    }

    /// A positive occupancy check aborts quit before the first volume is ejected.
    public func preflightTermination(_ id: UUID) async throws -> Bool {
        let path: String
        if let runtime = offline[id] {
            let record = runtime.record
            guard LegacyMountEngine.mounted(record.mountPath, exportName: record.exportName) else { return false }
            path = record.mountPath
        } else {
            guard !invalidJournals.contains(id) else { throw HarborleafError.engine(L("会话记录无法校验。")) }
            guard let record = try readLegacy(id) else { return false }
            try validateLegacy(record, id: id)
            guard LegacyMountEngine.mounted(record) else { return false }
            path = record.mountPath
        }
        try await MountUnmount.checkOccupancy(mountPath: path)
        return true
    }

    public func restoreAfterFailedTermination(_ profile: ConnectionProfile, secret: ConnectionSecret) async throws {
        let id = profile.id
        if let runtime = offline[id], runtime.record.owned {
            guard disconnects[id] == nil, busy.insert(id).inserted else {
                throw HarborleafError.pending(L("连接仍在执行操作。"))
            }
            defer { busy.remove(id) }
            try await waitForObservation(id)
            let record = runtime.record
            _ = try await record.control.summaryStatus()
            if !LegacyMountEngine.mounted(record.mountPath, exportName: record.exportName) {
                try await attach(record)
            }
            _ = try await observe(runtime)
            try save(runtime)
        } else if try await legacy.restoreMountedSession(id) {
            legacyIDs = Set(await legacy.activeIDs())
        } else {
            try await connect(profile, secret: secret)
        }
    }
    static func awaitDisconnect(_ task: Task<Void, Error>) async throws {
        // Disconnects share one operation. Cancellation aborts that operation,
        // including an observation wait, for all callers before teardown proceeds.
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }
    private func disconnectOwned(_ id: UUID, timeout: TimeInterval, alreadyReserved: Bool = false,
                                 confirmAdministratorRetry: MountUnmount.ConfirmAdministratorRetry? = nil) async throws {
        if !alreadyReserved {
            guard busy.insert(id).inserted else { throw HarborleafError.pending(L("连接仍在执行操作。")) }
        }
        defer { if !alreadyReserved { busy.remove(id) } }
        try await waitForObservation(id, timeout: min(5, max(0, timeout)))
        guard let runtime = offline[id] else {
            if invalidJournals.contains(id) { throw HarborleafError.engine(L("会话记录无法校验，拒绝卸载或删除。")) }
            let old = try readLegacy(id)
            if old != nil, !legacyIDs.contains(id) { throw HarborleafError.pending(L("请先恢复旧会话，再安全断开。")) }
            try await legacy.disconnect(id, timeout: timeout, confirmAdministratorRetry: confirmAdministratorRetry)
            legacyIDs = Set(await legacy.activeIDs())
            detachedIDs.insert(id)
            if let old, offlineBinaryURL != nil {
                // Written only after the legacy volume detaches and its cache drains.
                try protectedAtomicWrite(JSONEncoder().encode(old), to: paths.legacySession(id))
                legacyMigration[id] = L("旧服务已安全断开；下次连接将建立离线目录基线，旧缓存保留。")
            }
            return
        }
        do {
            try await unmount(runtime.record, confirmAdministratorRetry: confirmAdministratorRetry)
            runtime.record.phase = .draining
            runtime.record.message = L("已断开，正在保存还没上传的修改")
            try save(runtime)
            if runtime.record.owned {
                try await runtime.record.control.action(OfflineAction(action: "flush"))
                let status = try await runtime.record.control.summaryStatus(includeTransfers: true)
                runtime.value = status.snapshot(mountPath: runtime.record.mountPath, phase: .disconnected, migrationMessage: migrationMessage(runtime.record))
                try await runtime.record.control.action(OfflineAction(action: "shutdown"))
                runtime.record.message = L("本地队列已持久保存，正在等待离线服务关闭")
                // Allow a bounded SFTP reconnect to unwind before the final checkpoint.
                try await waitForExit(runtime.record, timeout: min(20, max(0, timeout)))
            }
            guard !runtime.record.owned, !LegacyMountEngine.anyMount(runtime.record.mountPath) else {
                throw HarborleafError.pending(L("服务或挂载仍存在，已保留会话与离线存储。"))
            }
            try FileManager.default.removeItem(at: paths.session(id))
            var value = runtime.value
            value.phase = .disconnected; value.online = false
            value.message = ConnectionPresentation.disconnectedMessage(value)
            failures[id] = value
            offline.removeValue(forKey: id); detachedIDs.insert(id)
        } catch is CancellationError where LegacyMountEngine.mounted(runtime.record.mountPath, exportName: runtime.record.exportName) {
            throw CancellationError()
        } catch { fail(runtime, error); throw error }
    }

    public func refresh(_ id: UUID) async throws {
        try await refresh(id, path: "")
    }
    public func refresh(_ id: UUID, path: String) async throws {
        let request = OfflineAction(action: "sync", path: path)
        try request.validate()
        if try isOffline(id) { try await action(id, request) }
        else {
            guard path.isEmpty else { throw HarborleafError.unavailable(L("旧引擎不支持按路径刷新。")) }
            try beginLegacy(id); defer { busy.remove(id) }
            try await legacy.refresh(id)
        }
    }
    public func retryUploads(_ id: UUID) async throws {
        if try isOffline(id) { try await action(id, OfflineAction(action: "retry")) }
        else {
            try beginLegacy(id); defer { busy.remove(id) }
            try await legacy.retryUploads(id)
        }
    }
    public func upload(_ id: UUID, source: URL) async throws {
        if try isOffline(id) {
            guard source.isFileURL, FileManager.default.fileExists(atPath: source.path), offline[id]?.record.readOnly == false else {
                throw HarborleafError.invalid(L("导入需要存在的本地文件及可写连接。"))
            }
            try await action(id, OfflineAction(action: "import", path: "", source: source.path))
        } else {
            try beginLegacy(id); defer { busy.remove(id) }
            try await legacy.upload(id, source: source)
        }
    }
    public func pin(_ id: UUID, path: String) async throws { try await action(id, OfflineAction(action: "pin", path: path)) }
    public func unpin(_ id: UUID, path: String) async throws { try await action(id, OfflineAction(action: "unpin", path: path)) }
    public func evict(_ id: UUID, path: String) async throws { try await action(id, OfflineAction(action: "evict", path: path)) }
    public func pause(_ id: UUID) async throws { try await action(id, OfflineAction(action: "pause")) }
    public func resume(_ id: UUID) async throws { try await action(id, OfflineAction(action: "resume")) }

    /// Explicit recovery for a shared directory reached through a replacement
    /// SSH node. Verification owns the unmounted store and never replays writes.
    @discardableResult
    public func rebindSharedDirectory(_ profile: ConnectionProfile,
                                      progress: (@Sendable (SharedDirectoryVerification.Progress) -> Void)? = nil) async throws -> SharedDirectoryVerification {
        try profile.validate()
        guard disconnects[profile.id] == nil, busy.insert(profile.id).inserted else {
            throw HarborleafError.pending(L("这个连接正在忙别的事，请稍等片刻再试。"))
        }
        defer { busy.remove(profile.id); startMonitor() }
        try await waitForObservation(profile.id)
        guard profile.usesOpenSSH, let binary = offlineBinaryURL,
              let runtime = offline[profile.id], runtime.record.owned else {
            throw HarborleafError.unavailable(L("请先点“连接”连上它，再核对并恢复同步。"))
        }
        let status = try await runtime.record.control.summaryStatus()
        guard status.initialized, status.identityBlocked else {
            throw HarborleafError.invalid(L("这个连接的同步没有暂停，不需要核对。"))
        }
        guard status.queued == 0, status.uploading == 0, status.errors == 0, status.conflicts == 0 else {
            throw HarborleafError.pending(L("这台 Mac 上还有没同步的修改或没处理的冲突。请先处理冲突，或把未同步的修改导出到本机，然后再核对。"))
        }
        let mountPath = runtime.record.mountPath
        try await disconnectOwned(profile.id, timeout: 120, alreadyReserved: true)
        var verificationError: Error?
        var verification: SharedDirectoryVerification?
        do {
            let identity = try await Self.offlineIdentityInputs(profile)
            let remote = try await offlineRemote(profile, secret: ConnectionSecret(), sshIdentity: identity.sshIdentity)
            let configuration = OfflineServiceConfiguration(volumeID: profile.id, identity: identity.fingerprint,
                storePath: paths.offline(profile.id).path, mountPath: mountPath, token: try LegacyMountEngine.token(),
                readOnly: profile.readOnly, cacheBytes: Int64(profile.cacheGiB) * 1024 * 1024 * 1024,
                directoryTTLSeconds: profile.directoryCacheSeconds, transfers: profile.performance.offlineTransfers,
                remote: remote)
            let result = try await ProcessRunner.run(executable: binary, arguments: ["--rebind-shared-directory"],
                environment: Self.childEnvironment(profile),
                input: JSONEncoder().encode(configuration), seekableInput: true, timeout: 1800,
                errorProgress: Self.progressReader(progress))
            verification = try SharedDirectoryVerification.check(result)
        } catch { verificationError = error }
        // Even a failed check returns the unchanged offline cache to its original
        // Finder path. Reopening a blocked store cannot dispatch old writes.
        do {
            detachedIDs.remove(profile.id)
            try await connectOffline(profile, secret: ConnectionSecret(), legacyMountPath: mountPath)
            failures.removeValue(forKey: profile.id)
        } catch {
            if verificationError != nil {
                throw HarborleafError.engine(L("这次没有恢复同步，重新连接也没有成功。已下载的文件都还在，请点“连接”后再看一下状态。"))
            }
            throw HarborleafError.engine(L("文件已经核对无误，同步设置也已更新，只是重新连接没有成功：\(error.localizedDescription)。请点“连接”再试一次。"))
        }
        if let verificationError { throw verificationError }
        if offline[profile.id]?.value.identityBlocked == true {
            throw HarborleafError.engine(L("核对完成后 SSH 设置又变了一次，所以同步仍然暂停。请等节点稳定下来再试。"))
        }
        guard let verification else { throw HarborleafError.engine(L("没有拿到核对结果，请再试一次。")) }
        return verification
    }

    private static func progressReader(_ report: (@Sendable (SharedDirectoryVerification.Progress) -> Void)?) -> (@Sendable (String) -> Void)? {
        guard let report else { return nil }
        return { text in
            if let latest = SharedDirectoryVerification.Progress.latest(in: text) { report(latest) }
        }
    }

    public func testConnection(_ profile: ConnectionProfile, secret: ConnectionSecret) async throws {
        try profile.validate()
        guard let binary = offlineBinaryURL else { throw HarborleafError.unavailable(ConnectionDiagnosis.serviceStart.message) }
        struct ProbeConfiguration: Encodable { let version = 2; let remote: OfflineServiceConfiguration.Remote }
        let identity = try await Self.offlineIdentityInputs(profile)
        let remote = try await offlineRemote(profile, secret: secret, sshIdentity: identity.sshIdentity)
        let result = try await ProcessRunner.run(executable: binary, arguments: ["--probe-connection"],
            environment: Self.childEnvironment(profile), input: JSONEncoder().encode(ProbeConfiguration(remote: remote)),
            seekableInput: true, timeout: 25)
        try ConnectionDiagnosis.checkProbe(result)
    }

    public func exportChanges(_ id: UUID, to parent: URL) async throws -> OfflineExportReceipt {
        guard parent.isFileURL, disconnects[id] == nil, busy.insert(id).inserted else {
            throw HarborleafError.pending(L("此连接正在执行其他操作。"))
        }
        defer { busy.remove(id) }
        try await waitForObservation(id)
        guard let runtime = offline[id], runtime.record.owned else {
            throw HarborleafError.unavailable(L("请先点“连接”，连上后再保存到这台 Mac。"))
        }
        guard !LegacyMountEngine.mountLocations().contains(where: {
            $0.filesystem == "nfs" && MountPathSafety.isSameOrDescendant(parent.path, of: $0.path)
        }) else {
            throw HarborleafError.invalid(L("请选择本机磁盘上的普通文件夹。"))
        }
        let localParent = MountPathSafety.localURL(parent.resolvingSymlinksInPath().path)
        return try await runtime.record.control.exportChanges(to: localParent)
    }
    public func resolveConflict(_ id: UUID, operationID: String, resolution: String) async throws {
        try await action(id, OfflineAction(action: "resolve", operationID: operationID, resolution: resolution))
    }
    public func resolveConflict(_ id: UUID, operationID: UUID, resolution: String) async throws {
        try await resolveConflict(id, operationID: operationID.uuidString, resolution: resolution)
    }

    public func reviewImages(_ id: UUID, operationID: String) async throws -> ImageReview {
        guard let runtime = offline[id] else { throw HarborleafError.unavailable(L("该操作需要已恢复的离线引擎会话。")) }
        guard disconnects[id] == nil, busy.insert(id).inserted else { throw HarborleafError.pending(L("该连接正在执行操作。")) }
        defer { busy.remove(id) }
        try await waitForObservation(id)
        guard runtime.record.owned else { throw HarborleafError.engine(L("离线服务已退出或 PID 身份改变，拒绝操作。")) }
        return try await runtime.record.control.reviewImages(operationID)
    }

    package func storage(_ id: UUID, action: StorageAction) async throws -> StorageReport {
        guard let runtime = offline[id] else { throw HarborleafError.unavailable(L("该操作需要已恢复的离线引擎会话。")) }
        guard disconnects[id] == nil, busy.insert(id).inserted else { throw HarborleafError.pending(L("该连接正在执行操作。")) }
        defer { busy.remove(id) }
        try await waitForObservation(id)
        guard offline[id] === runtime, runtime.record.phase == .mounted, runtime.record.owned else {
            throw HarborleafError.engine(L("离线服务已退出或 PID 身份改变，拒绝操作。"))
        }
        let report = try await runtime.record.control.storage(action)
        runtime.value.bytesUsed = report.bytesUsed
        return report
    }

    public func reviewDeleteRemainder(_ id: UUID, operationID: String) async throws -> DeleteRemainder {
        guard let runtime = offline[id] else { throw HarborleafError.unavailable(L("该操作需要已恢复的离线引擎会话。")) }
        guard disconnects[id] == nil, busy.insert(id).inserted else { throw HarborleafError.pending(L("该连接正在执行操作。")) }
        defer { busy.remove(id) }
        try await waitForObservation(id)
        guard runtime.record.owned else { throw HarborleafError.engine(L("离线服务已退出或 PID 身份改变，拒绝操作。")) }
        return try await runtime.record.control.reviewDeleteRemainder(operationID)
    }

    public func confirmDeleteRemainder(_ id: UUID, operationID: String, token: String, excluded: [String]) async throws -> DeleteRemainderResult {
        guard let runtime = offline[id] else { throw HarborleafError.unavailable(L("该操作需要已恢复的离线引擎会话。")) }
        guard disconnects[id] == nil, busy.insert(id).inserted else { throw HarborleafError.pending(L("该连接正在执行操作。")) }
        defer { busy.remove(id) }
        try await waitForObservation(id)
        guard runtime.record.owned else { throw HarborleafError.engine(L("离线服务已退出或 PID 身份改变，拒绝操作。")) }
        return try await runtime.record.control.confirmDeleteRemainder(operationID, token: token, excluded: excluded)
    }

    public func resolveImages(_ id: UUID, operationID: String, resolution: String, review: ImageReview) async throws {
        try await action(id, OfflineAction(action: "resolveImages", operationID: operationID, resolution: resolution,
                                           serverSHA256: review.server.sha256, localSHA256: review.local.sha256))
    }

    public func imageAdvice(_ review: ImageReview, provider: AIProvider, tool: AITool, model: String? = nil, guidance: String? = nil) async throws -> ImageAdvice {
        guard let binary = offlineBinaryURL else { throw HarborleafError.unavailable(L("缺少离线服务程序。")) }
        var arguments = ["image-advice", "--provider", provider == .claude ? "claude" : "codex", "--tool", tool.executable.path, "--language", HarborleafLanguage.selected.resolved == .english ? "en" : "zh"]
        if let model, !model.isEmpty { arguments += ["--model", model] }
        struct Input: Encodable {
            let review: ImageReview
            let guidance: String
        }
        // The original JSON stays supported by the service and callers that send no extra instructions.
        let input = try guidance.map { try JSONEncoder().encode(Input(review: review, guidance: String($0.prefix(4000)))) }
            ?? JSONEncoder().encode(review)
        let result = try await ProcessRunner.run(executable: binary, arguments: arguments,
            environment: tool.environment, input: input, seekableInput: true,
            timeout: 180, isolatedEnvironment: true, killTree: true)
        guard result.status == 0, let data = result.output.data(using: .utf8) else { throw HarborleafError.engine(L("图片建议未能完成，请检查 AI 工具后重试。")) }
        return try JSONDecoder().decode(ImageAdvice.self, from: data)
    }

    public func mergeLargeText(_ evidence: ConflictEvidence, provider: AIProvider, tool: AITool, model: String? = nil) async throws -> ConflictMerge {
        guard ConflictAdvisor.canMerge(evidence), let server = evidence.server?.text, let local = evidence.mine?.text,
              let binary = offlineBinaryURL else { throw HarborleafError.invalid(L("请确认两个版本都是完整的 UTF-8 文字文件。")) }
        struct Input: Encodable { let server: String; let local: String }
        struct Reply: Decodable { let merged: String; let summary: String; let reasons: [String] }
        var arguments = ["text-advice", "--provider", provider == .claude ? "claude" : "codex", "--tool", tool.executable.path,
                         "--language", HarborleafLanguage.selected.resolved == .english ? "en" : "zh", "--merge"]
        if let model, !model.isEmpty { arguments += ["--model", model] }
        let output = try await ProcessRunner.run(executable: binary, arguments: arguments,
            environment: tool.environment,
            input: JSONEncoder().encode(Input(server: server, local: local)), seekableInput: true,
            timeout: TimeInterval.greatestFiniteMagnitude, isolatedEnvironment: true, killTree: true)
        guard output.status == 0, let outputData = output.output.data(using: .utf8),
              let reply = try? JSONDecoder().decode(Reply.self, from: outputData) else {
            throw HarborleafError.engine(L("分段合并未完成，没有生成合并稿。请重试。"))
        }
        let validationData = try JSONSerialization.data(withJSONObject: ["merged": reply.merged, "summary": reply.summary, "notes": reply.reasons])
        return try ConflictAdvisor.validateMerge(validationData, provider: provider, evidence: evidence)
    }

    public func adviseLargeText(_ evidence: ConflictEvidence, provider: AIProvider, tool: AITool, model: String?, guidance: String? = nil) async throws -> ConflictAdvice {
        guard let server = evidence.server?.text, let local = evidence.mine?.text,
              evidence.server?.truncated == false, evidence.mine?.truncated == false,
              evidence.server?.isBinary == false, evidence.mine?.isBinary == false,
              let binary = offlineBinaryURL else { throw HarborleafError.invalid(L("无法完整读取两个文字版本，请检查连接和文件后重试。")) }
        struct Input: Encodable { let server: String; let local: String; let guidance: String? }
        struct Reply: Decodable { let recommendation: String; let summary: String; let reasons: [String] }
        var args = ["text-advice", "--provider", provider == .claude ? "claude" : "codex", "--tool", tool.executable.path,
                    "--language", HarborleafLanguage.selected.resolved == .english ? "en" : "zh"]
        if let model, !model.isEmpty { args += ["--model", model] }
        let result = try await ProcessRunner.run(executable: binary, arguments: args,
            environment: tool.environment,
            input: JSONEncoder().encode(Input(server: server, local: local, guidance: guidance.map { String($0.prefix(4000)) })), seekableInput: true,
            timeout: TimeInterval.greatestFiniteMagnitude, isolatedEnvironment: true, killTree: true)
        guard result.status == 0, let data = result.output.data(using: .utf8), let reply = try? JSONDecoder().decode(Reply.self, from: data),
              ["keepLocal", "keepRemote", "undecided"].contains(reply.recommendation) else {
            throw HarborleafError.engine(L("全文比较未完成，请重试。"))
        }
        let validated = try JSONSerialization.data(withJSONObject: ["recommendation": reply.recommendation == "undecided" ? "keepBoth" : reply.recommendation,
            "confidence": "low", "summary": reply.summary, "reasons": reply.reasons])
        return try ConflictAdvisor.validate(validated, provider: provider, evidence: evidence)
    }

    public func applyTextMerge(_ id: UUID, operationID: String, serverText: String, localText: String, mergedText: String) async throws {
        guard let runtime = offline[id] else { throw HarborleafError.unavailable(L("该操作需要已恢复的离线引擎会话。")) }
        guard disconnects[id] == nil, busy.insert(id).inserted else { throw HarborleafError.pending(L("该连接正在执行操作。")) }
        defer { busy.remove(id) }
        try await waitForObservation(id)
        guard runtime.record.owned else { throw HarborleafError.engine(L("离线服务已退出或 PID 身份改变，拒绝操作。")) }
        func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
        try await runtime.record.control.applyTextMerge(operationID, serverHash: hash(serverText), localHash: hash(localText), text: mergedText)
    }

    private func action(_ id: UUID, _ action: OfflineAction) async throws {
        try action.validate()
        guard let runtime = offline[id] else { throw HarborleafError.unavailable(L("该操作需要已恢复的离线引擎会话。")) }
        guard disconnects[id] == nil, busy.insert(id).inserted else { throw HarborleafError.pending(L("该连接正在执行操作。")) }
        defer { busy.remove(id) }
        try await waitForObservation(id)
        guard runtime.record.owned else { throw HarborleafError.engine(L("离线服务已退出或 PID 身份改变，拒绝操作。")) }
        // The caller reports action failures. Only a lifecycle observation can
        // determine whether the connection itself failed.
        try await runtime.record.control.action(action)
    }

    private func connectOffline(_ profile: ConnectionProfile, secret: ConnectionSecret, legacyMountPath: String? = nil) async throws {
        try profile.validate()
        guard let binary = offlineBinaryURL else { throw HarborleafError.unavailable(L("缺少离线服务程序。")) }
        if let current = offline[profile.id], current.record.owned { throw HarborleafError.pending(L("该连接已有活跃的离线服务。")) }
        let previous: OfflineEngineSession? = try sessionVersion(profile.id) == 2 ? readOffline(profile.id) : nil
        if let previous {
            try validate(previous, id: profile.id)
            guard !previous.owned else { throw HarborleafError.pending(L("已有服务，请先恢复或断开。")) }
            guard !LegacyMountEngine.anyMount(previous.mountPath) || (previous.everMounted && LegacyMountEngine.mounted(previous.mountPath, exportName: previous.exportName)) else {
                throw HarborleafError.pending(L("该路径存在未确认的挂载，拒绝接管。"))
            }
        }
        let backup = try readLegacyBackup(profile.id)
        let identityInputs = try await Self.offlineIdentityInputs(profile)
        let identity = identityInputs.fingerprint
        // A backup retains migration/fallback data, but after a normal eject it
        // must not override the user's next mount location.
        let mountPath = previous?.mountPath ?? legacyMountPath ?? paths.mount(profile).path
        try MountPathSafety.validateSyntax(mountPath)
        guard (previous == nil && legacyMountPath == nil || paths.validSessionMountPath(mountPath, id: profile.id)),
              previous != nil || !LegacyMountEngine.anyMount(mountPath) else {
            throw HarborleafError.pending(L("Finder 里的这个位置已经被占用了，所以没有连接。请在“编辑连接”的高级选项里换一个位置。"))
        }
        let nfsPort = try previous?.nfsPort ?? LegacyMountEngine.port()
        var controlPort = try previous?.controlPort ?? LegacyMountEngine.port()
        while controlPort == nfsPort { controlPort = try LegacyMountEngine.port() }
        var record = OfflineEngineSession(id: profile.id, nfsPort: nfsPort, controlPort: controlPort,
            token: try previous?.token ?? LegacyMountEngine.token(), mountPath: mountPath,
            exportName: NFSExportName.forSession(previous: previous, profile: profile, mountPath: mountPath),
            binaryPath: binary.resolvingSymlinksInPath().path, identity: identity, storePath: paths.offline(profile.id).path,
            readOnly: profile.readOnly, everMounted: previous?.everMounted ?? false, initialized: previous?.initialized ?? false,
            migrationPending: previous?.migrationPending ?? (backup != nil || profile.engineVersion == nil || FileManager.default.fileExists(atPath: paths.cache(profile.id).path)))
        let runtime = OfflineRuntime(record); offline[profile.id] = runtime
        do {
            try paths.prepare()
            try FileManager.default.createDirectory(at: paths.offline(profile.id), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if !LegacyMountEngine.anyMount(mountPath) {
                try paths.prepareMountDirectory(mountPath, id: profile.id)
            }
            // Journal before spawn, then write the owned child's PID/birth immediately.
            try save(runtime)
            let remote = try await offlineRemote(profile, secret: secret, sshIdentity: identityInputs.sshIdentity)
            let configuration = OfflineServiceConfiguration(volumeID: profile.id, identity: identity, storePath: record.storePath,
                mountPath: mountPath, token: record.token, readOnly: profile.readOnly, cacheBytes: Int64(profile.cacheGiB) * 1024 * 1024 * 1024,
                directoryTTLSeconds: profile.directoryCacheSeconds, transfers: profile.performance.offlineTransfers,
                remote: remote, exportName: record.exportName,
                readAheadBytes: Int64(profile.performance.readAheadMiB) * 1024 * 1024)
            let inputData = try JSONEncoder().encode(configuration), logURL = paths.log(profile.id), journalURL = paths.session(profile.id)
            var serviceArguments = ["--nfs-port", String(record.nfsPort), "--control-port", String(record.controlPort)]
            #if DEBUG
            if let directory = ProcessInfo.processInfo.environment["HARBORLEAF_TEST_PROFILE_DIR"],
               directory.hasPrefix("/"), directory.contains("/.test-work/") {
                let parent = URL(fileURLWithPath: directory, isDirectory: true)
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                serviceArguments += ["--test-cpu-profile", parent.appendingPathComponent(profile.id.uuidString + "-" + UUID().uuidString + ".pprof").path]
            }
            #endif
            let launchRecord = record, launchEnvironment = Self.childEnvironment(profile), launchArguments = serviceArguments
            let launched = try await Task.detached { () -> (Process, OfflineEngineSession, Error?, UInt64) in
                let log = try Self.privateLog(logURL); defer { try? log.close() }
                let start = try log.seekToEnd()
                let input = try ProcessRunner.privateInput(inputData); defer { try? input.close() }
                let process = Process(); process.executableURL = binary
                process.arguments = launchArguments
                process.environment = ProcessRunner.cleanEnvironment(launchEnvironment)
                process.standardInput = input; process.standardOutput = log; process.standardError = log
                try process.run()
                var started = launchRecord; started.pid = process.processIdentifier; started.processBirth = LegacyMountEngine.birth(started.pid)
                do { try protectedAtomicWrite(JSONEncoder().encode(started), to: journalURL); return (process, started, nil, start) }
                catch { return (process, started, error, start) }
            }.value
            runtime.process = launched.0; runtime.record = launched.1; record = launched.1
            if let error = launched.2 { throw error }
            let deadline = ProcessInfo.processInfo.systemUptime + 30
            var status: OfflineStatus?
            while ProcessInfo.processInfo.systemUptime < deadline {
                try Task.checkCancellation()
                guard record.owned else {
                    let diagnosis = ConnectionDiagnosis.readStartup(at: logURL, since: launched.3) ?? .serviceStart
                    if !runtime.record.initialized && !runtime.record.everMounted {
                        // Save only the approved code for this attempt, never raw child output.
                        runtime.record.startupDiagnosisCode = diagnosis.rawValue
                    }
                    throw HarborleafError.engine(diagnosis.message)
                }
                if let observed = try? await record.control.summaryStatus() {
                    runtime.record.initialized = runtime.record.initialized || observed.initialized
                    runtime.value = observed.snapshot(mountPath: mountPath, phase: .connecting)
                    try save(runtime)
                    if observed.initialized { status = observed; break }
                }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            guard let status else {
                if runtime.record.migrationPending {
                    throw HarborleafError.engine(L("离线服务未完成初始目录基线。旧缓存已保留，请查看日志后重试迁移。"))
                }
                throw HarborleafError.engine(L("等了很久也没能读到服务器上的文件夹。请在“编辑连接”里点“测试连接”，确认服务器上的文件夹没填错，然后再试。"))
            }
            // Initialized stores remain mountable without a network preflight.
            if !LegacyMountEngine.mounted(mountPath, exportName: record.exportName) {
                try await attach(record)
            }
            runtime.record.everMounted = true; runtime.record.phase = .mounted; runtime.record.message = ""
            if status.online && !status.identityBlocked { runtime.record.migrationPending = false }
            _ = try await observe(runtime)
            legacyMigration.removeValue(forKey: profile.id)
        } catch {
            fail(runtime, error)
            await cleanupUninitialized(runtime)
            throw error
        }
    }

    private func observe(_ runtime: OfflineRuntime) async throws -> MountSnapshot {
        guard runtime.record.owned else {
            throw HarborleafError.engine(runtime.record.startupDiagnosis?.message
                ?? L("离线服务已退出或 PID 身份改变；存储和原端口已保留。"))
        }
        let control = runtime.record.control
        let status = try await control.presentationStatus()
        runtime.record.initialized = runtime.record.initialized || status.initialized
        if status.initialized && status.online && !status.identityBlocked { runtime.record.migrationPending = false }
        if LegacyMountEngine.mounted(runtime.record.mountPath, exportName: runtime.record.exportName) {
            runtime.record.phase = .mounted; runtime.record.everMounted = true
        } else if runtime.record.everMounted { runtime.record.phase = .draining }
        runtime.record.message = ""
        runtime.record.startupDiagnosisCode = nil
        runtime.value = status.snapshot(mountPath: runtime.record.mountPath, phase: runtime.record.phase, migrationMessage: migrationMessage(runtime.record))
        try save(runtime)
        return runtime.value
    }

    private func cleanupUninitialized(_ runtime: OfflineRuntime) async {
        guard !runtime.record.initialized, !runtime.record.everMounted, !LegacyMountEngine.anyMount(runtime.record.mountPath) else { return }
        do {
            // A child that died before status authentication may have committed a
            // baseline. Preserve v2 ownership until its store can be reopened.
            guard runtime.record.pid == 0 || runtime.record.owned else { return }
            if runtime.record.owned {
                let status = try await runtime.record.control.summaryStatus()
                guard !status.initialized else { runtime.record.initialized = true; try save(runtime); return }
                try await runtime.record.control.action(OfflineAction(action: "flush"))
                try await runtime.record.control.action(OfflineAction(action: "shutdown"))
                try await waitForExit(runtime.record, timeout: 10)
            }
            guard !runtime.record.owned, !LegacyMountEngine.anyMount(runtime.record.mountPath) else { return }
            if let backup = try readLegacyBackup(runtime.record.id) {
                try protectedAtomicWrite(JSONEncoder().encode(backup), to: paths.session(runtime.record.id))
            } else { try FileManager.default.removeItem(at: paths.session(runtime.record.id)) }
            offline.removeValue(forKey: runtime.record.id)
            failures[runtime.record.id] = runtime.value
        } catch { /* Keep the journal whenever shutdown or ownership is uncertain. */ }
    }

    private func unmount(_ record: OfflineEngineSession, confirmAdministratorRetry: MountUnmount.ConfirmAdministratorRetry? = nil) async throws {
        guard LegacyMountEngine.mounted(record.mountPath, exportName: record.exportName) else {
            guard !LegacyMountEngine.anyMount(record.mountPath) else { throw HarborleafError.pending(L("挂载路径被其他卷使用，拒绝卸载。")) }
            return
        }
        guard record.everMounted else { throw HarborleafError.pending(L("未确认的挂载，拒绝卸载。")) }
        try await MountUnmount.unmount(mountPath: record.mountPath, isMounted: { LegacyMountEngine.anyMount(record.mountPath) },
                                       ownedDevice: { LegacyMountEngine.mountedDevice(record.mountPath, exportName: record.exportName) },
                                       confirmAdministratorRetry: confirmAdministratorRetry)
    }

    private func attach(_ record: OfflineEngineSession) async throws {
        try paths.prepareMountDirectory(record.mountPath, id: record.id)
        try await MountUnmount.attach(mountPath: record.mountPath, port: record.nfsPort,
                                      source: NFSExportName.source(record.exportName)) {
            LegacyMountEngine.mounted(record.mountPath, exportName: record.exportName)
        }
    }
    private func waitForExit(_ record: OfflineEngineSession, timeout: TimeInterval) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while record.owned, ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        guard !record.owned else { throw HarborleafError.pending(L("离线服务尚未退出；会话和存储已保留。")) }
    }
    private func save(_ runtime: OfflineRuntime) throws {
        let destination = paths.session(runtime.record.id)
        guard runtime.savedRecord != runtime.record || !FileManager.default.fileExists(atPath: destination.path) else { return }
        runtime.savedRecord = nil
        try protectedAtomicWrite(JSONEncoder().encode(runtime.record), to: destination)
        runtime.savedRecord = runtime.record
    }
    private func fail(_ runtime: OfflineRuntime, _ error: Error) {
        runtime.record.phase = .failed; runtime.record.message = error.localizedDescription
        runtime.value.phase = .failed; runtime.value.lastError = error.localizedDescription
        try? save(runtime)
    }
    private func migrationMessage(_ record: OfflineEngineSession) -> String {
        record.migrationPending ? L("离线初始在线基线尚未确认；旧缓存保留，迁移尚未完成。") : ""
    }
    private func obscure(_ secret: String) async throws -> String {
        guard !secret.isEmpty else { return "" }
        let result = try await ProcessRunner.run(executable: binaryURL, arguments: ["obscure", "-"], input: Data(secret.utf8))
        guard result.status == 0 else { throw HarborleafError.engine(L("凭据混淆失败，未启动离线服务。")) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func offlineRemote(_ profile: ConnectionProfile, secret: ConnectionSecret, sshIdentity: [String: String]?) async throws -> OfflineServiceConfiguration.Remote {
        async let password = obscure(profile.usesOpenSSH ? "" : secret.password)
        async let passphrase = obscure(profile.usesOpenSSH ? "" : secret.keyPassphrase)
        let environment = try await RemoteConfiguration.environment(profile: profile, obscuredPassword: password, obscuredKeyPassphrase: passphrase)
        let prefix = "RCLONE_CONFIG_" + profile.remoteName.uppercased() + "_"
        var options = Dictionary(uniqueKeysWithValues: environment.map { (String($0.key.dropFirst(prefix.count)).lowercased(), $0.value) })
        if profile.kind == .webdav { options["allow_unconditional_writes"] = "true" }
        return .init(kind: profile.kind.rawValue, name: profile.remoteName, root: profile.remotePath,
                     options: options, sshIdentity: sshIdentity)
    }

    private static func childEnvironment(_ profile: ConnectionProfile) -> [String: String] {
        guard profile.usesOpenSSH else { return [:] }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return ["SSH_ASKPASS_REQUIRE": "never", "PATH": path + ":/opt/homebrew/bin:/usr/local/bin"]
    }
    private func beginLegacy(_ id: UUID) throws {
        guard !invalidJournals.contains(id), disconnects[id] == nil, busy.insert(id).inserted else { throw HarborleafError.pending(L("该连接正在执行操作或会话无法校验。")) }
    }
    private func waitForObservation(_ id: UUID, timeout: TimeInterval = 5) async throws {
        // Callers reserve busy before suspending, so snapshots and the monitor
        // cannot start another observation or race journal updates with teardown.
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while observing.contains(id) {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw HarborleafError.pending(L("等待连接状态请求结束超时，请重试。"))
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try Task.checkCancellation()
    }
    private func isOffline(_ id: UUID) throws -> Bool {
        if offline[id] != nil { return true }
        return try sessionVersion(id) == 2
    }
    private func sessionVersion(_ id: UUID) throws -> Int? {
        let url = paths.session(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let header = try JSONDecoder().decode(SessionHeader.self, from: Data(contentsOf: url))
        guard header.id == id, header.engineVersion == nil || [1, 2].contains(header.engineVersion!) else { throw HarborleafError.engine(L("会话 ID 或引擎版本无效，拒绝接管。")) }
        return header.engineVersion ?? 1
    }
    private struct SessionHeader: Decodable { let id: UUID; let engineVersion: Int? }
    private func readOffline(_ id: UUID) throws -> OfflineEngineSession { try JSONDecoder().decode(OfflineEngineSession.self, from: Data(contentsOf: paths.session(id))) }
    private func readLegacy(_ id: UUID) throws -> EngineSession? {
        guard let version = try sessionVersion(id), version == 1 else { return nil }
        return try JSONDecoder().decode(EngineSession.self, from: Data(contentsOf: paths.session(id)))
    }
    private func readLegacyBackup(_ id: UUID) throws -> EngineSession? {
        let url = paths.legacySession(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let record = try JSONDecoder().decode(EngineSession.self, from: Data(contentsOf: url))
        try MountPathSafety.validateSyntax(record.mountPath)
        try MountPathSafety.validateLocation(URL(fileURLWithPath: record.mountPath, isDirectory: true), paths: paths)
        guard record.id == id, record.engineVersion == nil || record.engineVersion == 1,
              LegacyMountEngine.compatibleBinary(record.binaryPath, with: binaryURL) else {
            throw HarborleafError.engine(L("旧迁移备份校验失败，已保留原文件。"))
        }
        return record
    }
    private func validate(_ record: OfflineEngineSession, id: UUID) throws {
        guard let binary = offlineBinaryURL, record.engineVersion == 2, record.id == id,
              record.binaryPath == binary.resolvingSymlinksInPath().path, paths.validSessionMountPath(record.mountPath, id: id),
              record.storePath == paths.offline(id).path, record.nfsPort > 0, record.controlPort > 0,
              record.nfsPort != record.controlPort, record.identity.count == 64,
              record.exportName.map(NFSExportName.isValid) ?? true else {
            throw HarborleafError.engine(L("离线会话路径、版本或端口无效，拒绝接管。"))
        }
        // Validate the authentication material even for a dead child.
        _ = try OfflineControl(port: record.controlPort, token: record.token, volumeID: id, pid: max(1, record.pid)).request("status")
    }
    private func validateLegacy(_ record: EngineSession, id: UUID) throws {
        guard record.id == id, record.engineVersion == nil || record.engineVersion == 1,
              paths.validSessionMountPath(record.mountPath, id: id), LegacyMountEngine.compatibleBinary(record.binaryPath, with: binaryURL),
              record.nfsPort > 0, record.rcPort > 0, record.nfsPort != record.rcPort, record.rcToken.count >= 32 else {
            throw HarborleafError.engine(L("旧会话路径或身份校验失败，拒绝接管。"))
        }
    }
    private static func privateLog(_ url: URL) throws -> FileHandle {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw HarborleafError.engine(L("无法打开私有离线日志。")) }
        guard fchmod(descriptor, mode_t(0o600)) == 0 else { close(descriptor); throw HarborleafError.engine(L("无法保护离线日志。")) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    static func offlineIdentity(_ profile: ConnectionProfile) async throws -> String {
        let inputs = try await offlineIdentityInputs(profile)
        return inputs.fingerprint
    }

    static func offlineIdentityInputs(_ profile: ConnectionProfile) async throws -> (fingerprint: String, sshIdentity: [String: String]?) {
        var target: [String: String] = ["kind": profile.kind.rawValue, "root": profile.remotePath, "readOnly": String(profile.readOnly)]
        var sshIdentity: [String: String]?
        if profile.usesOpenSSH, let ssh = profile.openSSH {
            try ssh.validate()
            // ssh -G evaluates Host/Match/Include without opening an SSH connection.
            // Never propagate its output or stderr (which can reveal private paths).
            let result: ProcessOutput
            do {
                result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ssh", isDirectory: false), arguments: ["-G"] + ssh.arguments, timeout: 8)
            } catch is CancellationError { throw CancellationError() }
            catch { throw HarborleafError.invalid(L("无法解析 OpenSSH 有效目标配置。")) }
            guard result.status == 0 else { throw HarborleafError.invalid(L("无法解析 OpenSSH 有效目标配置。")) }
            let keys = Set(["hostname", "user", "port", "identityfile", "proxyjump", "controlpath",
                            "proxycommand", "identityagent", "certificatefile"])
            var effective: [String: String] = [:]
            for line in result.output.split(separator: "\n") {
                let pair = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
                guard pair.count == 2, keys.contains(String(pair[0])) else { continue }
                let key = String(pair[0]), value = String(pair[1])
                effective[key] = effective[key].map { $0 + "\n" + value } ?? value
            }
            guard effective["hostname"] != nil, effective["user"] != nil, effective["port"] != nil else { throw HarborleafError.invalid(L("OpenSSH 有效目标配置不完整。")) }
            target.merge(effective) { _, value in value }
            sshIdentity = effective
        } else {
            target["endpoint"] = profile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            target["username"] = profile.username; target["privateKeyPath"] = expandedPath(profile.privateKeyPath)
            target["knownHostsPath"] = expandedPath(profile.knownHostsPath); target["hostKeys"] = profile.hostKeys
            target["ftpTLS"] = String(profile.ftpTLS)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let fingerprint = SHA256.hash(data: try encoder.encode(target)).map { String(format: "%02x", $0) }.joined()
        return (fingerprint, sshIdentity)
    }
    private func startMonitor() {
        guard automaticMonitoring, monitor == nil else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }; await self.tick()
            }
        }
    }
    private func tick() async {
        let ids = Set(offline.keys).union(legacyIDs)
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) where !busy.contains(id) && disconnects[id] == nil {
            let value = await snapshot(id)
            if value.phase == .draining { try? await disconnect(id) }
        }
    }
}
