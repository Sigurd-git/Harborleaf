import Foundation
import CryptoKit
import Darwin
import HarborleafCore

private let fixtureUser = "harborleaf-test"
private let fixturePassword = "local-fixture-only"

private struct FixtureConditions {
    var delayMilliseconds: Double?
    var rateKiBPerSecond: Double?

    init(arguments: [String]) throws {
        let flags = Set(["--all", "--quick", "--many-small-files", "--throughput", "--durable-save", "--performance-only"] + RemoteProtocol.allCases.map(\.rawValue))
        var index = 0
        while index < arguments.count {
            let flag = arguments[index]
            if flag == "--delay-ms" || flag == "--rate-kib" {
                guard index + 1 < arguments.count, let value = Double(arguments[index + 1]), value.isFinite, value >= 0 else {
                    throw HarborleafError.invalid("\(flag) 需要非负有限数值。")
                }
                if flag == "--delay-ms" {
                    guard value <= 5000, delayMilliseconds == nil else { throw HarborleafError.invalid("--delay-ms 仅可指定一次，范围为 0...5000。") }
                    delayMilliseconds = value
                } else {
                    guard rateKiBPerSecond == nil else { throw HarborleafError.invalid("--rate-kib 仅可指定一次。") }
                    rateKiBPerSecond = value
                }
                index += 2
            } else {
                guard flags.contains(flag) else { throw HarborleafError.invalid("未知参数：\(flag)") }
                index += 1
            }
        }
    }

    private func argument(_ value: Double) -> String {
        let text = String(value == 0 ? 0 : value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }
    var arguments: [String] {
        var values: [String] = []
        if let delayMilliseconds { values += ["--delay-ms", argument(delayMilliseconds)] }
        if let rateKiBPerSecond { values += ["--rate-kib", argument(rateKiBPerSecond)] }
        return values
    }
    var reportSuffix: String {
        (delayMilliseconds.map { "-delay-" + argument($0) + "ms" } ?? "") +
            (rateKiBPerSecond.map { "-rate-" + argument($0) + "kib" } ?? "")
    }
}

private struct CheckResult: Codable {
    var protocolName: String
    var performanceMode: String
    var checks: [String]
    var smallFileCount: Int
    var smallFileBytes: Int
    var smallFileSaveSeconds: Double
    var smallFileRemoteCommitSeconds: Double
    var directBatchUploadSeconds: Double
    var directoryColdMilliseconds: Double
    var directoryWarmP95Milliseconds: Double
    var largeFileMiB: Int
    var largeFileColdMiBPerSecond: Double
    var largeFileWarmMiBPerSecond: Double
    // Optional fields are omitted from historical/default reports.
    var smallFileSaveMethod: String? = nil
    var smallFilePayloadSchema: String? = nil
    var smallFilePayloadPreparationSeconds: Double? = nil
    var smallFileRemoteSyncSeconds: Double? = nil
}

private struct Report: Codable {
    let date: String
    let machine: String
    let engineVersion: String
    let serverImplementations: [String]
    let scope: String
    var results: [CheckResult]
    var fixtureDelayMilliseconds: Double? = nil
    var fixtureRateKiBPerSecond: Double? = nil
}

private struct PerformanceCheckpoint: Codable {
    let date: String
    let scope: String
    let cleanQueueVerified: Bool
    let normalUnmountCompleted: Bool
    let result: CheckResult
    var fixtureDelayMilliseconds: Double? = nil
    var fixtureRateKiBPerSecond: Double? = nil
}

private final class Fixture {
    let kind: RemoteProtocol
    let directory: URL
    let port: UInt16
    let repository: URL
    let conditions: FixtureConditions
    private var process: Process?
    private var serverPID: Int32?
    private var logHandle: FileHandle?
    private var statsRun = 0
    var root: URL { directory.appendingPathComponent("remote") }
    var ready: URL { directory.appendingPathComponent("ready.json") }
    var stats: URL { directory.appendingPathComponent("requests.json") }

