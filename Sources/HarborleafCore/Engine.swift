import Foundation
import CryptoKit
import Security
import Darwin

struct EngineSession: Codable, Sendable {
    var engineVersion: Int?
    var id: UUID
    var pid: Int32 = 0
    var processBirth: String = ""
    var nfsPort: UInt16
    var rcPort: UInt16
    var rcToken: String
    var rcUser: String?
    var mountPath: String
    var binaryPath: String
    var fingerprint: String
    var remote: String
    var readOnly: Bool?
    var phase: MountPhase = .connecting
    var message: String = ""
    var lastError: String = ""
    var everMounted = false
    var detachedAt: Date?
    var jobs: [Int64] = []
    var rc: RemoteControl { RemoteControl(port: rcPort, token: rcToken, user: rcUser ?? rcToken) }
}

private final class EngineRuntime {
    var record: EngineSession
    var process: Process?
    var value = MountSnapshot(phase: .connecting)
    var validJournal = true
    var lastSavedData: Data?
    init(_ record: EngineSession, process: Process? = nil) { self.record = record; self.process = process }
}

public actor LegacyMountEngine {
    private let binaryURL: URL
    private let paths: AppPaths
    private let automaticMonitoring: Bool
    private var sessions: [UUID: EngineRuntime] = [:]
    private var failures: [UUID: MountSnapshot] = [:]
    private var busy: Set<UUID> = []
    private var disconnects: [UUID: Task<Void, Error>] = [:]
    private var monitor: Task<Void, Never>?

    public init(binaryURL: URL, paths: AppPaths = AppPaths(), automaticMonitoring: Bool = true) {
        self.binaryURL = binaryURL; self.paths = paths; self.automaticMonitoring = automaticMonitoring
    }
    deinit { monitor?.cancel() } // Child services deliberately survive app exit.
    public func activeIDs() -> [UUID] { sessions.keys.sorted { $0.uuidString < $1.uuidString } }
    public func hasSession(_ id: UUID) -> Bool { sessions[id] != nil }
    public func canReconnect(_ id: UUID) -> Bool {
        guard !busy.contains(id), disconnects[id] == nil else { return false }
        if let runtime = sessions[id], (!runtime.validJournal || Self.owned(runtime.record)) { return false }
        let url = paths.session(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        do {
            let record = try JSONDecoder().decode(EngineSession.self, from: Data(contentsOf: url))
            try validate(record)
            return record.id == id && !Self.owned(record)
        } catch { return false }
    }

    /// A recovered, dead, clean legacy session can yield to the offline engine.
    /// Live mounts, uncertain journals and unfinished jobs always keep ownership.
    func releaseForMigration(_ id: UUID) async throws {
        guard let runtime = sessions[id] else { return }
        guard disconnects[id] == nil, busy.insert(id).inserted else { throw HarborleafError.pending(L("旧连接仍在处理。")) }
        defer { busy.remove(id) }
        guard runtime.validJournal, !Self.owned(runtime.record), !Self.anyMount(runtime.record.mountPath),
              runtime.record.jobs.isEmpty, try await !pendingCache(id) else {
            throw HarborleafError.pending(L("旧会话、操作或缓存仍需保留，不能迁移。"))
        }
        sessions.removeValue(forKey: id)
    }

    public func connect(_ profile: ConnectionProfile, secret: ConnectionSecret) async throws {
        try profile.validate()
        try ProfileStore(paths: paths).validateMounts(try ProfileStore(paths: paths).load().filter { $0.id != profile.id } + [profile])
        guard disconnects[profile.id] == nil, busy.insert(profile.id).inserted else { throw HarborleafError.pending(L("该连接正在处理，请稍后重试。")) }
        defer { busy.remove(profile.id); startMonitor() }
        if let existing = sessions[profile.id], Self.owned(existing.record) {
            throw HarborleafError.pending(L("该连接已有仍活着的服务，请先断开。"))
        }
        let fingerprint = try Self.fingerprint(profile)
        let previous = try await Task.detached { () -> EngineSession? in
            let url = self.paths.session(profile.id)
            return FileManager.default.fileExists(atPath: url.path) ? try JSONDecoder().decode(EngineSession.self, from: Data(contentsOf: url)) : nil
        }.value
        var resumedMount: EngineSession?
        if let previous {
            try validate(previous)
            guard previous.id == profile.id else { throw HarborleafError.engine(L("会话 ID 校验失败。")) }
            guard !Self.owned(previous) else { throw HarborleafError.pending(L("已有该连接的服务；请先恢复或断开，避免两进程访问同一缓存。")) }
            if previous.fingerprint != fingerprint, try await pendingCache(profile.id) {
                throw HarborleafError.pending(L("远端设置已改变，但旧缓存仍有待写数据；请恢复原设置后写回。"))
            }
            if Self.mounted(previous) {
                guard previous.everMounted else { throw HarborleafError.pending(L("该路径存在未经确认的挂载，拒绝接管或卸载。")) }
                guard previous.fingerprint == fingerprint else {
                    throw HarborleafError.pending(L("上一次的连接还在。请把服务器设置改回原样后重新连接。"))
                }
                // A hard NFS client can wait forever for a dead service. Restore the same
                // endpoint and disk-backed handles before asking the client to detach.
                resumedMount = previous
            } else { try await unmount(previous) }
        }
        let mountPath = previous?.mountPath ?? paths.mount(profile).path
        guard resumedMount != nil || !Self.anyMount(mountPath) else {
            throw HarborleafError.pending(L("Finder 里的这个位置已经被别的磁盘占用了，请给连接换个名称再试。"))
        }
        let token = try Self.token()
        let nfsPort = try resumedMount?.nfsPort ?? Self.port()
        var record = EngineSession(id: profile.id, nfsPort: nfsPort, rcPort: try Self.port(), rcToken: token, rcUser: try Self.token(),
                                   mountPath: mountPath, binaryPath: binaryURL.resolvingSymlinksInPath().path,
                                   fingerprint: fingerprint, remote: profile.remote, readOnly: profile.readOnly)
        record.everMounted = resumedMount != nil
        while record.rcPort == record.nfsPort { record.rcPort = try Self.port() }
        let runtime = EngineRuntime(record); sessions[profile.id] = runtime; failures.removeValue(forKey: profile.id)
        do {
            try await Task.detached {
                try self.paths.prepare()
                try FileManager.default.createDirectory(at: self.paths.cache(profile.id), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                if resumedMount == nil {
                    try self.paths.prepareMountDirectory(record.mountPath, id: profile.id)
                }
            }.value
            try save(runtime)
            async let password = obscure(profile.usesOpenSSH ? "" : secret.password)
            async let passphrase = obscure(profile.usesOpenSSH ? "" : secret.keyPassphrase)
            let configuration = try await RemoteConfiguration.configurationInput(profile: profile, obscuredPassword: password, obscuredKeyPassphrase: passphrase)
            var environment: [String: String] = [:]
            if profile.usesOpenSSH {
                environment["SSH_ASKPASS_REQUIRE"] = "never"
                // ProxyCommand/Match helpers must see the user's PATH and common macOS
                // package locations even when the manager was launched from Finder.
                let inheritedPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
                environment["PATH"] = inheritedPath + ":/opt/homebrew/bin:/usr/local/bin"
            }
            environment["RCLONE_RC_USER"] = record.rcUser; environment["RCLONE_RC_PASS"] = token
            environment["RCLONE_RC_JOB_EXPIRE_DURATION"] = "168h"
            let preflight = try await ProcessRunner.run(executable: binaryURL, arguments: ["lsf", profile.remote, "--config", "/dev/stdin", "--dirs-only", "--max-depth", "1", "--contimeout", "5s", "--timeout", "10s", "--retries", "1", "--low-level-retries", "1"], environment: environment, input: configuration, seekableInput: true, timeout: 15)
            guard preflight.status == 0 else {
                // rclone's external SFTP transport discards ssh stderr. Obtain the actual
                // authentication/host-key error without reading or writing remote files.
                var detail = preflight.error
                if let ssh = profile.openSSH, profile.usesOpenSSH, !Task.isCancelled,
                   let diagnostic = try? await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ssh"),
                       arguments: ssh.arguments + ["-s", "sftp"], environment: environment, timeout: 12),
                   diagnostic.status != 0, !diagnostic.error.isEmpty {
                    detail = diagnostic.error + "\n" + detail
                }
                throw HarborleafError.engine(L("打不开服务器上的文件夹：\(detail)"))
            }
            let arguments = RemoteConfiguration.serveArguments(profile: profile, paths: paths, nfsPort: record.nfsPort, rcPort: record.rcPort)
            let launchRecord = record, launchEnvironment = environment, logURL = paths.log(profile.id), journalURL = paths.session(profile.id)
            let launched = try await Task.detached { () -> (Process, EngineSession, String?) in
                let fd = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, mode_t(0o600))
                guard fd >= 0 else { throw HarborleafError.engine(L("无法打开私有服务日志。")) }
                guard fchmod(fd, mode_t(0o600)) == 0 else { close(fd); throw HarborleafError.engine(L("无法保护服务日志。")) }
                let log = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? log.close() }
                let process = Process(); process.executableURL = self.binaryURL; process.arguments = arguments
                process.environment = ProcessRunner.cleanEnvironment(launchEnvironment)
                let input = try ProcessRunner.privateInput(configuration)
                defer { try? input.close() }
                process.standardInput = input; process.standardOutput = log; process.standardError = log
                try process.run()
                var started = launchRecord; started.pid = process.processIdentifier; started.processBirth = Self.birth(started.pid)
                do { try protectedAtomicWrite(JSONEncoder().encode(started), to: journalURL); return (process, started, nil) }
                catch { return (process, started, L("启动后的会话记录失败：\(error.localizedDescription)")) }
            }.value
            runtime.process = launched.0; runtime.record = launched.1; record = launched.1
            if let error = launched.2 { throw HarborleafError.engine(error) }
            let deadline = ProcessInfo.processInfo.systemUptime + 25
            var readinessError = L("服务未就绪")
            while ProcessInfo.processInfo.systemUptime < deadline {
                guard Self.owned(record) else { throw HarborleafError.engine(exitMessage(runtime)) }
                do {
                    try await record.rc.verify(pid: record.pid)
                    let _: RCVFSStats = try await record.rc.call("vfs/stats")
                    readinessError = ""; break
                } catch { readinessError = error.localizedDescription }
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            guard readinessError.isEmpty else { throw HarborleafError.engine(L("服务启动超时：\(readinessError)；服务和缓存已保留。")) }
            if resumedMount == nil || !Self.mounted(record) {
                try paths.prepareMountDirectory(record.mountPath, id: profile.id)
                try await MountUnmount.attach(mountPath: record.mountPath, port: record.nfsPort,
                                              source: "127.0.0.1:/") { Self.mounted(record) }
            }
            runtime.record.everMounted = true; runtime.record.phase = .mounted; runtime.record.message = L("已连接")
            try await record.rc.verify(pid: record.pid)
            let _: RCVFSStats = try await record.rc.call("vfs/stats")
            try save(runtime)
        } catch {
            fail(runtime, error)
            await cleanupFailedStartup(runtime)
            throw error
        }
    }

    public func disconnect(_ id: UUID, timeout: TimeInterval = 120) async throws {
        try await disconnect(id, timeout: timeout, confirmAdministratorRetry: nil)
    }

    func disconnect(_ id: UUID, timeout: TimeInterval, confirmAdministratorRetry: MountUnmount.ConfirmAdministratorRetry?) async throws {
        if let task = disconnects[id] { return try await MountEngine.awaitDisconnect(task) }
        let task = Task { try await self.disconnectOwned(id, timeout: timeout, confirmAdministratorRetry: confirmAdministratorRetry) }
        disconnects[id] = task
        defer { disconnects.removeValue(forKey: id) }
        try await MountEngine.awaitDisconnect(task)
    }

    func restoreMountedSession(_ id: UUID) async throws -> Bool {
        guard let runtime = sessions[id], Self.owned(runtime.record) else { return false }
        guard disconnects[id] == nil, busy.insert(id).inserted else {
            throw HarborleafError.pending(L("连接仍在执行操作。"))
        }
        defer { busy.remove(id) }
        let record = runtime.record
        try await record.rc.verify(pid: record.pid)
        if !Self.mounted(record) {
            try paths.prepareMountDirectory(record.mountPath, id: id)
            try await MountUnmount.attach(mountPath: record.mountPath, port: record.nfsPort,
                                          source: "127.0.0.1:/") { Self.mounted(record) }
        }
        runtime.record.detachedAt = nil
        runtime.record.phase = .mounted
        runtime.record.message = L("已连接")
        runtime.record.lastError = ""
        try save(runtime)
        return true
    }

    private func disconnectOwned(_ id: UUID, timeout: TimeInterval,
                                 confirmAdministratorRetry: MountUnmount.ConfirmAdministratorRetry?) async throws {
        guard let runtime = sessions[id] else { return }
        guard busy.insert(id).inserted else { throw HarborleafError.pending(L("连接仍在执行操作，请完成后重试断开。")) }
        defer { busy.remove(id) }
        do {
            try await unmount(runtime.record, confirmAdministratorRetry: confirmAdministratorRetry)
            runtime.record.detachedAt = runtime.record.detachedAt ?? Date()
            runtime.record.phase = .draining; runtime.record.message = L("已断开，正在上传剩下的修改"); try save(runtime)
            guard Self.owned(runtime.record) else {
                throw HarborleafError.pending(L("这个连接在后台停掉了。没上传的修改都还在，请点“重新连接”把它们传完。"))
            }
            let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
            var clean = 0
            while ProcessInfo.processInfo.systemUptime < deadline {
                let value = try await observe(runtime)
                let metadataPending = try await pendingCache(id)
                let jobsPending = try await pollJobs(runtime)
                if Date().timeIntervalSince(runtime.record.detachedAt!) >= 3 && !value.hasPendingWrites && value.queue.isEmpty && !metadataPending && !jobsPending {
                    clean += 1
                } else { clean = 0 }
                if clean >= 2 {
                    guard !Self.mounted(runtime.record) else { throw HarborleafError.pending(L("挂载重新出现，已保留服务。")) }
                    try await stop(runtime.record)
                    try FileManager.default.removeItem(at: paths.session(id))
                    sessions.removeValue(forKey: id); return
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            throw HarborleafError.pending(L("还有修改没上传完，所以没有断开。已下载的文件和没上传的修改都还在，可以等一会儿再点“断开连接”。"))
        } catch is CancellationError where Self.mounted(runtime.record) {
            throw CancellationError()
        } catch {
            if Self.mounted(runtime.record) { runtime.record.phase = .mounted }
            else if Self.owned(runtime.record) { runtime.record.phase = .draining }
            else { runtime.record.phase = .failed }
            runtime.record.message = error.localizedDescription; runtime.record.lastError = error.localizedDescription
            try? save(runtime); throw error
        }
    }

    public func snapshot(_ id: UUID) async -> MountSnapshot {
        guard let runtime = sessions[id] else { return failures[id] ?? MountSnapshot() }
        if !busy.contains(id) {
            busy.insert(id)
            do { _ = try await observe(runtime); _ = try await pollJobs(runtime) }
            catch { fail(runtime, error) }
            busy.remove(id)
        } else if Self.owned(runtime.record) {
            if let stats: RCCoreStats = try? await runtime.record.rc.call("core/stats"), sessions[id] === runtime {
                runtime.value.speed = stats.speed; runtime.value.bytesTransferred = stats.bytes
            }
        }
        guard sessions[id] === runtime else { return failures[id] ?? MountSnapshot() }
        var value = runtime.value
        value.phase = runtime.record.phase; value.message = runtime.record.message
        value.mountPath = runtime.record.mountPath; value.lastError = runtime.record.lastError
        return value
    }

    public func refresh(_ id: UUID) async throws {
        let runtime = try begin(id); defer { busy.remove(id) }
        do {
            try await verified(runtime)
            let job: RCJob = try await runtime.record.rc.call("vfs/refresh", parameters: ["recursive": "true", "_async": true])
            runtime.record.jobs.append(job.jobid); try save(runtime)
            try await awaitJob(runtime, job.jobid)
        } catch { fail(runtime, error); throw error }
    }

    public func retryUploads(_ id: UUID) async throws {
        let runtime = try begin(id); defer { busy.remove(id) }
        do {
            try await verified(runtime)
            let queue: RCQueue = try await runtime.record.rc.call("vfs/queue")
            for item in queue.queue {
                let _: RCEmpty = try await runtime.record.rc.call("vfs/queue-set-expiry", parameters: ["id": item.id, "expiry": 0])
            }
        } catch { fail(runtime, error); throw error }
    }

    /// Copies directory contents into the remote root; same-name files may be overwritten.
    public func upload(_ id: UUID, source: URL) async throws {
        let runtime = try begin(id); defer { busy.remove(id) }
        do {
            try await verified(runtime)
            guard runtime.record.readOnly == false else { throw HarborleafError.invalid(L("只读或未知权限的连接不能批量上传。")) }
            let snapshot = try await observe(runtime)
            guard snapshot.phase == .mounted else { throw HarborleafError.pending(L("请先点“连接”，连上后再上传。")) }
            guard !snapshot.hasPendingWrites, snapshot.queue.isEmpty, try await !pendingCache(id), runtime.record.jobs.isEmpty else {
                throw HarborleafError.pending(L("还有修改正在上传，请等它们传完再上传新的文件。"))
            }
            let isDirectory = try await Task.detached { try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }.value
            let parameters: [String: Any] = isDirectory
                ? ["srcFs": source.path, "dstFs": runtime.record.remote, "_async": true]
                : ["srcFs": source.deletingLastPathComponent().path, "srcRemote": source.lastPathComponent,
                   "dstFs": runtime.record.remote, "dstRemote": source.lastPathComponent, "_async": true]
            let job: RCJob = try await runtime.record.rc.call(isDirectory ? "sync/copy" : "operations/copyfile", parameters: parameters)
            runtime.record.jobs.append(job.jobid); try save(runtime)
            try await awaitJob(runtime, job.jobid)
            let refresh: RCJob = try await runtime.record.rc.call("vfs/refresh", parameters: ["recursive": "true", "_async": true])
            runtime.record.jobs.append(refresh.jobid); try save(runtime); try await awaitJob(runtime, refresh.jobid)
        } catch { fail(runtime, error); throw error }
    }

    public func recover(_ profiles: [ConnectionProfile]) async {
        for profile in profiles where !busy.contains(profile.id) {
            busy.insert(profile.id)
            defer { busy.remove(profile.id) }
            guard sessions[profile.id] == nil else { continue }
            do {
                let url = paths.session(profile.id)
                let record = try await Task.detached { () -> EngineSession? in
                    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                    return try JSONDecoder().decode(EngineSession.self, from: Data(contentsOf: url))
                }.value
                guard var record else { continue }
                try validate(record)
                guard record.id == profile.id else { throw HarborleafError.engine(L("会话 ID 校验失败。")) }
                if record.readOnly == nil { record.readOnly = profile.readOnly }
                let runtime = EngineRuntime(record); sessions[profile.id] = runtime
                do {
                    guard record.fingerprint == (try Self.fingerprint(profile)) else { throw HarborleafError.pending(L("会话对应的远端设置已改变，请恢复原设置后处理缓存。")) }
                    if Self.owned(record) {
                        try await verified(runtime)
                        _ = try await observe(runtime); _ = try await pollJobs(runtime)
                    } else {
                        throw HarborleafError.pending(L("这个连接在后台停掉了。已下载的文件和没上传的修改都还在，请点“重新连接”。"))
                    }
                } catch { fail(runtime, error) }
            } catch {
                // Never overwrite an unreadable journal or start a competing server.
                sessions[profile.id] = EngineRuntime(EngineSession(id: profile.id, nfsPort: 0, rcPort: 0, rcToken: "", mountPath: paths.mount(profile).path,
                    binaryPath: binaryURL.path, fingerprint: "", remote: profile.remote, phase: .failed, message: error.localizedDescription, lastError: error.localizedDescription))
                sessions[profile.id]?.validJournal = false
            }
        }
        startMonitor()
    }

    private func observe(_ runtime: EngineRuntime) async throws -> MountSnapshot {
        try await verified(runtime)
        async let vfs: RCVFSStats = runtime.record.rc.call("vfs/stats")
        async let stats: RCCoreStats = runtime.record.rc.call("core/stats")
        async let queue: RCQueue = runtime.record.rc.call("vfs/queue")
        let (disk, core, items) = try await (vfs.diskCache, stats, queue.queue)
        if let error = core.lastError, !error.isEmpty { runtime.record.lastError = error }
        let mounted = Self.mounted(runtime.record)
        if mounted {
            runtime.record.everMounted = true; runtime.record.phase = .mounted
        } else if runtime.record.everMounted || runtime.record.detachedAt != nil {
            runtime.record.detachedAt = runtime.record.detachedAt ?? Date(); runtime.record.phase = .draining
        }
        runtime.value = MountSnapshot(phase: runtime.record.phase, message: runtime.record.message, mountPath: runtime.record.mountPath,
            bytesUsed: disk.bytesUsed, queued: disk.uploadsQueued, uploading: disk.uploadsInProgress, errors: disk.erroredFiles,
            outOfSpace: disk.outOfSpace, speed: core.speed, bytesTransferred: core.bytes, queue: items, lastError: runtime.record.lastError)
        try save(runtime)
        return runtime.value
    }

    private func verified(_ runtime: EngineRuntime) async throws {
        guard Self.owned(runtime.record) else { throw HarborleafError.engine(exitMessage(runtime)) }
        try await runtime.record.rc.verify(pid: runtime.record.pid)
    }
    private func begin(_ id: UUID) throws -> EngineRuntime {
        guard let runtime = sessions[id] else { throw HarborleafError.unavailable(L("连接不存在。")) }
        guard disconnects[id] == nil, busy.insert(id).inserted else { throw HarborleafError.pending(L("该连接正在执行操作。")) }
        return runtime
    }
    private func awaitJob(_ runtime: EngineRuntime, _ id: Int64) async throws {
        while true {
            try Task.checkCancellation(); try await verified(runtime)
            let status: RCJobStatus = try await runtime.record.rc.call("job/status", parameters: ["jobid": id])
            if status.finished {
                runtime.record.jobs.removeAll { $0 == id }; try save(runtime)
                guard status.success else { throw HarborleafError.engine(L("服务器没有完成这个操作：\(status.error)")) }
                if let output = status.output, let result = output.result, let failure = result.values.first(where: { $0 != "OK" }) {
                    throw HarborleafError.engine(L("目录刷新失败：\(failure)"))
                }
                return
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }
    private func pollJobs(_ runtime: EngineRuntime) async throws -> Bool {
        for id in runtime.record.jobs {
            let status: RCJobStatus = try await runtime.record.rc.call("job/status", parameters: ["jobid": id])
            if status.finished {
                runtime.record.jobs.removeAll { $0 == id }
                if !status.success { runtime.record.lastError = L("服务器没有完成这个操作：\(status.error)"); runtime.record.message = runtime.record.lastError }
                try save(runtime)
            }
        }
        return !runtime.record.jobs.isEmpty
    }
    private func pendingCache(_ id: UUID) async throws -> Bool {
        let cache = paths.cache(id)
        return try await Task.detached { try CacheInspector.hasPendingWrites(in: cache) }.value
    }
    private func obscure(_ secret: String) async throws -> String {
        guard !secret.isEmpty else { return "" }
        let output = try await ProcessRunner.run(executable: binaryURL, arguments: ["obscure", "-"], input: Data(secret.utf8))
        guard output.status == 0 else { throw HarborleafError.engine(L("rclone 密码混淆失败（状态 \(output.status)）：\(output.error)")) }
        return output.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func unmount(_ record: EngineSession, confirmAdministratorRetry: MountUnmount.ConfirmAdministratorRetry? = nil) async throws {
        guard Self.mounted(record) else {
            guard !Self.anyMount(record.mountPath) else { throw HarborleafError.pending(L("挂载路径被其他卷使用，拒绝卸载。")) }
            return
        }
        try await MountUnmount.unmount(mountPath: record.mountPath, isMounted: { Self.anyMount(record.mountPath) },
                                       ownedDevice: { Self.mountedDevice(record.mountPath) },
                                       confirmAdministratorRetry: record.everMounted ? confirmAdministratorRetry : nil)
    }
    private func stop(_ record: EngineSession) async throws {
        guard Self.owned(record) else { throw HarborleafError.engine(L("停止前服务身份已改变，拒绝发送信号。")) }
        kill(record.pid, SIGTERM)
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while Self.owned(record), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        guard !Self.owned(record) else { throw HarborleafError.pending(L("写回已排空，但服务尚未退出；会话保留，可再次断开。")) }
    }
    private func save(_ runtime: EngineRuntime) throws {
        guard runtime.validJournal else { throw HarborleafError.engine(L("原会话记录无法校验，已保留原文件。")) }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(runtime.record)
        guard data != runtime.lastSavedData else { return }
        try protectedAtomicWrite(data, to: paths.session(runtime.record.id)); runtime.lastSavedData = data
    }
    private func fail(_ runtime: EngineRuntime, _ error: Error) {
        runtime.record.phase = .failed; runtime.record.message = error.localizedDescription; runtime.record.lastError = error.localizedDescription
        try? save(runtime)
    }
    private func cleanupFailedStartup(_ runtime: EngineRuntime) async {
        let record = runtime.record
        guard !record.everMounted, !Self.anyMount(record.mountPath), record.jobs.isEmpty else { return }
        do {
            guard try await !pendingCache(record.id) else { return }
            if Self.owned(record) { try await stop(record) }
            guard !Self.owned(record), !Self.anyMount(record.mountPath), try await !pendingCache(record.id) else { return }
            failures[record.id] = MountSnapshot(phase: .failed, message: runtime.record.message, mountPath: record.mountPath, lastError: runtime.record.lastError)
            if FileManager.default.fileExists(atPath: paths.session(record.id).path) { try FileManager.default.removeItem(at: paths.session(record.id)) }
            sessions.removeValue(forKey: record.id)
        } catch {
            runtime.record.message += L("；未能清理启动会话：\(error.localizedDescription)")
            try? save(runtime)
        }
    }
    private func exitMessage(_ runtime: EngineRuntime) -> String {
        if let process = runtime.process, !process.isRunning { return L("rclone 服务已退出（状态 \(process.terminationStatus)）；缓存及日志已保留。") }
        return L("rclone 服务已退出或 PID 身份改变；缓存及日志已保留。")
    }
    private func validate(_ record: EngineSession) throws {
        guard paths.validSessionMountPath(record.mountPath, id: record.id),
              Self.compatibleBinary(record.binaryPath, with: binaryURL),
              record.engineVersion == nil || record.engineVersion == 1,
              record.nfsPort > 0, record.rcPort > 0, record.nfsPort != record.rcPort, record.rcToken.count >= 32 else { throw HarborleafError.engine(L("会话路径或端口校验失败，拒绝接管。")) }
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
        for id in activeIDs() where !busy.contains(id) {
            let value = await snapshot(id)
            if value.phase == .draining, disconnects[id] == nil {
                Task { [weak self] in try? await self?.disconnect(id) }
            }
        }
    }
    static func fingerprint(_ profile: ConnectionProfile) throws -> String {
        var identity = profile; identity.name = ""; identity.autoConnect = false; identity.performance = .balanced; identity.cacheGiB = 20; identity.directoryCacheSeconds = 30
        identity.engineVersion = nil
        identity.mountName = nil; identity.localMountPath = nil
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return SHA256.hash(data: try encoder.encode(identity)).map { String(format: "%02x", $0) }.joined()
    }
    static func token() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw HarborleafError.engine(L("无法生成 RC 认证令牌。")) }
        return Data(bytes).base64EncodedString()
    }
    static func port() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HarborleafError.engine(L("无法分配端口。")) }; defer { close(fd) }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard result == 0, withUnsafeMutablePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }) == 0 else { throw HarborleafError.engine(L("无法取得随机端口。")) }
        return UInt16(bigEndian: address.sin_port)
    }
    static func birth(_ pid: Int32) -> String {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size else { return "" }
        return "\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
    }
    static func owned(_ record: EngineSession) -> Bool {
        owned(pid: record.pid, birth: record.processBirth, binaryPath: record.binaryPath)
    }
    static func owned(pid: Int32, birth processBirth: String, binaryPath: String) -> Bool {
        guard pid > 0, !processBirth.isEmpty, birth(pid) == processBirth else { return false }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let processPath = String(cString: buffer)
        if processPath == binaryPath { return true }
        // Foundation preserves aliases such as /tmp; proc_pidpath can return
        // /private/tmp for the same executable. Do not weaken the PID/birth check.
        guard let ownedPath = realpath(binaryPath, nil) else { return false }
        defer { free(ownedPath) }
        guard let actualPath = realpath(processPath, nil) else { return false }
        defer { free(actualPath) }
        return strcmp(ownedPath, actualPath) == 0
    }
    // Only accept the known bundle relocation within the same installed app.
    static func compatibleBinary(_ recorded: String, with binary: URL) -> Bool {
        let expected = binary.resolvingSymlinksInPath().path
        if recorded == expected { return true }
        let old = URL(fileURLWithPath: recorded, isDirectory: false), new = URL(fileURLWithPath: expected, isDirectory: false)
        guard old.lastPathComponent == "rclone", new.lastPathComponent == "rclone",
              Set([old.deletingLastPathComponent().lastPathComponent, new.deletingLastPathComponent().lastPathComponent]) == Set(["Service", "Resources"]) else { return false }
        let contents = old.deletingLastPathComponent().deletingLastPathComponent()
        return contents.path == new.deletingLastPathComponent().deletingLastPathComponent().path && contents.lastPathComponent == "Contents" && contents.path.hasPrefix("/Applications/")
    }
    private static let mountLock = NSLock()
    private static func mountEntries() -> [(path: String, source: String, filesystem: String, device: UInt32)] {
        mountLock.lock(); defer { mountLock.unlock() }
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&entries, MNT_NOWAIT)
        guard count > 0, let entries else { return [] }
        return (0..<Int(count)).map { index in
            var entry = entries[index]
            func text<T>(_ field: inout T) -> String { withUnsafePointer(to: &field) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) } } }
            return (text(&entry.f_mntonname), text(&entry.f_mntfromname), text(&entry.f_fstypename), UInt32(bitPattern: entry.f_fsid.val.0))
        }
    }
    static func mounted(_ record: EngineSession) -> Bool { mounted(record.mountPath) }
    static func mounted(_ path: String, exportName: String? = nil) -> Bool {
        mountedDevice(path, exportName: exportName) != nil
    }
    static func mountedDevice(_ path: String, exportName: String? = nil) -> UInt32? {
        // Authorization stays exact; the broader safety comparison below
        // must never authorize adoption of a different kernel mount.
        mountEntries().first { matchesMountedPath(path, kernelPath: $0.path, source: $0.source, filesystem: $0.filesystem, exportName: exportName) }?.device
    }
    static func matchesMountedPath(_ path: String, kernelPath: String, source: String, filesystem: String, exportName: String?) -> Bool {
        path == kernelPath && NFSExportName.matches(source: source, filesystem: filesystem, exportName: exportName)
    }
    static func mountLocations() -> [(path: String, filesystem: String)] {
        mountEntries().map { (path: $0.0, filesystem: $0.2) }
    }
    static func anyMount(_ path: String) -> Bool { mountEntries().contains { MountPathSafety.samePath($0.0, path) } }
    static func hasNFSMountAncestor(_ path: String) -> Bool {
        return mountEntries().contains {
            $0.2 == "nfs" && !MountPathSafety.samePath(path, $0.0) && MountPathSafety.isSameOrDescendant(path, of: $0.0)
        }
    }
    static func hasMountConflict(_ path: String) -> Bool {
        mountEntries().contains { MountPathSafety.isSameOrDescendant($0.0, of: path) }
    }
}
