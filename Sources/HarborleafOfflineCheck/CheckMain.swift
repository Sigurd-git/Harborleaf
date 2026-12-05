import HarborleafCore
import CryptoKit
import Darwin
import Foundation

private let fixtureUser = "harborleaf-test"
private let fixturePassword = "local-fixture-only"
private enum Phase: String, Codable { case online, offline, resume, followups }

private struct Options {
    var kind: RemoteProtocol
    var port: UInt16
    var work: URL
    var report: URL
    var phase: Phase
    var files: Int?
    var coldFixtureFiles: Int?
    var directoryTTL: Int?
    var key: String?
    var serverPID: Int32?
    var sshConfig: String?
    var sshAlias: String?
    var pauseSave = false
    var remoteDeadlineSeconds = 180
    static let usage = """
    harborleaf-offline-check --kind webdav|ftp|sftp --port N --work ABS --report ABS
      [--phase online|offline|resume|followups] [--files N] [--key ABS_KNOWN_HOSTS]
      [--ssh-config ABS --ssh-alias ALIAS] [--server-pid PID]
      [--cold-fixture-files N] [--directory-ttl 1...300] [--save-mode live|paused]
      [--remote-deadline 1...3600]

    Run from the repository root. Defaults: --phase online, --files 32, --directory-ttl 1.
    Subsequent phases reuse the saved TTL; an explicit different TTL is rejected.
    Harness supplies work/remote and work/server-ready.json {pid,port,kind}.
    online saves test-profile.json/test-manifest.json, writes/pins, disconnects.
    offline requires a closed fixture port, edits, then reopens with a new actor.
    resume requires the same server root and port online, and verifies every byte.
    followups runs after resume: it makes two real conflicts, clears the copy
    that is identical to its original, and saves a merged text over the other.
    --server-pid optionally stops only the verified protocol-fixture.py in online.
    --cold-fixture-files defaults to 0; harness seeds preexisting/small/%05d.bin
    with 4096 copies of index % 251, plus preexisting/cold-large.bin (64 MiB, 0x53).
    No user Keychain; credentials: harborleaf-test / local-fixture-only.
    """
    static func parse(_ args: [String]) throws -> Options {
        let names = ["--remote-deadline", "--save-mode", "--directory-ttl", "--cold-fixture-files", "--ssh-config", "--ssh-alias", "--server-pid", "--report", "--phase", "--files", "--work", "--kind", "--port", "--key"]
        var values: [String: String] = [:], index = 0
        while index < args.count {
            let argument = args[index]
            guard let name = names.first(where: { argument == $0 || argument.hasPrefix($0) }) else { throw CheckError("Unknown argument: \(argument)") }
            guard values[name] == nil else { throw CheckError("Duplicate argument: \(name)") }
            let value: String
            if argument == name {
                index += 1
                guard index < args.count, !args[index].hasPrefix("--") else { throw CheckError("Missing value: \(name)") }
                value = args[index]
            } else {
                let suffix = String(argument.dropFirst(name.count))
                value = suffix.hasPrefix("=") ? String(suffix.dropFirst()) : suffix
            }
            guard !value.isEmpty, !value.contains("\0"), !value.contains("\n"), !value.contains("\r") else { throw CheckError("Invalid value: \(name)") }
            values[name] = value; index += 1
        }
        guard let kind = values["--kind"].flatMap(RemoteProtocol.init(rawValue:)),
              let port = values["--port"].flatMap(UInt16.init), port > 0,
              let work = values["--work"], let report = values["--report"],
              let phase = Phase(rawValue: values["--phase"] ?? "online") else { throw CheckError(usage) }
        var count: Int?, coldCount: Int?, ttl: Int?, pid: Int32?
        if let value = values["--directory-ttl"] {
            guard let n = Int(value), (1...300).contains(n) else { throw CheckError("--directory-ttl must be 1...300") }
            ttl = n
        }
        if let value = values["--files"] {
            guard let n = Int(value), (1...65536).contains(n) else { throw CheckError("--files must be 1...65536") }
            count = n
        }
        if let value = values["--cold-fixture-files"] {
            guard let n = Int(value), (0...65536).contains(n) else { throw CheckError("--cold-fixture-files must be 0...65536") }
            coldCount = n
        }
        if let value = values["--server-pid"] {
            guard let n = Int32(value), n > 1, phase == .online else { throw CheckError("--server-pid requires online and PID > 1") }
            pid = n
        }
        guard (values["--ssh-config"] == nil) == (values["--ssh-alias"] == nil),
              kind == .sftp || (values["--ssh-config"] == nil && values["--key"] == nil) else { throw CheckError("SSH options require sftp and paired --ssh-config/--ssh-alias") }
        let saveMode = values["--save-mode"] ?? "live"
        guard ["live", "paused"].contains(saveMode) else { throw CheckError("--save-mode must be live or paused") }
        let remoteDeadline = Int(values["--remote-deadline"] ?? "180") ?? 0
        guard (1...3600).contains(remoteDeadline) else { throw CheckError("--remote-deadline must be 1...3600") }
        return Options(kind: kind, port: port, work: try absolute(work, isDirectory: true), report: try absolute(report, isDirectory: false), phase: phase,
            files: count, coldFixtureFiles: coldCount, directoryTTL: ttl, key: values["--key"], serverPID: pid, sshConfig: values["--ssh-config"], sshAlias: values["--ssh-alias"], pauseSave: saveMode == "paused", remoteDeadlineSeconds: remoteDeadline)
    }
}
private struct CheckError: LocalizedError { let errorDescription: String?; init(_ text: String) { errorDescription = text } }
private struct Report: Codable {
    var phase: Phase
    var kind: RemoteProtocol
    var port: UInt16
    var date = ISO8601DateFormatter().string(from: Date())
    var scope = "Isolated loopback fixture; real Swift wrapper/system NFS. Local fsync and remote queue settlement measured separately."
    var profileID: UUID?
    var checks: [String: Bool] = [:]
    var timings: [String: Double] = [:]
    var errors: [String] = []
    var currentCheck: String?
    var smallFileCount = 32
    var directoryTTLSeconds = 1
    var smallFileBytes = 4096
    var largeFileBytes = 8 * 1024 * 1024
    var coldFixtureFiles = 0
    var saveMode = "live"
    var remoteDeadlineSeconds = 180
    var coldLargeFileBytes: Int?
    var coldLargeSHA256: String?
    var queued = 0
    var queuedBeforeDisconnect: Int?
    var queuedAfterReopen: Int?
    var snapshot: MountSnapshot?
    var success = false
}
private struct FileExpectation: Codable { var payload: String; var bytes: Int; var sha256: String }
private struct Manifest: Codable {
    var version = 1
    var profileID: UUID
    var kind: RemoteProtocol
    var port: UInt16
    var smallFileCount: Int
    var coldFixtureFiles: Int?
    var directoryTTLSeconds: Int?
    var namespace: String
    var directories: [String]
    var files: [String: FileExpectation] = [:]
    var absent: [String] = []
    var offlineApplied = false
    var pendingIDs: [String] = []
}
private struct FixtureReady: Decodable { var pid: Int32; var port: UInt16; var kind: String }
private struct ColdFixture {
    struct Payload { let data: Data; let sha256: String }
    let count: Int
    let small: [Payload]
    let large: Payload
    init(count: Int) {
        self.count = count
        // 251 repeating-byte payloads cover every index without keeping N copies.
        small = (0..<min(count, 251)).map {
            let data = Data(repeating: UInt8($0), count: 4096)
            return Payload(data: data, sha256: hash(data))
        }
        let data = Data(repeating: 0x53, count: 64 * 1024 * 1024)
        large = Payload(data: data, sha256: hash(data))
    }
}
private struct ControlJournal: Decodable {
    var engineVersion: Int; var id: UUID; var pid: Int32; var processBirth: String
    var controlPort: UInt16; var token: String; var storePath: String; var mountPath: String; var binaryPath: String
}