    init(kind: RemoteProtocol, directory: URL, repository: URL, conditions: FixtureConditions) throws {
        self.kind = kind; self.directory = directory; self.repository = repository
        self.conditions = conditions
        self.port = try randomPort()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func start() async throws {
        try? FileManager.default.removeItem(at: ready)
        try? FileManager.default.removeItem(at: stats)
        statsRun += 1
        let uvPath = ProcessInfo.processInfo.environment["HARBORLEAF_UV"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/uv").path
        let launched = Process()
        launched.executableURL = URL(fileURLWithPath: uvPath)
        launched.currentDirectoryURL = repository
        launched.arguments = ["run", "--no-sync", "python", "scripts/protocol-fixture.py", kind.rawValue,
                              "--root", root.path, "--port", String(port), "--ready", ready.path,
                              "--stats", stats.path,
                              "--key", directory.appendingPathComponent("host-key").path] + conditions.arguments
        let log = directory.appendingPathComponent("fixture.log")
        FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        logHandle = try FileHandle(forWritingTo: log)
        launched.standardOutput = logHandle; launched.standardError = logHandle
        try launched.run(); process = launched
        for _ in 0..<200 {
            if let data = try? Data(contentsOf: ready), let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let pid = info["pid"] as? Int {
                serverPID = Int32(pid)
                return
            }
            if !launched.isRunning { throw HarborleafError.engine("测试服务器启动失败：\(log.path)") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw HarborleafError.engine("测试服务器启动超时：\(log.path)")
    }
    func stop() async {
        if let pid = serverPID { kill(pid, SIGTERM) }
        if let process {
            for _ in 0..<100 where process.isRunning { try? await Task.sleep(nanoseconds: 20_000_000) }
            if process.isRunning {
                process.terminate()
                // Let the fixture's signal handler flush its final atomic counters.
                for _ in 0..<100 where process.isRunning { try? await Task.sleep(nanoseconds: 20_000_000) }
            }
        }
        if process != nil {
            let partial = process?.isRunning == true
            let archive = directory.appendingPathComponent(String(format: "requests-run-%03d", statsRun) + (partial ? "-partial.json" : ".json"))
            do {
                try protectedAtomicWrite(Data(contentsOf: stats), to: archive)
                print("[\(kind.title)] Fixture request counters\(partial ? " (exit not confirmed)" : ""): \(archive.path)")
            } catch {
                fputs("Cannot preserve fixture request counters: \(error.localizedDescription)\n", stderr)
            }
        }
        process = nil; serverPID = nil
        try? logHandle?.close(); logHandle = nil
    }
    func profile(mode: PerformanceMode) async throws -> ConnectionProfile {
        let scheme = kind == .webdav ? "http" : kind.rawValue
        var profile = ConnectionProfile(name: "Test \(kind.title)", kind: kind,
            endpoint: "\(scheme)://127.0.0.1:\(port)" + (kind == .webdav ? "/" : ""), username: fixtureUser,
            performance: mode, cacheGiB: 2, directoryCacheSeconds: 30)
        if kind == .sftp {
            let scan = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ssh-keyscan"),
                arguments: ["-T", "5", "-p", String(port), "127.0.0.1"])
            let keys = scan.output.split(separator: "\n").filter { !$0.hasPrefix("#") }.compactMap { line -> String? in
                let columns = line.split(separator: " ")
                return columns.count >= 3 ? String(columns[1]) + " " + String(columns[2]) : nil
            }
            guard !keys.isEmpty else { throw HarborleafError.engine("测试 SSH 主机密钥扫描失败。") }
            profile.hostKeys = keys.joined(separator: ",")
        }
        return profile
    }
}

@main
private struct CheckMain {
    static func main() async {
        setbuf(stdout, nil)
        let repository = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        #if arch(arm64)
        let engineArchitecture = "arm64"
        #else
        let engineArchitecture = "amd64"
        #endif
        let binary = repository.appendingPathComponent("Vendor/rclone/\(engineArchitecture)/rclone")
        let args = Array(CommandLine.arguments.dropFirst())
        let usage = "harborleaf-check [webdav|ftp|sftp|--all] [--quick|--many-small-files] [--throughput] [--durable-save] [--performance-only] [--delay-ms N] [--rate-kib N]"
        if args.contains("--help") || args.contains("-h") {
            print("用法：\(usage)")
            print("--durable-save：提前准备 4 KiB payload 与路径，顺序 write/fsync；报告另存为 *-durable-save.json。")
            print("默认保留并发 Data.write 和原报告字段；目录及大文件 first/warm 计时不变。")
            print("--performance-only：完成性能、远端字节和清空队列核对后普通卸载，跳过 outage/crash/只读专项；性能结束先保留 checkpoint JSON。")
            print("--delay-ms：每次 fixture 请求／命令延迟，0...5000 毫秒；--rate-kib：每次传输限速，非负有限 KiB/s，0 为不限速。")
            print("显式指定延迟／限速时报告追加 -delay-Nms／-rate-Nkib，不覆盖原基线。")
            return
        }
        let kinds = RemoteProtocol.allCases.filter { args.isEmpty || args.contains($0.rawValue) || args.contains("--all") }
        let mode: PerformanceMode = args.contains("--throughput") ? .throughput : .balanced
        let count = args.contains("--many-small-files") ? 4096 : (args.contains("--quick") ? 32 : 256)
        let durableSave = args.contains("--durable-save")
        let performanceOnly = args.contains("--performance-only")
        let root = repository.appendingPathComponent(".test-work/integration-" + UUID().uuidString)
        do {
            let conditions = try FixtureConditions(arguments: args)
            guard !kinds.isEmpty else { throw HarborleafError.invalid("用法：\(usage)") }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var results: [CheckResult] = []
            for kind in kinds {
                let result = try await check(kind: kind, repository: repository, binary: binary, root: root, mode: mode, count: count, durableSave: durableSave, performanceOnly: performanceOnly, conditions: conditions)
                results.append(result)
            }
            let version = try await ProcessRunner.run(executable: binary, arguments: ["version"])
            let report = Report(date: ISO8601DateFormatter().string(from: Date()), machine: "Apple Silicon macOS (local loopback)",
                engineVersion: version.output.split(separator: "\n").first.map(String.init) ?? "unknown",
                serverImplementations: ["WsgiDAV + Cheroot", "pyftpdlib", "AsyncSSH"],
                scope: "Independent local servers; real system NFS mounts. Warm reads include OS and VFS caches. Not a WAN benchmark or a comparison with the third-party client." +
                    (durableSave ? " Durable save: prebuilt indexed payloads and paths; sequential POSIX write/fsync, matching the offline check. smallFileSaveSeconds measures local durable writes only; smallFileRemoteSyncSeconds measures the subsequent remote byte verification and clean-queue wait; smallFileRemoteCommitSeconds retains total elapsed time from local save start. directBatchUploadSeconds includes remote byte verification and a clean queue." : "") +
                    (performanceOnly ? " Performance-only: remote bytes and a clean queue verified, then normal unmount; outage, busy-unmount, worker-crash recovery and read-only checks are skipped. Batch timing includes remote verification and a clean queue." : ""), results: results,
                fixtureDelayMilliseconds: conditions.delayMilliseconds, fixtureRateKiBPerSecond: conditions.rateKiBPerSecond)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let scaleSuffix = count > 256 ? "-\(count)" : (count <= 32 ? "-quick" : "")
            let protocolSuffix = kinds.count == 1 ? "-" + kinds[0].rawValue : ""
            let saveSuffix = durableSave ? "-durable-save" : ""
            let suiteSuffix = performanceOnly ? "-performance-only" : ""
            let reportURL = repository.appendingPathComponent("docs/validation-\(mode.rawValue)\(protocolSuffix)\(scaleSuffix)\(saveSuffix)\(suiteSuffix)\(conditions.reportSuffix).json")
            try encoder.encode(report).write(to: reportURL, options: .atomic)
            print("PASS: \(results.count) protocols; report: \(reportURL.path)")
            print("Fixture data/logs retained for inspection: \(root.path)")
        } catch {
            fputs("FAIL: \(error.localizedDescription)\nArtifacts: \(root.path)\n", stderr)
            exit(1)
        }
    }

    private static func check(kind: RemoteProtocol, repository: URL, binary: URL, root: URL,
                              mode: PerformanceMode, count: Int, durableSave: Bool, performanceOnly: Bool, conditions: FixtureConditions) async throws -> CheckResult {
        let directory = root.appendingPathComponent(kind.rawValue)
        let fixture = try Fixture(kind: kind, directory: directory, repository: repository, conditions: conditions)
        let paths = AppPaths(root: directory.appendingPathComponent("app"), mounts: directory.appendingPathComponent("mounts"))
        var engine = MountEngine(binaryURL: binary, paths: paths, automaticMonitoring: false)
        var profile: ConnectionProfile?
        do {
            print("[\(kind.title)] Starting independent server and real NFS mount…")
            try await fixture.start()
            let selected = try await fixture.profile(mode: mode); profile = selected
            let largeMiB = count <= 32 ? 8 : 64
            let large = Data((0..<(largeMiB * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 17) })
            try large.write(to: fixture.root.appendingPathComponent("large.bin"))
            let initial = Data("initial document content\n".utf8)
            try initial.write(to: fixture.root.appendingPathComponent("文档.txt"))
            let browseFolder = fixture.root.appendingPathComponent("browse-files")
            try FileManager.default.createDirectory(at: browseFolder, withIntermediateDirectories: false)
            for index in 0..<count {
                try Data(repeating: 0x42, count: 4096).write(to: browseFolder.appendingPathComponent(String(format: "%05d.txt", index)))
            }
            var rejected = selected; rejected.id = UUID(); rejected.name = "Invalid credentials"
            var authenticationRejected = false
            do { try await engine.connect(rejected, secret: ConnectionSecret(password: "deliberately-wrong-password")) }
            catch { authenticationRejected = true }
            guard authenticationRejected, !(await engine.hasSession(rejected.id)) else {
                try? await engine.disconnect(rejected.id)
                throw HarborleafError.engine("错误凭据未被拒绝，或留下了活动服务。")
            }
            if kind == .sftp {
                let wrongKey = directory.appendingPathComponent("wrong-host-key")
                let generated = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
                    arguments: ["-q", "-t", "ed25519", "-N", "", "-f", wrongKey.path])
                guard generated.status == 0 else { throw HarborleafError.engine("测试主机密钥生成失败。") }
                let fields = try String(contentsOf: wrongKey.appendingPathExtension("pub"), encoding: .utf8).split(separator: " ")
                var mismatched = selected; mismatched.id = UUID(); mismatched.hostKeys = fields.prefix(2).joined(separator: " ")
                var trustRejected = false
                do { try await engine.connect(mismatched, secret: ConnectionSecret(password: fixturePassword)) }
                catch { trustRejected = true }
                guard trustRejected, !(await engine.hasSession(mismatched.id)) else {
                    try? await engine.disconnect(mismatched.id)
                    throw HarborleafError.engine("不匹配的 SFTP 主机密钥没有被拒绝。")
                }
            }
            try await engine.connect(selected, secret: ConnectionSecret(password: fixturePassword))
            let mounted = paths.mount(selected)
            guard await engine.snapshot(selected.id).phase == .mounted else { throw HarborleafError.engine("没有验证到真实挂载。") }
            try await verifyRCAuthentication(paths.session(selected.id))
            var checks = ["bad-credentials-preflight-rejected", "real-nfs-mount", "rc-unauthenticated-denied"]
            if kind == .sftp { checks.append("mismatched-host-key-rejected") }

            // Reopening the manager must adopt the same owned worker, not share the cache with another process.
            let before = try sessionPID(paths.session(selected.id))
            let adopted = MountEngine(binaryURL: binary, paths: paths, automaticMonitoring: false)
            await adopted.recover([selected])
            guard await adopted.snapshot(selected.id).phase == .mounted,
                  try sessionPID(paths.session(selected.id)) == before else { throw HarborleafError.engine("运行中会话接管失败。") }
            engine = adopted; checks.append("live-worker-adoption")

            let coldStart = now()
            _ = try FileManager.default.contentsOfDirectory(at: mounted.appendingPathComponent("browse-files"), includingPropertiesForKeys: nil)
            let directoryCold = (now() - coldStart) * 1000
            var warm: [Double] = []
            for _ in 0..<20 {
                let start = now(); _ = try FileManager.default.contentsOfDirectory(at: mounted.appendingPathComponent("browse-files"), includingPropertiesForKeys: nil)
                warm.append((now() - start) * 1000)
            }
            guard try Data(contentsOf: mounted.appendingPathComponent("文档.txt")) == initial else { throw HarborleafError.engine("Unicode 文件读取失败。") }
            let coldRead = now()
            let firstRead = try Data(contentsOf: mounted.appendingPathComponent("large.bin"))
            let coldReadTime = now() - coldRead
            guard digest(firstRead) == digest(large) else { throw HarborleafError.engine("大文件首次读取哈希不一致。") }
            let warmRead = now()
            let secondRead = try Data(contentsOf: mounted.appendingPathComponent("large.bin"))
            let warmReadTime = now() - warmRead
            guard digest(secondRead) == digest(large) else { throw HarborleafError.engine("大文件缓存读取哈希不一致。") }
            checks += ["unicode-read", "large-cold-sha256", "large-warm-sha256"]

            print("[\(kind.title)] Checking partial edits, atomic save, rename, delete…")
            let edited = Data("updated document content with a longer body\n".utf8)
            let document = mounted.appendingPathComponent("文档.txt")
            try edited.write(to: document)
            let handle = try FileHandle(forUpdating: document)
            try handle.seek(toOffset: 0); try handle.write(contentsOf: Data("UPDATED".utf8)); try handle.synchronize(); try handle.close()
            var expected = edited; expected.replaceSubrange(0..<7, with: Data("UPDATED".utf8))
            try await waitForRemote(fixture.root.appendingPathComponent("文档.txt"), equals: expected)
            let temporary = mounted.appendingPathComponent("save.tmp")
            let final = mounted.appendingPathComponent("saved.txt")
            try expected.write(to: temporary)
            try FileManager.default.moveItem(at: temporary, to: final)
            try await waitForRemote(fixture.root.appendingPathComponent("saved.txt"), equals: expected)
            let renamed = mounted.appendingPathComponent("renamed.txt")
            try FileManager.default.moveItem(at: final, to: renamed)
            try await waitForRemote(fixture.root.appendingPathComponent("renamed.txt"), equals: expected)
            try FileManager.default.removeItem(at: renamed)
            try await waitForRemoteAbsence(fixture.root.appendingPathComponent("renamed.txt"))
            checks += ["partial-edit-sha256", "temporary-file-rename-save", "rename", "delete"]
            let atomicReplacement = Data("atomic replacement of an existing document\n".utf8)
            try atomicReplacement.write(to: document, options: .atomic)
            try await waitForRemote(fixture.root.appendingPathComponent("文档.txt"), equals: atomicReplacement)
            checks.append("atomic-overwrite-existing-remote-sha256")

            print("[\(kind.title)] Writing \(count) × 4 KiB files, verifying every remote byte…")
            let smallDirectory = mounted.appendingPathComponent("small-files")
            try FileManager.default.createDirectory(at: smallDirectory, withIntermediateDirectories: false)
            let small = Data(repeating: 0x5A, count: 4096)
            let preparationStart = now()
            let prepared = durableSave ? prepareSmallFiles(count: count, local: smallDirectory,
                remote: fixture.root.appendingPathComponent("small-files")) : []
            let preparationTime = now() - preparationStart
            let smallStart = now()
            if durableSave {
                // Only prepared NFS writes and fsyncs are inside this interval.
                for file in prepared { try writeSynced(file.data, to: file.local) }
            } else {
                let writeErrors = LockedErrors()
                DispatchQueue.concurrentPerform(iterations: count) { index in
                    do { try small.write(to: smallDirectory.appendingPathComponent(String(format: "%05d.txt", index))) }
                    catch { writeErrors.append(error) }
                }
                if let error = writeErrors.first { throw error }
            }
            let saveTime = now() - smallStart
            let remoteSyncStart = now()
            if durableSave {
                for file in prepared { try await waitForRemote(file.remote, equals: file.data) }
                try await waitForCleanQueue(engine, id: selected.id, paths: paths)
            } else {
                for index in 0..<count { try await waitForRemote(fixture.root.appendingPathComponent("small-files/" + String(format: "%05d.txt", index)), equals: small) }
            }
            let remoteSyncTime = now() - remoteSyncStart
            let commitTime = now() - smallStart
            checks.append("\(count)-small-files-remote-byte-verification")
            if durableSave { checks.append("small-files-prepared-sequential-fsync-and-clean-queue") }

            // Allow the VFS to commit all closed files before bypassing it with the batch transfer path.
            for _ in 0..<100 {
                if !(await engine.snapshot(selected.id)).hasPendingWrites,
                   !(try CacheInspector.hasPendingWrites(in: paths.cache(selected.id))) { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            let batchRoot = directory.appendingPathComponent("direct-source")
            let batchFolder = batchRoot.appendingPathComponent("direct-files")
            try FileManager.default.createDirectory(at: batchFolder, withIntermediateDirectories: true)
            for index in 0..<count { try small.write(to: batchFolder.appendingPathComponent(String(format: "%05d.txt", index))) }
            let batchStart = now()
            try await engine.upload(selected.id, source: batchRoot)
            let uploadTime = now() - batchStart
            for index in 0..<count { try await waitForRemote(fixture.root.appendingPathComponent("direct-files/" + String(format: "%05d.txt", index)), equals: small) }
            if durableSave || performanceOnly { try await waitForCleanQueue(engine, id: selected.id, paths: paths) }
            let batchTime = durableSave || performanceOnly ? now() - batchStart : uploadTime
            checks.append("direct-batch-upload-remote-byte-verification")

            func measuredResult(_ completedChecks: [String]) -> CheckResult {
                CheckResult(protocolName: kind.title, performanceMode: mode.rawValue, checks: completedChecks,
                    smallFileCount: count, smallFileBytes: 4096, smallFileSaveSeconds: saveTime,
                    smallFileRemoteCommitSeconds: commitTime, directBatchUploadSeconds: batchTime, directoryColdMilliseconds: directoryCold,
                    directoryWarmP95Milliseconds: warm.sorted()[18], largeFileMiB: largeMiB,
                    largeFileColdMiBPerSecond: Double(largeMiB) / max(0.000001, coldReadTime),
                    largeFileWarmMiBPerSecond: Double(largeMiB) / max(0.000001, warmReadTime),
                    smallFileSaveMethod: durableSave ? "prepared-sequential-posix-write-fsync" : nil,
                    smallFilePayloadSchema: durableSave ? "4096 bytes repeating UInt8(truncatingIfNeeded: index * 31 + 7)" : nil,
                    smallFilePayloadPreparationSeconds: durableSave ? preparationTime : nil,
                    smallFileRemoteSyncSeconds: durableSave ? remoteSyncTime : nil)
            }
            let checkpointURL = directory.appendingPathComponent("performance-checkpoint.json")
            func saveCheckpoint(normalUnmountCompleted: Bool) throws {
                let checkpoint = PerformanceCheckpoint(date: ISO8601DateFormatter().string(from: Date()),
                    scope: "Performance measurements and remote byte verification completed; this checkpoint does not certify the later legacy fault suite.",
                    cleanQueueVerified: durableSave || performanceOnly, normalUnmountCompleted: normalUnmountCompleted,
                    result: measuredResult(checks), fixtureDelayMilliseconds: conditions.delayMilliseconds,
                    fixtureRateKiBPerSecond: conditions.rateKiBPerSecond)
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try protectedAtomicWrite(encoder.encode(checkpoint), to: checkpointURL)
            }
            // Preserve completed measurements before any server outage or worker crash.
            try saveCheckpoint(normalUnmountCompleted: false)
            print("[\(kind.title)] Performance checkpoint: \(checkpointURL.path)")
            if performanceOnly {
                print("[\(kind.title)] Performance verified; normal detach and final drain…")
                try await engine.disconnect(selected.id, timeout: 120)
                guard !(try CacheInspector.hasPendingWrites(in: paths.cache(selected.id))),
                      !(await engine.hasSession(selected.id)) else { throw HarborleafError.engine("性能测试普通退出仍有待写回内容或活动会话。") }
                checks.append("safe-unmount-and-drain")
                try saveCheckpoint(normalUnmountCompleted: true)
                await fixture.stop()
                return measuredResult(checks)
            }

            print("[\(kind.title)] Interrupting server, preserving pending write, reconnecting…")
            await fixture.stop()
            let offline = Data("offline write survived a server outage\n".utf8)
            try offline.write(to: document)
            try await Task.sleep(nanoseconds: 4_000_000_000)
            let offlineStats = await engine.snapshot(selected.id)
            let dirty = try CacheInspector.hasPendingWrites(in: paths.cache(selected.id))
            guard offlineStats.hasPendingWrites || dirty else { throw HarborleafError.engine("断网写入没有可恢复的队列或缓存。") }
            try await fixture.start()
            try await engine.retryUploads(selected.id)
            try await waitForRemote(fixture.root.appendingPathComponent("文档.txt"), equals: offline, timeout: 90)
            checks += ["offline-write-retained", "outage-retry-remote-sha256"]

            // A failed/busy normal unmount must never force-detach an application's open file.
            let busy = try FileHandle(forReadingFrom: document)
            do {
                try await engine.disconnect(selected.id, timeout: 8)
                try busy.close()
                throw HarborleafError.engine("打开文件时卸载没有拒绝，需检查正常卸载语义。")
            } catch let error as HarborleafError {
                if case .engine(let message) = error, message.hasPrefix("打开文件时") { throw error }
                try? busy.close()
            } catch { try? busy.close() }
            guard (await engine.snapshot(selected.id)).phase == .mounted else {
                throw HarborleafError.engine("打开文件的普通卸载拒绝后，挂载没有保留。")
            }
            checks.append("busy-unmount-refused")

            print("[\(kind.title)] Recovering persisted dirty cache after an owned worker crash…")
            try await engine.refresh(selected.id)
            // Open while online: a new lookup after directory expiry legitimately needs the server.
            let crashHandle = try FileHandle(forUpdating: mounted.appendingPathComponent("文档.txt"))
            await fixture.stop()
            let crashWrite = Data((String(repeating: "C", count: offline.count - 1) + "\n").utf8)
            try crashHandle.seek(toOffset: 0)
            try crashHandle.write(contentsOf: crashWrite)
            try crashHandle.close()
            print("[\(kind.title)] Offline cache closed; checking durable metadata…")
            try await Task.sleep(nanoseconds: 4_000_000_000)
            guard try CacheInspector.hasPendingWrites(in: paths.cache(selected.id)) else {
                throw HarborleafError.engine("模拟进程退出前没有落盘的脏缓存。")
            }
            let crashedPID = Int32(try sessionPID(paths.session(selected.id)))
            let oldNFSPort = try sessionInfo(paths.session(selected.id))["nfsPort"] as? Int
            guard kill(crashedPID, SIGKILL) == 0 else { throw HarborleafError.engine("无法停止自己创建的测试传输进程。") }
            for _ in 0..<100 where kill(crashedPID, 0) == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
            let restored = MountEngine(binaryURL: binary, paths: paths, automaticMonitoring: false)
            await restored.recover([selected])
            guard await restored.canReconnect(selected.id) else { throw HarborleafError.engine("死会话没有提供重连恢复路径。") }
            engine = restored
            try await fixture.start()
            try await engine.connect(selected, secret: ConnectionSecret(password: fixturePassword))
            try await waitForRemote(fixture.root.appendingPathComponent("文档.txt"), equals: crashWrite, timeout: 90)
            guard try sessionInfo(paths.session(selected.id))["nfsPort"] as? Int == oldNFSPort else {
                throw HarborleafError.engine("挂载恢复没有保留内核客户端使用的原 NFS 端口。")
            }
            let afterRestart = Data("new remote file after mounted worker restart\n".utf8)
            try afterRestart.write(to: fixture.root.appendingPathComponent("after-restart.txt"))
            try await engine.refresh(selected.id)
            guard try Data(contentsOf: mounted.appendingPathComponent("after-restart.txt")) == afterRestart else {
                throw HarborleafError.engine("保留的挂载在服务重启后无法读取新的远端文件。")
            }
            checks += ["dead-worker-reconnectable", "dirty-cache-crash-recovery-remote-sha256"]
            checks.append("mounted-worker-crash-normal-recovery")
            checks += ["nfs-endpoint-preserved-after-crash", "mounted-restart-new-remote-file-read"]

            print("[\(kind.title)] Normal detach, final drain, stop worker…")
            try await engine.disconnect(selected.id, timeout: 120)
            guard !(try CacheInspector.hasPendingWrites(in: paths.cache(selected.id))),
                  !(await engine.hasSession(selected.id)) else { throw HarborleafError.engine("正常退出仍有待写回内容或活动会话。") }
            checks.append("safe-unmount-and-drain")
            var readOnly = selected; readOnly.id = UUID(); readOnly.name = "Read only test"; readOnly.readOnly = true
            try await engine.connect(readOnly, secret: ConnectionSecret(password: fixturePassword))
            var readOnlyRejected = false
            do { try await engine.upload(readOnly.id, source: batchRoot) } catch { readOnlyRejected = true }
            try await engine.disconnect(readOnly.id)
            guard readOnlyRejected else { throw HarborleafError.engine("引擎没有拒绝只读连接的批量上传。") }
            checks.append("readonly-direct-upload-rejected")
            await fixture.stop()
            return measuredResult(checks)
        } catch {
            // Only normal unmount is attempted. Failed runs keep caches and session evidence.
            if let profile { try? await engine.disconnect(profile.id, timeout: 5) }
            await fixture.stop()
            throw error
        }
    }
}

private final class LockedErrors: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [Error] = []
    func append(_ error: Error) { lock.lock(); defer { lock.unlock() }; errors.append(error) }
    var first: Error? { lock.lock(); defer { lock.unlock() }; return errors.first }
}

private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
private func digest(_ data: Data) -> SHA256.Digest { SHA256.hash(data: data) }

private struct PreparedSmallFile {
    let local: URL
    let remote: URL
    let data: Data
}

private func prepareSmallFiles(count: Int, local: URL, remote: URL) -> [PreparedSmallFile] {
    (0..<count).map { index in
        let name = String(format: "%05d.txt", index)
        return PreparedSmallFile(local: local.appendingPathComponent(name), remote: remote.appendingPathComponent(name),
            data: Data(repeating: UInt8(truncatingIfNeeded: index &* 31 &+ 7), count: 4096))
    }
}

// Keep the same durable client operation as HarborleafOfflineCheck.
private func writeSynced(_ data: Data, to url: URL) throws {
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
    guard descriptor >= 0 else { throw posixError("NFS open") }; defer { close(descriptor) }
    try data.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let count = Darwin.write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw posixError("NFS write") }; offset += count
        }
    }
    guard fsync(descriptor) == 0 else { throw posixError("NFS fsync") }
}

private func posixError(_ operation: String) -> Error {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "\(operation): \(String(cString: strerror(errno)))"])
}

