import Foundation
import Darwin

public struct ProcessOutput: Sendable {
    public let output: String
    public let error: String
    public let status: Int32
    public init(output: String, error: String, status: Int32) {
        self.output = output; self.error = error; self.status = status
    }
}

public enum ProcessRunner {
    static func privateInput(_ data: Data) throws -> FileHandle {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("input")
        let descriptor = open(url.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw HarborleafError.engine(L("无法创建私有配置描述符。")) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            guard unlink(url.path) == 0 else { throw HarborleafError.engine(L("无法移除临时配置路径。")) }
            try handle.write(contentsOf: data); try handle.seek(toOffset: 0)
            return handle
        } catch { try? handle.close(); throw error }
    }
    /// Never allow an inherited rclone setting to override this connection.
    static func cleanEnvironment(_ overrides: [String: String]) -> [String: String] {
        var result = ProcessInfo.processInfo.environment.filter { !$0.key.uppercased().hasPrefix("RCLONE_") }
        result.merge(overrides) { _, new in new }
        result["PATH"] = overrides["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return result
    }

    /// `isolatedEnvironment` passes exactly `environment` to the child, for tools
    /// whose behavior must not depend on how this process was launched.
    /// `errorProgress` receives standard error as it grows; the complete text is
    /// still returned at exit.
    /// `killTree` also stops every process the child started when the run times
    /// out or is cancelled, for tools such as Node launchers whose real work
    /// happens in a grandchild that would otherwise outlive the call.
    public static func run(executable: URL, arguments: [String], environment: [String: String] = [:],
                           input: Data? = nil, seekableInput: Bool = false, timeout: TimeInterval = 30,
                           isolatedEnvironment: Bool = false, currentDirectory: URL? = nil, killTree: Bool = false,
                           errorProgress: (@Sendable (String) -> Void)? = nil) async throws -> ProcessOutput {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .utility) {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            // Regular files avoid both pipe-buffer deadlocks and inherited-pipe EOF hangs.
            func outputHandle(_ name: String) throws -> FileHandle {
                let url = directory.appendingPathComponent(name)
                guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                                     attributes: [.posixPermissions: 0o600]) else {
                    throw HarborleafError.engine(L("无法创建进程输出文件。"))
                }
                return try FileHandle(forWritingTo: url)
            }
            let stdout = try outputHandle("stdout"), stderr = try outputHandle("stderr")
            defer { try? stdout.close(); try? stderr.close() }
            let process = Process(), stdin = Pipe()
            let configInput = seekableInput ? try privateInput(input ?? Data()) : nil
            defer { try? configInput?.close() }
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            process.executableURL = executable; process.arguments = arguments
            process.environment = isolatedEnvironment ? environment : cleanEnvironment(environment)
            if let currentDirectory { process.currentDirectoryURL = currentDirectory }
            process.standardOutput = stdout; process.standardError = stderr
            process.standardInput = configInput ?? stdin
            try Task.checkCancellation()
            try process.run()
            // The input remains in memory and is sent only through stdin.
            DispatchQueue.global(qos: .utility).async {
                if !seekableInput, let input { try? stdin.fileHandleForWriting.write(contentsOf: input) }
                try? stdin.fileHandleForWriting.close()
            }
            let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
            var expired = false
            let errorReader = errorProgress == nil ? nil : try? FileHandle(forReadingFrom: directory.appendingPathComponent("stderr"))
            defer { try? errorReader?.close() }
            func reportErrorProgress() {
                if let errorReader, let errorProgress, let data = try? errorReader.readToEnd(), !data.isEmpty {
                    errorProgress(String(decoding: data, as: UTF8.self))
                }
            }
            var nextProgress = ProcessInfo.processInfo.systemUptime
            while process.isRunning {
                if errorReader != nil, ProcessInfo.processInfo.systemUptime >= nextProgress {
                    nextProgress = ProcessInfo.processInfo.systemUptime + 0.5
                    reportErrorProgress()
                }
                if Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline {
                    expired = true
                    let pid = process.processIdentifier
                    // Listed before the child is signalled: once it exits, its
                    // children move to launchd and can no longer be found from it.
                    let tree = killTree ? descendants(of: [pid]) : []
                    let ownGroup = killTree && getpgid(pid) == pid
                    process.terminate()
                    for child in tree { kill(child, SIGTERM) }
                    if ownGroup { kill(-pid, SIGTERM) }
                    let grace = ProcessInfo.processInfo.systemUptime + 1
                    while (process.isRunning || tree.contains(where: isAlive)) && ProcessInfo.processInfo.systemUptime < grace {
                        await pause()
                    }
                    if killTree {
                        // Anything started during the grace period hangs below a survivor.
                        let survivors = tree.filter(isAlive)
                        let late = descendants(of: survivors + (process.isRunning ? [pid] : []))
                        for child in Set(survivors + late) { kill(child, SIGKILL) }
                        if ownGroup { kill(-pid, SIGKILL) }
                    }
                    if process.isRunning { kill(pid, SIGKILL) }
                    break
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            // Foundation reaps its child; waitUntilExit can hang after an async thread hop.
            if expired {
                let reapDeadline = ProcessInfo.processInfo.systemUptime + 0.5
                while process.isRunning && ProcessInfo.processInfo.systemUptime < reapDeadline { await pause() }
            }
            try? stdin.fileHandleForReading.close()
            reportErrorProgress()
            try Task.checkCancellation()
            if expired { throw HarborleafError.engine(L("进程执行超时或已取消，已停止该子进程。")) }
            let output = try Data(contentsOf: directory.appendingPathComponent("stdout"))
            let error = try Data(contentsOf: directory.appendingPathComponent("stderr"))
            return ProcessOutput(output: String(decoding: output, as: UTF8.self),
                                 error: String(decoding: error, as: UTF8.self), status: process.terminationStatus)
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }
    private static func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// Every process below `roots`, from one snapshot of the process table.
    static func descendants(of roots: [pid_t]) -> [pid_t] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        // Room for processes started between the two calls.
        size += size / 8
        var table = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
        guard sysctl(&mib, u_int(mib.count), &table, &size, nil, 0) == 0 else { return [] }
        var children: [pid_t: [pid_t]] = [:]
        for entry in table.prefix(size / MemoryLayout<kinfo_proc>.stride) {
            children[entry.kp_eproc.e_ppid, default: []].append(entry.kp_proc.p_pid)
        }
        var result: [pid_t] = [], queue = roots.filter { $0 > 1 }, seen = Set(queue)
        while let next = queue.popLast() {
            for child in children[next] ?? [] where child > 1 && seen.insert(child).inserted {
                result.append(child); queue.append(child)
            }
        }
        return result
    }

    private static func pause() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.02) { continuation.resume() }
        }
    }
}