@main private struct CheckMain {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--help"] || args == ["-h"] { print(Options.usage); return }
        do { let runner = CheckRun(try Options.parse(args)); exit(await runner.run() ? 0 : 1) }
        catch { fputs("FAIL: \(error.localizedDescription)\n", stderr); exit(2) }
    }
}

@MainActor private final class CheckRun {
    let options: Options
    let repository = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let paths: AppPaths
    let binary: URL
    let offlineBinary: URL
    var report: Report
    var profile: ConnectionProfile?
    var manifest: Manifest?
    var coldFixture: ColdFixture?
    var engine: MountEngine?
    var lockDescriptor: Int32 = -1
    var safeReport = false
    var cleanupAllowed = false
    var remote: URL { options.work.appendingPathComponent("remote") }
    var expected: URL { options.work.appendingPathComponent("expected") }
    var profileURL: URL { options.work.appendingPathComponent("test-profile.json") }
    var manifestURL: URL { options.work.appendingPathComponent("test-manifest.json") }
    var mountRoot: URL { paths.mount(profile!) }
    init(_ options: Options) {
        self.options = options
        paths = AppPaths(root: options.work.appendingPathComponent("app"), mounts: options.work.appendingPathComponent("mounts"))
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "amd64"
        #endif
        binary = repository.appendingPathComponent("Vendor/rclone/\(architecture)/rclone")
        offlineBinary = ProcessInfo.processInfo.environment["HARBORLEAF_TEST_SERVICE_BINARY"]
            .map { URL(fileURLWithPath: $0) } ?? repository.appendingPathComponent("Engine/bin/harborleaf-service")
        report = Report(phase: options.phase, kind: options.kind, port: options.port)
    }
    func run() async -> Bool {
        let start = now()
        do {
            try validateReportPath(); safeReport = true
            try await step("isolated_fixture_paths") { try self.validateWork() }
            try await step("fixture_ready_matches") {
                let ready = try read(FixtureReady.self, self.options.work.appendingPathComponent("server-ready.json"))
                try require(ready.pid > 1 && ready.port == self.options.port && ready.kind == self.options.kind.rawValue, "Ready file identifies a different fixture")
            }
            try await step("development_binaries_executable") {
                try require(FileManager.default.isExecutableFile(atPath: self.binary.path) && FileManager.default.isExecutableFile(atPath: self.offlineBinary.path), "Missing development rclone or offline service binary")
            }
            try await step("stable_profile_and_manifest") { try await self.prepareProfile() }
            if let count = manifest!.coldFixtureFiles, count > 0 {
                try await step("cold_fixture_expectations_prepared") {
                    self.coldFixture = ColdFixture(count: count)
                    self.report.coldFixtureFiles = count
                    self.report.coldLargeFileBytes = self.coldFixture!.large.data.count
                    self.report.coldLargeSHA256 = self.coldFixture!.large.sha256
                    self.report.scope += " Preexisting remote content: metadata-first 64 MiB read, root pin downloads and full offline/reopened content validation."
                }
            }
            cleanupAllowed = true
            switch options.phase {
            case .online: try await online()
            case .offline: try await offline()
            case .resume: try await resume()
            case .followups: try await followups()
            }
        } catch {
            report.errors.append("\(report.currentCheck ?? "setup"): \(error.localizedDescription)")
            fputs("FAIL: \(report.errors.last!)\n", stderr)
        }
        // Never force-unmount, signal a worker, delete a queue or remove the store.
        if cleanupAllowed, let engine, let profile, await engine.hasSession(profile.id) {
            do {
                sample(await engine.snapshot(profile.id))
                let start = now()
                try await engine.disconnect(profile.id, timeout: 15)
                report.timings["cleanup_disconnect_seconds"] = now() - start
                report.checks["cleanup_normal_disconnect"] = true
                sample(await engine.snapshot(profile.id))
            } catch {
                report.checks["cleanup_normal_disconnect"] = false
                report.errors.append("cleanup: \(error.localizedDescription); persistent artifacts retained")
            }
        }
        report.timings["phase_total_seconds"] = now() - start
        report.success = report.errors.isEmpty && !report.checks.values.contains(false)
        report.currentCheck = nil
        do { try saveReport() } catch { report.success = false; fputs("Cannot save report: \(error.localizedDescription)\n", stderr) }
        if lockDescriptor >= 0 { close(lockDescriptor); lockDescriptor = -1 }
        print("\(report.success ? "PASS" : "FAIL") phase=\(options.phase.rawValue) report=\(options.report.path) queued=\(report.queued)")
        return report.success
    }
    func step(_ name: String, _ body: () async throws -> Void) async throws {
        report.currentCheck = name; report.checks[name] = false; try saveReport()
        print("[\(options.phase.rawValue)] \(name)")
        let start = now()
        do { try await body() } catch { report.timings[name + "_seconds"] = now() - start; throw error }
        report.timings[name + "_seconds"] = now() - start; report.checks[name] = true; try saveReport()
    }
    func saveReport() throws { if safeReport { try writeJSON(report, options.report) } }
    func saveManifest() throws { try writeJSON(manifest!, manifestURL) }
    func sample(_ snapshot: MountSnapshot) { report.snapshot = snapshot; report.queued = snapshot.queued }
    func mountFile(_ path: String) -> URL { mountRoot.appendingPathComponent(path) }
    func newEngine() -> MountEngine { MountEngine(binaryURL: binary, offlineBinaryURL: offlineBinary, paths: paths, automaticMonitoring: false) }
}