private func waitForCleanQueue(_ engine: MountEngine, id: UUID, paths: AppPaths, timeout: TimeInterval = 120) async throws {
    let deadline = now() + timeout
    while now() < deadline {
        let snapshot = await engine.snapshot(id)
        guard snapshot.phase == .mounted else { throw HarborleafError.engine("等待远端同步时连接不再挂载：\(snapshot.lastError)") }
        if !snapshot.hasPendingWrites, try !CacheInspector.hasPendingWrites(in: paths.cache(id)) { return }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    throw HarborleafError.pending("远端字节核对后队列仍未清空；缓存与会话会保留。")
}

private func randomPort() throws -> UInt16 {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw HarborleafError.engine("无法分配端口。") }
    defer { close(descriptor) }
    var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1"); address.sin_port = 0
    let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard bound == 0 else { throw HarborleafError.engine("无法绑定测试端口。") }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) } }
    return UInt16(bigEndian: address.sin_port)
}
private func waitForRemote(_ url: URL, equals expected: Data, timeout: TimeInterval = 60) async throws {
    let deadline = now() + timeout
    while now() < deadline {
        if let actual = try? Data(contentsOf: url), actual == expected { return }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    throw HarborleafError.engine("远端内容验证超时：\(url.lastPathComponent)")
}
private func waitForRemoteAbsence(_ url: URL, timeout: TimeInterval = 30) async throws {
    let deadline = now() + timeout
    while now() < deadline {
        if !FileManager.default.fileExists(atPath: url.path) { return }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    throw HarborleafError.engine("远端删除没有生效：\(url.lastPathComponent)")
}
private func sessionInfo(_ url: URL) throws -> [String: Any] {
    try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
}
private func sessionPID(_ url: URL) throws -> Int {
    guard let pid = try sessionInfo(url)["pid"] as? Int else { throw HarborleafError.engine("会话文件缺少 PID。") }
    return pid
}
private func verifyRCAuthentication(_ url: URL) async throws {
    guard let port = try sessionInfo(url)["rcPort"] as? Int else { throw HarborleafError.engine("会话文件缺少 RC 端口。") }
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/core/pid")!)
    request.httpMethod = "POST"; request.httpBody = Data("{}".utf8)
    let config = URLSessionConfiguration.ephemeral; config.connectionProxyDictionary = [:]
    let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
    let (_, response) = try await session.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 401 else { throw HarborleafError.engine("未经认证的 RC 请求没有被拒绝。") }
}