private extension CheckRun {
    func online() async throws {
        try await step("fixture_online") { try await self.requirePort(open: true) }
        try await connect("online_connect")
        if coldFixture != nil {
            try await step("online_cold_folder_metadata") { try self.verifyColdMetadata(at: self.mountRoot) }
            try await measureColdLargeReads()
        }
        report.saveMode = options.pauseSave ? "paused-diagnostic" : "live"
        if options.pauseSave {
            try await step("diagnostic_pause_before_save") { try await self.engine!.pause(self.profile!.id) }
        }
        let saveStart = now()
        try await step("online_create_directories") {
            for path in self.manifest!.directories.sorted(by: { $0.count < $1.count }) {
                try FileManager.default.createDirectory(at: self.mountFile(path), withIntermediateDirectories: false)
            }
        }
        try await step("online_zero_byte_file") { try self.create("zero.bin", data: Data()) }
        var smallWrites: [(url: URL, data: Data)] = []
        var smallManifest = manifest!
        try await step("online_small_payloads_prepared") {
            smallWrites.reserveCapacity(self.manifest!.smallFileCount)
            for index in 0..<self.manifest!.smallFileCount {
                let path = self.manifest!.namespace + "/" + String(format: "small/%05d.bin", index)
                let data = Data(repeating: UInt8(truncatingIfNeeded: index &* 31 &+ 7), count: 4096)
                smallManifest.files[path] = try self.storeExpected(path, data: data)
                smallWrites.append((self.mountFile(path), data))
            }
        }
        try await step("online_small_files_4k") {
            self.manifest = smallManifest
            // One contiguous save interval: only the prepared NFS writes/fsyncs.
            let start = now()
            do {
                for file in smallWrites { try writeSynced(file.data, to: file.url) }
            } catch {
                self.report.timings["local_small_save_seconds"] = now() - start
                // Retain the planned expectations as diagnostic artifacts on partial failure.
                try? self.saveManifest()
                throw error
            }
            self.report.timings["local_small_save_seconds"] = now() - start
            try self.saveManifest()
        }
        try await step("online_large_file_8m") { try self.create("large.bin", data: Data(repeating: 0xA7, count: 8 * 1024 * 1024)) }
        try await step("online_mutation_fixtures") {
            try self.create("edit.txt", data: Data("baseline edit content\n".utf8))
            try self.create("rename.txt", data: Data("rename preserves these exact bytes\n".utf8))
            try self.create("delete.txt", data: Data("delete while offline\n".utf8))
        }
        report.timings["local_save_seconds"] = now() - saveStart
        if options.pauseSave {
            try await step("diagnostic_resume_after_save") { try await self.engine!.resume(self.profile!.id) }
        }
        // Settle remote bytes and the queue before local readback can inflate this interval.
        let remoteStart = now()
        try await step("online_remote_bytes_and_clean_queue") { try await self.waitForRemoteCommit() }
        report.timings["remote_queue_finish_seconds"] = now() - remoteStart
        report.timings["save_to_remote_total_seconds"] = now() - saveStart
        try await measureLargeFileReads()
        try await step("online_nfs_every_byte") { try self.verifyFiles(at: self.mountRoot) }
        let pinPrepareStart = now()
        try await step("pin_root_requested") { try await self.engine!.pin(self.profile!.id, path: "") }
        let pinStart = now()
        try await step("pin_root_all_ready") {
            let minimum = self.coldFixture.map { self.manifest!.files.count + $0.count + 1 } ?? 1
            try await self.waitSnapshot(timeout: self.coldFixture == nil ? 180 : 600) {
                $0.online && $0.pinTotal >= minimum && $0.pinReady == $0.pinTotal && !$0.identityBlocked && $0.conflicts == 0 && $0.errors == 0
            }
        }
        report.timings["pin_root_seconds"] = now() - pinStart
        if coldFixture != nil {
            report.timings["pin_prepare_seconds"] = now() - pinPrepareStart
            try await step("online_pinned_cold_content_every_byte_and_sha256") { try self.verifyColdFiles(at: self.mountRoot) }
        }
        try await measureDirectoryWarm()
        if let pid = options.serverPID {
            try await step("specified_fixture_server_stopped") { try await self.stopFixture(pid) }
            try await step("service_detects_fixture_offline") {
                try await self.waitSnapshot(timeout: 45) { !$0.online && $0.initialized && $0.phase == .mounted }
            }
        }
        try await step("online_runtime_flush") { try await self.flush() }
        try await disconnect("online_normal_disconnect")
    }
    func offline() async throws {
        try require(!manifest!.offlineApplied, "Offline mutations already applied; use --phase resume")
        try await step("fixture_port_closed") { try await self.requirePort(open: false) }
        try await connect("offline_connect_initialized_store")
        try await step("offline_service_state") {
            try await self.waitSnapshot(timeout: 45) { !$0.online && $0.initialized && $0.phase == .mounted }
        }
        let ttlStart = now()
        try await Task.sleep(nanoseconds: offlineTTLWaitNanoseconds(profile!.directoryCacheSeconds))
        report.timings["offline_wait_beyond_ttl_seconds"] = now() - ttlStart
        try await step("offline_expired_directory_enumeration") { try self.verifyInventory(at: self.mountRoot) }
        try await measureLocalReads()
        try await step("offline_cached_reads_every_byte") { try self.verifyFiles(at: self.mountRoot, checkInventory: false) }
        if coldFixture != nil {
            try await step("offline_preexisting_every_byte_and_sha256") { try self.verifyColdFiles(at: self.mountRoot) }
        }
        let saveStart = now()
        try await step("offline_edit_complete_file") {
            let path = self.manifest!.namespace + "/edit.txt", data = Data(repeating: 0xE3, count: 5003)
            let entry = try self.storeExpected(path + ".offline-v1", data: data)
            try writeSynced(data, to: self.mountFile(path))
            try require(try Data(contentsOf: self.mountFile(path)) == data, "Offline edit readback differs")
            self.manifest!.files[path] = entry; try self.saveManifest()
        }
        try await step("offline_new_directory_and_file") {
            let directory = self.manifest!.namespace + "/offline-dir"
            try FileManager.default.createDirectory(at: self.mountFile(directory), withIntermediateDirectories: false)
            self.manifest!.directories.append(directory); try self.saveManifest()
            try self.create("offline-dir/new.bin", data: Data(repeating: 0xC5, count: 4096))
            try require(try Data(contentsOf: self.mountFile(directory + "/new.bin")) == Data(repeating: 0xC5, count: 4096), "Offline new-file readback differs")
        }
        try await step("offline_rename_existing_file") {
            let source = self.manifest!.namespace + "/rename.txt", destination = self.manifest!.namespace + "/renamed-offline.txt"
            guard Darwin.rename(self.mountFile(source).path, self.mountFile(destination).path) == 0 else { throw posixError("NFS rename") }
            self.manifest!.files[destination] = self.manifest!.files.removeValue(forKey: source)
            self.manifest!.absent.append(source); try self.saveManifest()
        }
        try await step("offline_delete_existing_file") {
            let path = self.manifest!.namespace + "/delete.txt"
            guard unlink(self.mountFile(path).path) == 0 else { throw posixError("NFS unlink") }
            self.manifest!.files.removeValue(forKey: path); self.manifest!.absent.append(path); try self.saveManifest()
        }
        report.timings["local_save_seconds"] = now() - saveStart
        try await step("offline_all_mutations_readback") { try self.verifyFiles(at: self.mountRoot) }
        try await step("offline_runtime_flush") { try await self.flush() }
        try await step("offline_pending_tasks_recorded") {
            let value = await self.engine!.snapshot(self.profile!.id); self.sample(value)
            try require(!value.online && value.queued > 0 && value.conflicts == 0 && !value.identityBlocked, "Missing durable pending queue or service is no longer offline")
            self.manifest!.pendingIDs = value.transferItems.filter { !["done", "cancelled", "resolved"].contains($0.state) }.map(\.id).sorted()
            try require(!self.manifest!.pendingIDs.isEmpty, "No stable pending operation IDs in status")
            self.report.queuedBeforeDisconnect = value.queued
            self.manifest!.offlineApplied = true; try self.saveManifest()
        }
        try await disconnect("offline_first_normal_disconnect")
        engine = newEngine()
        try await connect("offline_fresh_actor_reconnect")
        try await step("offline_queue_survives_service_restart") {
            try await self.waitSnapshot(timeout: 45) { !$0.online && $0.initialized && $0.phase == .mounted }
            let value = await self.engine!.snapshot(self.profile!.id); self.sample(value)
            self.report.queuedAfterReopen = value.queued
            try require(value.queued > 0 && Set(self.manifest!.pendingIDs).isSubset(of: Set(value.transferItems.map(\.id))), "Pending IDs disappeared on new actor/service startup")
        }
        try await Task.sleep(nanoseconds: offlineTTLWaitNanoseconds(profile!.directoryCacheSeconds))
        try await step("offline_reopened_reads_and_namespace") { try self.verifyFiles(at: self.mountRoot) }
        if coldFixture != nil {
            try await step("offline_reopened_preexisting_every_byte_and_sha256") { try self.verifyColdFiles(at: self.mountRoot) }
        }
        try await step("offline_reopened_runtime_flush") { try await self.flush() }
        try await disconnect("offline_final_normal_disconnect")
    }
    func resume() async throws {
        try require(manifest!.offlineApplied, "Resume requires the completed offline mutation manifest")
        try await step("fixture_online_again") { try await self.requirePort(open: true) }
        try await connect("resume_connect_same_profile")
        let remoteStart = now()
        try await step("resume_remote_bytes_and_clean_queue") { try await self.waitForRemoteCommit() }
        report.timings["remote_queue_finish_seconds"] = now() - remoteStart
        try await measureLocalReads()
        try await step("resume_nfs_every_byte_and_deletions") { try self.verifyFiles(at: self.mountRoot) }
        if coldFixture != nil {
            try await step("resume_preexisting_nfs_every_byte_and_sha256") { try self.verifyColdFiles(at: self.mountRoot) }
            try await step("resume_preexisting_remote_every_byte_and_sha256") { try self.verifyColdFiles(at: self.remote) }
        }
        try await step("resume_runtime_flush") { try await self.flush() }
        try await disconnect("resume_normal_disconnect")
    }
    /// What the app does after a conflict is settled, on a real NFS mount and
    /// with the same core functions: clearing a conflict copy that is identical
    /// to its original, and saving an approved merged text over the server's version.
    func followups() async throws {
        try await step("followups_fixture_online") { try await self.requirePort(open: true) }
        try await connect("followups_connect")
        let id = profile!.id, folder = "followups-" + UUID().uuidString.prefix(8).lowercased()
        let same = folder + "/same.txt", both = folder + "/both.txt", near = folder + "/near.txt"
        // Same length, one letter apart: only reading the real server version can tell them apart.
        let nearMine = Data("report v1 A\n".utf8), nearTheirs = Data("report v1 B\n".utf8)
        let agreed = Data("agreed text\n".utf8), theirs = "milk\neggs\nbread\n", mine = "milk\neggs\ncoffee\n", merged = "milk\neggs\nbread\ncoffee\n"
        func remoteData(_ path: String) -> Data? { try? Data(contentsOf: self.remote.appendingPathComponent(path)) }
        func remoteNames() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: self.remote.appendingPathComponent(folder).path).sorted()) ?? [] }
        func settled(_ value: MountSnapshot, conflicts: Int) -> Bool {
            value.online && value.conflicts == conflicts && value.queued == 0 && value.uploading == 0 && value.errors == 0
        }
        func waitRemote(_ description: String, _ predicate: () -> Bool) async throws {
            let deadline = now() + Double(self.options.remoteDeadlineSeconds)
            while now() < deadline {
                if predicate() { return }
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            throw CheckError("Server never showed: \(description). Folder now holds \(remoteNames())")
        }
        func conflict(_ path: String) async throws -> OfflineTransfer {
            let value = await self.engine!.snapshot(id)
            guard let item = value.transferItems.first(where: { $0.state == "conflict" && $0.conflictOriginal?.path == path }) else {
                throw CheckError("No conflict reported for \(path)")
            }
            return item
        }

        try await step("followups_baseline_on_server") {
            try FileManager.default.createDirectory(at: self.mountFile(folder), withIntermediateDirectories: false)
            for path in [same, both, near] { try writeSynced(Data("baseline\n".utf8), to: self.mountFile(path)) }
            try await self.waitSnapshot(timeout: 60) { settled($0, conflicts: 0) }
            try await waitRemote("the baseline files") { [same, both, near].allSatisfy { remoteData($0) == Data("baseline\n".utf8) } }
        }
        try await step("followups_three_real_conflicts") {
            try await self.engine!.pause(id)
            try writeSynced(agreed, to: self.mountFile(same))
            try writeSynced(Data(mine.utf8), to: self.mountFile(both))
            try writeSynced(nearMine, to: self.mountFile(near))
            // The server's files change behind the paused upload; a later second keeps their times distinct.
            try await Task.sleep(nanoseconds: 1_200_000_000)
            try agreed.write(to: self.remote.appendingPathComponent(same))
            try Data(theirs.utf8).write(to: self.remote.appendingPathComponent(both))
            try nearTheirs.write(to: self.remote.appendingPathComponent(near))
            try await self.engine!.resume(id)
            try await self.waitSnapshot(timeout: 90) { settled($0, conflicts: 3) }
        }
        // Checked immediately, while the Mac's NFS client may still resolve the
        // original name to the file that has just become the conflict copy.
        try await step("followups_same_size_difference_is_never_identical") {
            let item = try await conflict(near)
            let evidence = ConflictEvidence.gather(item: item, mountPath: self.mountRoot.path, allowsKeepLocal: true, fetchLimit: ConflictEvidence.smallFetchLimit)
            try require(evidence.comparison == .different && evidence.server?.text == String(decoding: nearTheirs, as: UTF8.self)
                        && evidence.mine?.text == String(decoding: nearMine, as: UTF8.self),
                        "Server version not read as itself: comparison=\(evidence.comparison) server=\(String(describing: evidence.server?.text)) mine=\(String(describing: evidence.mine?.text))")
            guard let copyPath = item.conflictCopy?.path else { throw CheckError("Conflict lacks its two paths") }
            var trashed = false
            do {
                _ = try ConflictCleanup.setAside(item, mountPath: self.mountRoot.path, staging: self.options.work.appendingPathComponent("followups-staging")) { _ in trashed = true; return nil }
                throw CheckError("A copy that differs from its original was accepted for clearing")
            } catch let error as CheckError { throw error } catch {}
            try require(!trashed && remoteData(copyPath) == nearMine && remoteData(near) == nearTheirs, "A differing copy was touched")
            try await self.engine!.resolveConflict(id, operationID: item.id, resolution: "keepBoth")
            try await self.waitSnapshot(timeout: 60) { settled($0, conflicts: 2) }
        }
        try await step("followups_identical_copy_cleared") {
            let item = try await conflict(same)
            let evidence = ConflictEvidence.gather(item: item, mountPath: self.mountRoot.path, allowsKeepLocal: true, fetchLimit: ConflictEvidence.smallFetchLimit)
            try require(evidence.comparison == .identical, "Two equal versions were not recognised as identical: \(evidence.comparison)")
            guard let copyPath = item.conflictCopy?.path, let copy = ConflictEvidence.localURL(copyPath, mountPath: self.mountRoot.path),
                  let original = ConflictEvidence.localURL(same, mountPath: self.mountRoot.path) else { throw CheckError("Conflict lacks its two paths") }
            try await waitRemote("the conflict copy") { remoteData(copyPath) == agreed }
            let bin = self.options.work.appendingPathComponent("followups-trash", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let kept = try ConflictCleanup.setAside(item, mountPath: self.mountRoot.path, staging: self.options.work.appendingPathComponent("followups-staging")) { url in
                let target = bin.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: target)
                return target
            }
            try require(kept.flatMap { try? Data(contentsOf: $0) } == agreed, "The copy set aside does not hold the compared bytes")
            try await self.engine!.resolveConflict(id, operationID: item.id, resolution: "keepRemote")
            try FileManager.default.removeItem(at: copy)
            try await self.waitSnapshot(timeout: 90) { settled($0, conflicts: 1) }
            try await waitRemote("the copy removed and the original untouched") { remoteData(copyPath) == nil && remoteData(same) == agreed }
            try require(try Data(contentsOf: original) == agreed && !FileManager.default.fileExists(atPath: copy.path),
                        "The mounted folder still lists the copy, or the original changed")
            self.report.scope += " Follow-ups: an identical conflict copy was set aside, its conflict settled and the copy removed by name over NFS."
        }
        try await step("followups_merged_text_saved_over_server_version") {
            let item = try await conflict(both)
            let evidence = ConflictEvidence.gather(item: item, mountPath: self.mountRoot.path, allowsKeepLocal: true, fetchLimit: ConflictEvidence.smallFetchLimit)
            try require(ConflictAdvisor.canMerge(evidence) && evidence.server?.text == theirs && evidence.mine?.text == mine,
                        "The two versions were not read as the expected complete texts: comparison=\(evidence.comparison) server=\(String(describing: evidence.server?.text)) mine=\(String(describing: evidence.mine?.text))")
            let reply = try JSONSerialization.data(withJSONObject: ["merged": merged, "summary": "fixture", "notes": [String]()])
            let result = try ConflictAdvisor.validateMerge(reply, provider: .claude, evidence: evidence)
            try require(result.text == merged && result.missingFromServerCount + result.missingFromMineCount == 0, "Merged fixture text was altered or reported lossy")
            guard let copyPath = item.conflictCopy?.path, let original = ConflictEvidence.localURL(both, mountPath: self.mountRoot.path) else {
                throw CheckError("Conflict lacks its two paths")
            }
            try ConflictMerge.overwrite(original, with: Data(result.text.utf8), restoring: Data(theirs.utf8))
            try await self.engine!.resolveConflict(id, operationID: item.id, resolution: "keepRemote")
            try await self.waitSnapshot(timeout: 90) { settled($0, conflicts: 0) }
            try await waitRemote("the merged text on the server and this Mac's version kept as its copy") {
                remoteData(both) == Data(merged.utf8) && remoteData(copyPath) == Data(mine.utf8)
            }
            try require(try Data(contentsOf: original) == Data(merged.utf8), "The mounted file does not hold the merged text")
            self.report.scope += " A merged text was saved over a conflicted original and uploaded; the Mac's version stayed as its copy."
        }
        try await step("followups_runtime_flush") { try await self.flush() }
        try await disconnect("followups_normal_disconnect")
    }
    func connect(_ name: String) async throws {
        try await step(name) {
            if self.engine == nil { self.engine = self.newEngine() }
            await self.engine!.recover([self.profile!])
            let reconnect = await self.engine!.canReconnect(self.profile!.id), hasSession = await self.engine!.hasSession(self.profile!.id)
            if reconnect || !hasSession {
                try await self.engine!.connect(self.profile!, secret: ConnectionSecret(password: self.profile!.usesOpenSSH ? "" : fixturePassword))
            }
            let value = await self.engine!.snapshot(self.profile!.id); self.sample(value)
            try require(value.engineVersion == 2 && value.initialized && !value.identityBlocked && value.phase == .mounted,
                "Not an initialized v2 mount: \(value.message) \(value.lastError)")
            try require(value.mountPath == self.mountRoot.path && actualNFSMount(self.mountRoot.path, name: self.profile!.name), "Expected real loopback NFS mount not found under work/mounts")
        }
    }
    func disconnect(_ name: String) async throws {
        try await step(name) {
            self.sample(await self.engine!.snapshot(self.profile!.id))
            try await self.engine!.disconnect(self.profile!.id, timeout: 15)
            let hasSession = await self.engine!.hasSession(self.profile!.id)
            try require(!hasSession && !hasMount(self.mountRoot.path), "Normal disconnect retained service or mount")
            try require(FileManager.default.fileExists(atPath: self.paths.offline(self.profile!.id).path), "Disconnect removed persistent storage")
            self.sample(await self.engine!.snapshot(self.profile!.id))
        }
    }
    func waitSnapshot(timeout: Double, _ predicate: (MountSnapshot) -> Bool) async throws {
        let deadline = now() + timeout
        while now() < deadline {
            let value = await engine!.snapshot(profile!.id); sample(value)
            try require(value.engineVersion == 2 && value.initialized && value.phase == .mounted && !value.identityBlocked,
                "Service failed: \(value.message) \(value.lastError)")
            if predicate(value) { return }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw CheckError("Status deadline exceeded: queued=\(report.queued), lastError=\(report.snapshot?.lastError ?? "")")
    }
    func waitForRemoteCommit() async throws {
        report.remoteDeadlineSeconds = options.remoteDeadlineSeconds
        let deadline = now() + Double(options.remoteDeadlineSeconds)
        var mismatch = "remote bytes not checked"
        while now() < deadline {
            let value = await engine!.snapshot(profile!.id); sample(value)
            try require(value.phase == .mounted && value.initialized && !value.identityBlocked, "Service failed while settling: \(value.message)")
            if value.online && value.queued == 0 && value.uploading == 0 && value.errors == 0 && value.conflicts == 0 && !value.outOfSpace {
                do { try verifyFiles(at: remote); return } catch { mismatch = error.localizedDescription }
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw CheckError("Remote deadline exceeded: \(mismatch); queued=\(report.queued), errors=\(report.snapshot?.errors ?? 0), conflicts=\(report.snapshot?.conflicts ?? 0), lastError=\(report.snapshot?.lastError ?? "")")
    }
    func create(_ suffix: String, data: Data) throws {
        let path = manifest!.namespace + "/" + suffix, entry = try storeExpected(manifest!.namespace + "/" + suffix, data: data)
        try writeSynced(data, to: mountFile(path))
        manifest!.files[path] = entry; try saveManifest()
    }
    func measureLocalReads() async throws {
        try await measureDirectoryWarm()
        try await measureLargeFileReads()
    }
    func measureDirectoryWarm() async throws {
        try await step("local_directory_warm_p95") {
            let directory = self.mountFile(self.manifest!.namespace + "/small")
            _ = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            var samples: [Double] = []
            samples.reserveCapacity(20)
            var lastEntries: [URL] = []
            for _ in 0..<20 {
                let start = now()
                let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                let elapsed = now() - start
                // Sampling/bookkeeping and inventory checks follow the measured operation.
                samples.append(elapsed * 1000)
                lastEntries = entries
            }
            self.report.timings["directory_warm_p95_milliseconds"] = samples.sorted()[18]
            let prefix = self.manifest!.namespace + "/small/"
            let expectedNames = Set(self.manifest!.files.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
            try require(lastEntries.count == expectedNames.count && Set(lastEntries.map(\.lastPathComponent)) == expectedNames,
                "Warm directory inventory differs from small-file manifest")
        }
    }
    func measureLargeFileReads() async throws {
        try await step("local_large_file_read") {
            let path = self.manifest!.namespace + "/large.bin", url = self.mountFile(path)
            guard let entry = self.manifest!.files[path] else { throw CheckError("Missing large-file expectation") }
            let expected = try Data(contentsOf: self.expected.appendingPathComponent(entry.payload))
            try require(expected.count == entry.bytes && hash(expected) == entry.sha256, "Expected large-file payload changed")
            let labels = ["first", "warm_1", "warm_2"]
            var reads: [(data: Data, seconds: Double)] = []
            reads.reserveCapacity(labels.count)
            for _ in labels {
                let start = now()
                let actual = try Data(contentsOf: url)
                let elapsed = now() - start
                reads.append((actual, elapsed))
            }
            for (label, read) in zip(labels, reads) {
                self.report.timings["large_file_local_" + label + "_read_seconds"] = read.seconds
                self.report.timings["large_file_local_" + label + "_read_mib_per_second"] = Double(read.data.count) / 1_048_576 / max(read.seconds, 0.000001)
                try require(read.data == expected, "Local large-file \(label) read differs from expected bytes")
            }
            // Keep the earlier report keys as aliases for the first sample.
            self.report.timings["large_file_local_read_seconds"] = reads[0].seconds
            self.report.timings["large_file_local_read_mib_per_second"] = Double(reads[0].data.count) / 1_048_576 / max(reads[0].seconds, 0.000001)
        }
    }
    func measureColdLargeReads() async throws {
        try await step("online_remote_cold_large_first_and_warm_read") {
            guard let fixture = self.coldFixture else { throw CheckError("Cold fixture expectations missing") }
            let url = self.mountRoot.appendingPathComponent("preexisting/cold-large.bin")
            var reads: [(data: Data, seconds: Double)] = []
            reads.reserveCapacity(2)
            // Fresh UUID/store, metadata-only access so far, and no pin yet.
            // Expectation generation/hash and report persistence precede/follow this loop.
            for index in 0..<2 {
                let start = now()
                if index == 0 {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let prefix = try handle.read(upToCount: 4096)
                    self.report.timings["remote_cold_first_4k_seconds"] = now() - start
                    try require(prefix == fixture.large.data.prefix(4096), "Cold first 4 KiB differs")
                }
                let actual = try Data(contentsOf: url)
                let elapsed = now() - start
                reads.append((actual, elapsed))
            }
            for (label, read) in zip(["remote_cold_large", "remote_cold_large_warm"], reads) {
                self.report.timings[label + "_read_seconds"] = read.seconds
                self.report.timings[label + "_read_mib_per_second"] = Double(read.data.count) / 1_048_576 / max(read.seconds, 0.000001)
                try require(read.data == fixture.large.data && hash(read.data) == fixture.large.sha256,
                    "\(label) differs from 64 MiB 0x53 fixture")
            }
        }
    }
    func verifyColdMetadata(at root: URL) throws {
        guard let fixture = coldFixture else { throw CheckError("Cold fixture expectations missing") }
        let folder = root.appendingPathComponent("preexisting")
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        try require(entries.count == 2 && Set(entries.map(\.lastPathComponent)) == ["small", "cold-large.bin"], "Cold fixture folder inventory differs")
        let smallFolder = folder.appendingPathComponent("small")
        let small = try FileManager.default.contentsOfDirectory(at: smallFolder, includingPropertiesForKeys: nil)
        let names = Set((0..<fixture.count).map { String(format: "%05d.bin", $0) })
        try require(small.count == fixture.count && Set(small.map(\.lastPathComponent)) == names, "Cold fixture small-file inventory differs")
        for url in small {
            let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            try require(metadata.isRegularFile == true && metadata.isSymbolicLink != true && metadata.fileSize == 4096,
                "Cold fixture small-file metadata differs: \(url.lastPathComponent)")
        }
        let metadata = try folder.appendingPathComponent("cold-large.bin").resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        try require(metadata.isRegularFile == true && metadata.isSymbolicLink != true && metadata.fileSize == fixture.large.data.count,
            "Cold fixture large-file metadata differs")
    }
    func verifyColdFiles(at root: URL) throws {
        guard let fixture = coldFixture else { throw CheckError("Cold fixture expectations missing") }
        try verifyColdMetadata(at: root)
        for index in 0..<fixture.count {
            let path = "preexisting/small/" + String(format: "%05d.bin", index)
            let expected = fixture.small[index % 251]
            let actual = try Data(contentsOf: root.appendingPathComponent(path))
            try require(actual == expected.data && hash(actual) == expected.sha256, "Cold fixture bytes/hash differ: \(path)")
        }
        let actual = try Data(contentsOf: root.appendingPathComponent("preexisting/cold-large.bin"))
        try require(actual == fixture.large.data && hash(actual) == fixture.large.sha256, "Cold fixture 64 MiB bytes/hash differ")
    }
    func storeExpected(_ path: String, data: Data) throws -> FileExpectation {
        try relative(path)
        try protectedAtomicWrite(data, to: expected.appendingPathComponent(path))
        return FileExpectation(payload: path, bytes: data.count, sha256: hash(data))
    }
    func verifyFiles(at root: URL, checkInventory: Bool = true) throws {
        if checkInventory { try verifyInventory(at: root) }
        for path in manifest!.files.keys.sorted() {
            let entry = manifest!.files[path]!, wanted = try Data(contentsOf: expected.appendingPathComponent(manifest!.files[path]!.payload))
            try require(wanted.count == entry.bytes && hash(wanted) == entry.sha256, "Expected payload changed: \(path)")
            let actual = try Data(contentsOf: root.appendingPathComponent(path))
            try require(actual == wanted, "Byte mismatch: \(path), expected=\(wanted.count), actual=\(actual.count)")
        }
        for path in manifest!.absent { try require(!FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path), "Deleted/renamed source still exists: \(path)") }
    }
    func verifyInventory(at root: URL) throws {
        let namespace = manifest!.namespace, base = root.appendingPathComponent(namespace)
        var files: Set<String> = [], directories: Set<String> = [namespace], enumerationError: Error?
        guard let entries = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            errorHandler: { _, error in enumerationError = error; return false }) else { throw CheckError("Cannot enumerate fixture namespace") }
        for case let url as URL in entries {
            let suffix = url.pathComponents.dropFirst(base.pathComponents.count).joined(separator: "/"), path = namespace + "/" + url.pathComponents.dropFirst(base.pathComponents.count).joined(separator: "/")
            try require(!suffix.isEmpty, "Invalid fixture directory entry")
            let attributes = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            try require(attributes.isSymbolicLink != true, "Unexpected symlink in fixture: \(path)")
            if attributes.isDirectory == true { directories.insert(path) }
            else if attributes.isRegularFile == true { files.insert(path) }
            else { throw CheckError("Unexpected fixture node: \(path)") }
        }
        if let enumerationError { throw enumerationError }
        try require(files == Set(manifest!.files.keys), "File inventory differs: missing=\(Set(manifest!.files.keys).subtracting(files).sorted().prefix(8)), extra=\(files.subtracting(manifest!.files.keys).sorted().prefix(8))")
        try require(directories == Set(manifest!.directories), "Directory inventory differs from manifest")
    }
}

private extension CheckRun {
    func prepareProfile() async throws {
        if options.phase == .online {
            try require(!FileManager.default.fileExists(atPath: profileURL.path) && !FileManager.default.fileExists(atPath: manifestURL.path), "Existing profile/manifest preserved; use a new work directory or next phase")
            var selected = ConnectionProfile(name: "CMOfflineFixture " + options.kind.rawValue, kind: options.kind,
                endpoint: endpoint, username: fixtureUser, performance: .throughput, cacheGiB: 2, directoryCacheSeconds: options.directoryTTL ?? 1)
            if let config = options.sshConfig, let alias = options.sshAlias {
                selected.openSSH = OpenSSHOptions(host: alias, configFile: try fixturePath(config).path)
            } else if options.kind == .sftp {
                if let key = options.key { selected.knownHostsPath = try fixturePath(key).path }
                else {
                    let scan = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ssh-keyscan"),
                        arguments: ["-T", "5", "-p", String(options.port), "127.0.0.1"], timeout: 8)
                    let lines = scan.output.split(separator: "\n").filter { !$0.hasPrefix("#") }
                    try require(lines.contains(where: { $0.split(separator: " ").count >= 3 }), "Fixture SSH key scan returned no key")
                    let hosts = options.work.appendingPathComponent("fixture-known-hosts")
                    try protectedAtomicWrite(Data((lines.joined(separator: "\n") + "\n").utf8), to: hosts)
                    selected.knownHostsPath = hosts.path
                }
            }
            try await validateProfile(selected, directoryTTL: options.directoryTTL ?? 1)
            profile = selected
            let namespace = "offline-check-" + selected.id.uuidString.lowercased()
            manifest = Manifest(profileID: selected.id, kind: options.kind, port: options.port, smallFileCount: options.files ?? 32,
                coldFixtureFiles: options.coldFixtureFiles,
                directoryTTLSeconds: selected.directoryCacheSeconds,
                namespace: namespace, directories: [namespace, namespace + "/small", namespace + "/empty-dir"])
            try writeJSON(selected, profileURL); try saveManifest()
        } else {
            profile = try read(ConnectionProfile.self, profileURL)
            manifest = try read(Manifest.self, manifestURL)
            let ttl = try savedDirectoryTTL(manifest!.directoryTTLSeconds, requested: options.directoryTTL)
            try await validateProfile(profile!, directoryTTL: ttl)
            try require(manifest!.version == 1 && manifest!.profileID == profile!.id && manifest!.kind == options.kind && manifest!.port == options.port,
                "Saved manifest does not match fixture profile")
            try require(manifest!.namespace == "offline-check-" + profile!.id.uuidString.lowercased() && !manifest!.files.isEmpty, "Invalid or missing baseline manifest")
            if let count = options.files { try require(count == manifest!.smallFileCount, "--files differs from saved baseline") }
            let coldCount = manifest!.coldFixtureFiles ?? 0
            try require((0...65536).contains(coldCount), "Invalid saved cold-fixture count")
            if let count = options.coldFixtureFiles { try require(count == coldCount, "--cold-fixture-files differs from saved baseline") }
            for path in manifest!.directories + Array(manifest!.files.keys) + manifest!.absent {
                try relative(path)
                try require(path == manifest!.namespace || path.hasPrefix(manifest!.namespace + "/"), "Manifest escapes fixture namespace")
            }
            for entry in manifest!.files.values { try relative(entry.payload) }
        }
        report.profileID = profile!.id; report.smallFileCount = manifest!.smallFileCount
        report.directoryTTLSeconds = profile!.directoryCacheSeconds
    }
    var endpoint: String { "\(options.kind == .webdav ? "http" : options.kind.rawValue)://127.0.0.1:\(options.port)" + (options.kind == .webdav ? "/" : "") }
    func validateProfile(_ profile: ConnectionProfile, directoryTTL: Int) async throws {
        try require(profile.name == "CMOfflineFixture " + options.kind.rawValue && profile.kind == options.kind && profile.endpoint == endpoint &&
            profile.username == fixtureUser && profile.remotePath.isEmpty && profile.engineVersion == 2 &&
            (1...300).contains(directoryTTL) && profile.directoryCacheSeconds == directoryTTL &&
            profile.performance == .throughput && !profile.readOnly, "Refusing non-fixture profile or changed target/tuning")
        if profile.usesOpenSSH, let ssh = profile.openSSH {
            _ = try fixturePath(ssh.configFile)
            if let config = options.sshConfig { try require(try fixturePath(config).path == ssh.configFile && options.sshAlias == ssh.host, "SSH arguments differ from saved profile") }
            let parsed = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ssh"), arguments: ["-G"] + ssh.arguments, timeout: 8)
            try require(parsed.status == 0, "Cannot evaluate fixture SSH configuration")
            var fields: [String: [String]] = [:]
            for line in parsed.output.split(separator: "\n") {
                let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count == 2 { fields[String(parts[0]), default: []].append(String(parts[1])) }
            }
            try require(fields["hostname"] == ["127.0.0.1"] && fields["user"] == [fixtureUser] && fields["port"] == [String(options.port)], "OpenSSH effective target is not this loopback fixture")
            for key in ["proxyjump", "proxycommand"] { try require(fields[key] == nil || fields[key] == ["none"], "Fixture SSH must not traverse another proxy/jump service") }
            guard let identities = fields["identityfile"], !identities.isEmpty else { throw CheckError("Fixture SSH needs explicit isolated IdentityFile") }
            for identity in identities { _ = try fixturePath(identity) }
            if let agent = fields["identityagent"]?.first, agent != "none" { _ = try fixturePath(agent) }
            else if fields["identityagent"] == nil { try require(ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] == nil, "Set fixture IdentityAgent none or an isolated socket") }
            if let control = fields["controlpath"]?.first, control != "none" { _ = try fixturePath(control, mustExist: false) }
        } else if profile.kind == .sftp {
            _ = try fixturePath(profile.knownHostsPath)
            try require(profile.privateKeyPath.isEmpty && profile.hostKeys.isEmpty, "Internal SFTP uses fixture password and isolated known_hosts only")
            if let key = options.key { try require(try fixturePath(key).path == profile.knownHostsPath, "--key differs from saved known_hosts") }
        }
        try profile.validate()
    }
    func validateReportPath() throws {
        try rejectNFSLocation(options.report)
        let defaults = AppPaths()
        try require(!within(options.report, defaults.root) && !within(options.report, defaults.mounts), "Report targets real Harborleaf data")
        for root in [paths.root, paths.mounts, remote, expected] { try require(!within(options.report, root), "Report cannot overwrite stores, NFS files or expected payloads") }
        for url in [profileURL, manifestURL, options.work.appendingPathComponent("server-ready.json")] {
            try require(options.report != url, "Report would overwrite fixture metadata")
        }
    }
    func validateWork() throws {
        let defaults = AppPaths(), work = options.work
        try require(!["/", "/tmp", "/private/tmp", "/var", "/private/var", "/Users", "/Volumes"].contains(work.path) &&
            !within(defaults.root, work) && !within(defaults.mounts, work) && !within(work, defaults.root) && !within(work, defaults.mounts), "--work must be a dedicated isolated directory")
        try rejectNFSLocation(work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for root in [paths.root, paths.mounts, remote, expected] {
            try require(within(canonical(root), canonical(work)), "Fixture child resolves outside work")
            try rejectNFSLocation(root)
        }
        var directory: ObjCBool = false
        try require(FileManager.default.fileExists(atPath: remote.path, isDirectory: &directory) && directory.boolValue, "Harness must prepare work/remote")
        lockDescriptor = open(work.appendingPathComponent("offline-check.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        try require(lockDescriptor >= 0 && flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0, "Another check owns this work directory")
    }
    func fixturePath(_ path: String, mustExist: Bool = true) throws -> URL {
        let url = try absolute(path)
        try require(within(canonical(url), canonical(options.work)), "SSH fixture path is outside work")
        if mustExist { try require(FileManager.default.fileExists(atPath: url.path), "Missing isolated SSH fixture file") }
        return url
    }
    func requirePort(open expectedOpen: Bool) async throws {
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/nc"),
            arguments: ["-z", "-G", "1", "127.0.0.1", String(options.port)], timeout: 3)
        try require((result.status == 0) == expectedOpen, expectedOpen ? "Fixture port is closed" : "Offline phase refused: fixture port is open")
    }
    func stopFixture(_ pid: Int32) async throws {
        let ready = try read(FixtureReady.self, options.work.appendingPathComponent("server-ready.json"))
        try require(ready.pid == pid && ready.port == options.port && ready.kind == options.kind.rawValue, "--server-pid does not match ready file")
        let born = birth(pid), executable = executablePath(pid), args = try processArguments(pid)
        try require(!born.isEmpty && URL(fileURLWithPath: executable).lastPathComponent.hasPrefix("python"), "Specified PID is not an inspectable Python fixture")
        let script = canonical(repository.appendingPathComponent("scripts/protocol-fixture.py"))
        try require(args.contains(where: { canonical(URL(fileURLWithPath: $0, relativeTo: repository)).path == script.path }) && args.contains(options.kind.rawValue), "PID is not protocol-fixture.py for this kind")
        try require(argumentValue("--root", args).map { canonical(URL(fileURLWithPath: $0)).path } == canonical(remote).path &&
            argumentValue("--port", args) == String(options.port) &&
            argumentValue("--ready", args).map { canonical(URL(fileURLWithPath: $0)).path } == canonical(options.work.appendingPathComponent("server-ready.json")).path,
            "Specified PID has different root, port or ready path")
        try require(birth(pid) == born && executablePath(pid) == executable, "Fixture PID identity changed before SIGTERM")
        guard kill(pid, SIGTERM) == 0 else { throw posixError("Fixture SIGTERM") }
        let deadline = now() + 10
        while birth(pid) == born && executablePath(pid) == executable && now() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        try require(birth(pid) != born || executablePath(pid) != executable, "Fixture did not exit; no force kill attempted")
        try await requirePort(open: false)
    }
    func flush() async throws {
        let journal = try read(ControlJournal.self, paths.session(profile!.id))
        try require(journal.engineVersion == 2 && journal.id == profile!.id && journal.mountPath == mountRoot.path &&
            journal.storePath == paths.offline(profile!.id).path && journal.binaryPath == offlineBinary.resolvingSymlinksInPath().path &&
            journal.pid > 0 && journal.controlPort > 0 && journal.token.count >= 32 && !journal.token.contains("\r") && !journal.token.contains("\n") &&
            birth(journal.pid) == journal.processBirth && executablePath(journal.pid) == journal.binaryPath, "Unverified fixture service journal")
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]; config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 5; config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        func request(_ endpoint: String, body: Data? = nil) async throws -> Data {
            let url = URL(string: "http://127.0.0.1:\(journal.controlPort)/v1/\(endpoint)")!
            var request = URLRequest(url: url); request.timeoutInterval = 5
            request.httpMethod = body == nil ? "GET" : "POST"; request.httpBody = body
            request.setValue("Bearer " + journal.token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await session.data(for: request)
            try require(data.count <= 1_048_576 && (response as? HTTPURLResponse)?.statusCode == 200 && response.url == url, "Fixture control request failed; token and body omitted")
            return data
        }
        struct Identity: Decodable { var version: Int; var pid: Int32; var volumeID: UUID }
        let status = try JSONDecoder().decode(Identity.self, from: await request("status"))
        try require(status.version == 2 && status.pid == journal.pid && status.volumeID == profile!.id, "Fixture status version/PID/volume mismatch")
        try require(birth(journal.pid) == journal.processBirth && executablePath(journal.pid) == journal.binaryPath, "Fixture worker changed before flush")
        struct Result: Decodable { var ok: Bool }
        let result = try JSONDecoder().decode(Result.self, from: await request("action", body: Data("{\"action\":\"flush\"}".utf8)))
        try require(result.ok, "Service did not acknowledge local flush")
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
private func savedDirectoryTTL(_ recorded: Int?, requested: Int?) throws -> Int {
    // Baselines written before this option used a fixed one-second TTL.
    let ttl = recorded ?? 1
    guard (1...300).contains(ttl) else { throw CheckError("Invalid saved directory TTL") }
    if let requested, requested != ttl { throw CheckError("--directory-ttl differs from saved baseline") }
    return ttl
}
private func offlineTTLWaitNanoseconds(_ ttl: Int) -> UInt64 {
    UInt64(ttl) * 1_000_000_000 + 1_300_000_000
}
private func now() -> Double { ProcessInfo.processInfo.systemUptime }
private func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
private func canonical(_ url: URL) -> URL {
    if let path = realpath(url.path, nil) { defer { free(path) }; return URL(fileURLWithPath: String(cString: path)) }
    guard url.path != "/" else { return url }
    return canonical(url.deletingLastPathComponent()).appendingPathComponent(url.lastPathComponent)
}
private func absolute(_ value: String, isDirectory: Bool = false) throws -> URL {
    guard value.hasPrefix("/"), !value.contains("\0"), !value.contains("\n"), !value.contains("\r"),
          !value.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw CheckError("Expected absolute path without . or ..") }
    let supplied = URL(fileURLWithPath: value, isDirectory: isDirectory)
    try rejectNFSLocation(supplied)
    let resolved = canonical(supplied)
    try rejectNFSLocation(resolved)
    return resolved
}
private func within(_ child: URL, _ parent: URL) -> Bool {
    let prefix = canonical(parent).pathComponents, parts = canonical(child).pathComponents
    return parts.count >= prefix.count && Array(parts.prefix(prefix.count)) == prefix
}
private func require(_ condition: Bool, _ message: String) throws { if !condition { throw CheckError(message) } }
private func relative(_ value: String) throws {
    try require(!value.isEmpty && !value.hasPrefix("/") && !value.contains("\\") && !value.contains("\0") && !value.contains("\n") && !value.contains("\r") &&
        !value.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }), "Invalid fixture-relative path")
}
private func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T { try JSONDecoder().decode(type, from: Data(contentsOf: url)) }
private func writeJSON<T: Encodable>(_ value: T, _ url: URL) throws {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
    try protectedAtomicWrite(encoder.encode(value), to: url)
}
private func posixError(_ operation: String) -> Error {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "\(operation): \(String(cString: strerror(errno)))"])
}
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
private func birth(_ pid: Int32) -> String {
    var info = proc_bsdinfo()
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size else { return "" }
    return "\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
}
private func executablePath(_ pid: Int32) -> String {
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
    return String(cString: buffer)
}
private func processArguments(_ pid: Int32) throws -> [String] {
    var query = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
    guard sysctl(&query, UInt32(query.count), nil, &size, nil, 0) == 0, (4...1_048_576).contains(size) else { throw posixError("Fixture argv inspection") }
    var bytes = [UInt8](repeating: 0, count: size)
    guard sysctl(&query, UInt32(query.count), &bytes, &size, nil, 0) == 0 else { throw posixError("Fixture argv read") }
    let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
    try require((1...256).contains(count), "Invalid fixture argc")
    var cursor = 4
    while cursor < size && bytes[cursor] != 0 { cursor += 1 }
    while cursor < size && bytes[cursor] == 0 { cursor += 1 }
    var args: [String] = []
    for _ in 0..<count {
        let start = cursor
        while cursor < size && bytes[cursor] != 0 { cursor += 1 }
        try require(cursor < size, "Incomplete fixture argv")
        args.append(String(decoding: bytes[start..<cursor], as: UTF8.self)); cursor += 1
    }
    return args
}
private func argumentValue(_ name: String, _ args: [String]) -> String? {
    if let index = args.firstIndex(of: name), index + 1 < args.count { return args[index + 1] }
    return args.first(where: { $0.hasPrefix(name + "=") }).map { String($0.dropFirst(name.count + 1)) }
}
private func mounts() -> [(path: String, source: String, type: String)] {
    var pointer: UnsafeMutablePointer<statfs>?
    let count = getmntinfo(&pointer, MNT_NOWAIT)
    guard count > 0, let pointer else { return [] }
    return (0..<Int(count)).map { index in
        var entry = pointer[index]
        func text<T>(_ field: inout T) -> String { withUnsafePointer(to: &field) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) } } }
        return (text(&entry.f_mntonname), text(&entry.f_mntfromname), text(&entry.f_fstypename))
    }
}
// Compare mount-table strings without stat/realpath on unrelated mounted volumes.
private func mountComponents(_ path: String) -> [String] {
    var parts = path.split(separator: "/").map(String.init)
    if parts.count >= 2 && parts[0] == "private" && ["var", "tmp"].contains(parts[1]) { parts.removeFirst() }
    return parts
}
private func actualNFSMount(_ path: String, name: String) -> Bool { mounts().contains { $0.type == "nfs" && ["127.0.0.1:/", "127.0.0.1:/" + name].contains($0.source) && mountComponents($0.path) == mountComponents(path) } }
private func hasMount(_ path: String) -> Bool { mounts().contains { mountComponents($0.path) == mountComponents(path) } }
private func rejectNFSLocation(_ url: URL) throws {
    let parts = mountComponents(url.path)
    try require(!mounts().contains(where: { $0.type == "nfs" && parts.starts(with: mountComponents($0.path)) }), "Refusing existing NFS location for fixture artifacts")
}
