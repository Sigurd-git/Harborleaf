import CloudMountCore
import CryptoKit
import Darwin
import Foundation

private struct SSHReport: Codable {
    var date: String
    var scope = "Independent loopback public-key-only SFTP server, isolated OpenSSH config/master/agent. No user SSH configuration or credentials used."
    var engineVersion = 1
    var firstConnectionDiagnostics: [String: String] = [:]
    var checks: [String] = []
    var smallFileCount: Int = 256
    var smallFileBytes: Int = 4096
    var nfsSaveSeconds: Double = 0
    var nfsRemoteCommitSeconds: Double = 0
    var batchUploadSeconds: Double = 0
    var sshConnectionsDuringMaster: Int = 0
    var authenticationsDuringMaster: Int = 0
    var sftpSessionsDuringMaster: Int = 0
    var verificationDeadlineSeconds: Double = 120
    var queueDeadlineSeconds: Double = 60
    var byteVerificationPolling = "Check final indexed file before each complete byte scan"
}

@main
private struct SSHCheckMain {
    static func main() async {
        setbuf(stdout, nil)
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--help"] || arguments == ["-h"] {
            print("cloudmount-ssh-check [--many-small-files] [--offline-engine] [--runtime-alias-change]")
            print("--offline-engine exercises the v2 service; reports use validation-openssh-offline[-4096].json.")
            print("--runtime-alias-change requires --offline-engine; tests queued replay against a second isolated fixture endpoint.")
            return
        }
        guard arguments.allSatisfy({ ["--many-small-files", "--offline-engine", "--runtime-alias-change"].contains($0) }), Set(arguments).count == arguments.count else {
            fputs("Unknown or duplicate argument. Use --help.\n", stderr); exit(2)
        }
        let offlineEngine = arguments.contains("--offline-engine")
        let runtimeAliasChange = arguments.contains("--runtime-alias-change")
        guard !runtimeAliasChange || offlineEngine else {
            fputs("--runtime-alias-change requires --offline-engine.\n", stderr); exit(2)
        }
        let repository = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("cmssh-" + UUID().uuidString.prefix(8), isDirectory: true)
        let paths = AppPaths(root: root.appendingPathComponent("app"), mounts: root.appendingPathComponent("mounts"))
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        let environment = ProcessInfo.processInfo.environment
        let binary = environment["CLOUDMOUNT_TEST_RCLONE_BINARY"].map { URL(fileURLWithPath: $0) }
            ?? repository.appendingPathComponent("Vendor/rclone/\(arch)/rclone")
        let offlineBinary = environment["CLOUDMOUNT_TEST_SERVICE_BINARY"].map { URL(fileURLWithPath: $0) }
            ?? repository.appendingPathComponent("Engine/bin/cloudmount-service")
        let engine = MountEngine(binaryURL: binary, offlineBinaryURL: offlineEngine ? offlineBinary : nil, paths: paths)
        var selected: ConnectionProfile?
        var fixturePID: Int32?
        var agentPID: Int32?
        var fixtureBirth = "", agentBirth = ""
        let config = root.appendingPathComponent("config with \"quotes\"")
        let host = "cloudmount-fixture-alias"
        var masterStarted = false
        var masterIdentity = ""
        let statsURL = root.appendingPathComponent("ssh-stats.json")
        var fixtureProcess: Process?
        var fixtureLog: FileHandle?
        do {
            try require(FileManager.default.isExecutableFile(atPath: binary.path), "Missing development rclone binary")
            if offlineEngine { try require(FileManager.default.isExecutableFile(atPath: offlineBinary.path), "Missing development offline service binary") }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let remote = root.appendingPathComponent("remote", isDirectory: true)
            try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
            let port = try freePort(), forwardPort = try freePort()
            let identity = root.appendingPathComponent("test identity")
            _ = try await successful("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", identity.path])
            let uv = ProcessInfo.processInfo.environment["CLOUDMOUNT_UV"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/uv").path
            let ready = root.appendingPathComponent("ready.json")
            let serverKey = root.appendingPathComponent("server-key")
            let log = root.appendingPathComponent("fixture.log")
            FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
            fixtureLog = try FileHandle(forWritingTo: log)
            let fixture = Process(); fixture.executableURL = URL(fileURLWithPath: uv)
            fixture.currentDirectoryURL = repository
            fixture.arguments = ["run", "--no-sync", "python", "scripts/protocol-fixture.py", "sftp", "--root", remote.path,
                                 "--port", String(port), "--ready", ready.path, "--key", serverKey.path,
                                 "--authorized-key", identity.path + ".pub", "--stats", statsURL.path]
            fixture.standardOutput = fixtureLog; fixture.standardError = fixtureLog
            try fixture.run(); fixtureProcess = fixture
            try await eventually(timeout: 15) {
                if let info = try? json(ready), let pid = info["pid"] as? Int {
                    fixturePID = Int32(pid); fixtureBirth = processBirth(Int32(pid)); return !fixtureBirth.isEmpty
                }
                return false
            }
            // Trust only the key just generated by our independent local fixture; no TOFU scan.
            let publicKey = try await successful("/usr/bin/ssh-keygen", ["-y", "-f", serverKey.path])
            let knownHosts = root.appendingPathComponent("known hosts")
            try Data("[127.0.0.1]:\(port) \(publicKey.output.trimmingCharacters(in: .whitespacesAndNewlines))\n".utf8).write(to: knownHosts)
            let include = root.appendingPathComponent("included ssh config")
            let control = root.appendingPathComponent("master.sock")
            // Quoted Include/config paths exercise both OpenSSH parsing and rclone CSV argv.
            let configuration = """
            Host \(host)
              HostName 127.0.0.1
              Port \(port)
              User cloudmount-test
              IdentityFile \(sshQuote(identity.path))
              IdentitiesOnly yes
              IdentityAgent none
              UserKnownHostsFile \(sshQuote(knownHosts.path))
              ControlMaster auto
              ControlPersist 60
              ControlPath \(sshQuote(control.path))
              LocalForward 127.0.0.1:\(forwardPort) 127.0.0.1:\(port)
              ExitOnForwardFailure yes
              RequestTTY force
              RemoteCommand deliberately-not-sftp
            """
            try Data(configuration.utf8).write(to: include)
            try Data("Include \(sshQuote(include.path))\n".utf8).write(to: config)
            for file in [config, include, knownHosts] { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
            var report = SSHReport(date: ISO8601DateFormatter().string(from: Date()))
            report.engineVersion = offlineEngine ? 2 : 1
            report.queueDeadlineSeconds = offlineEngine ? 600 : 60
            if offlineEngine {
                report.scope = "Real Swift MountEngine v2/system NFS through cloudmount-service; independent loopback public-key-only SFTP fixture and isolated OpenSSH config/master/agent. Direct key, ProxyJump and agent profiles connect/read/normal-disconnect. Batch timing includes local import, clean queue and every remote byte. No user SSH configuration or credentials used."
                if runtimeAliasChange { report.scope += " Runtime alias port rewrite must block queued replay; normal disconnect retains the operation, restoring the original target resumes it and leaves the second endpoint untouched." }
            }
            if CommandLine.arguments.contains("--many-small-files") { report.smallFileCount = 4096 }
            let effective = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ssh", isDirectory: false), arguments: ["-F", config.path, "-G", host], timeout: 8)
            try require(effective.status == 0, "Cannot evaluate isolated SSH alias; raw diagnostics omitted")
            try require(effective.output.contains("user cloudmount-test") && effective.output.contains("hostname 127.0.0.1") && effective.output.contains("port \(port)"), "SSH config alias / Include resolution failed")
            report.checks += ["alias-include-user-host-port-resolution", "quoted-config-and-key-paths"]

            print("[OpenSSH] Starting existing master with its own live local tunnel…")
            _ = try await successful("/usr/bin/ssh", ["-F", config.path, "-M", "-N", "-f", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", host])
            masterStarted = true
            let before = try await successful("/usr/bin/ssh", ["-F", config.path, "-O", "check", host])
            try require(before.error.contains("Master running"), "Master did not start")
            masterIdentity = before.error
            // Connecting to the forwarding listener proves it is usable, not only bound.
            try await verifyTunnel(uv: uv, repository: repository, port: forwardPort)
            let transportBaseline = try stats(statsURL)
            try require(transportBaseline["authenticated"] == 1, "Expected one public-key authenticated master")
            report.checks += ["public-key-only-authentication", "existing-master-and-local-tunnel"]

            let profile = ConnectionProfile(name: "OpenSSH fixture", kind: .sftp, performance: .balanced, cacheGiB: 2,
                                            openSSH: OpenSSHOptions(host: host, configFile: config.path))
            selected = profile
            let large = Data(repeating: 0x5A, count: 8 * 1024 * 1024)
            try large.write(to: remote.appendingPathComponent("large.bin"))
            try await engine.connect(profile, secret: ConnectionSecret(password: "must-be-ignored", keyPassphrase: "must-be-ignored"))
            let initial = await engine.snapshot(profile.id)
            try require(initial.engineVersion == report.engineVersion && initial.phase == .mounted &&
                (!offlineEngine || (initial.initialized && !initial.identityBlocked)), "Unexpected engine version or uninitialized SSH mount")
            let mounted = URL(fileURLWithPath: initial.mountPath, isDirectory: true)
            try require(mounted.path == paths.mount(profile).path, "SSH mount is outside the isolated fixture profile")
            try require(SHA256.hash(data: Data(contentsOf: mounted.appendingPathComponent("large.bin"))) == SHA256.hash(data: large), "Mounted large-file checksum failed")
            report.checks += ["real-nfs-mount-through-openssh", "large-file-sha256", "config-remotecommand-and-tty-overridden", "config-localforward-not-duplicated"]

            print("[OpenSSH] Saving \(report.smallFileCount) small files and checking remote contents…")
            let writes = mounted.appendingPathComponent("writes", isDirectory: true)
            try FileManager.default.createDirectory(at: writes, withIntermediateDirectories: true)
            let start = uptimeSeconds()
            for index in 0..<report.smallFileCount {
                try Data(repeating: UInt8(truncatingIfNeeded: index), count: 4096).write(to: writes.appendingPathComponent("\(index).bin"))
            }
            report.nfsSaveSeconds = uptimeSeconds() - start
            // A functional drain window scales with the workload. Preserve
            // actual elapsed time in the report; this does not relax a speed
            // gate or turn an earlier deadline failure into a performance pass.
            report.verificationDeadlineSeconds = offlineEngine && report.smallFileCount > 256 ? 600 : 120
            try await eventually(timeout: report.verificationDeadlineSeconds) { try filesMatch(remote.appendingPathComponent("writes"), count: report.smallFileCount) }
            report.nfsRemoteCommitSeconds = uptimeSeconds() - start
            try await cleanQueue(engine, profile.id)
            report.checks.append("small-file-nfs-save-and-every-remote-byte")
            let source = root.appendingPathComponent("batch source", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            for index in 0..<report.smallFileCount {
                try Data(repeating: UInt8(truncatingIfNeeded: index), count: 4096).write(to: source.appendingPathComponent("\(index).bin"))
            }
            let batchStart = uptimeSeconds()
            try await engine.upload(profile.id, source: source)
            if offlineEngine {
                // v2 import acknowledgement means durable local data, not remote completion.
                try await cleanQueue(engine, profile.id)
                try await eventually(timeout: 180) { try filesMatch(remote, count: report.smallFileCount) }
                try await cleanQueue(engine, profile.id)
            }
            report.batchUploadSeconds = uptimeSeconds() - batchStart
            try require(filesMatch(remote, count: report.smallFileCount), "Batch-upload remote verification failed")
            if !offlineEngine { try await cleanQueue(engine, profile.id) }
            report.checks.append("parallel-batch-upload-every-remote-byte")

            let during = try stats(statsURL)
            try require(during["connections"] == transportBaseline["connections"] && during["authenticated"] == 1, "SFTP opened new SSH transports instead of reusing master")
            try require((during["sftp_sessions"] ?? 0) > 1, "Parallel SFTP channels were not exercised")
            report.sshConnectionsDuringMaster = 1
            report.authenticationsDuringMaster = during["authenticated"] ?? 0
            report.sftpSessionsDuringMaster = during["sftp_sessions"] ?? 0
            let masterDuring = try await successful("/usr/bin/ssh", ["-F", config.path, "-O", "check", host])
            try require(masterDuring.error == before.error, "Master PID changed")
            report.checks += ["same-master-pid-through-preflight-and-transfers", "one-authenticated-ssh-transport-multiple-sftp-channels"]
            try await engine.disconnect(profile.id)
            let primaryHasSession = await engine.hasSession(profile.id)
            try require(!primaryHasSession && !fixtureMounted(paths.mount(profile).path), "Primary SSH session retained a service or mount after normal disconnect")
            selected = nil
            let after = try await successful("/usr/bin/ssh", ["-F", config.path, "-O", "check", host])
            try require(after.error == before.error, "Disconnect closed the external master")
            try await verifyTunnel(uv: uv, repository: repository, port: forwardPort)
            report.checks += [offlineEngine ? "normal-unmount-and-offline-store-preserved" : "normal-unmount-and-cache-drain", "external-master-and-tunnel-survive-disconnect"]
            if offlineEngine { try require(FileManager.default.fileExists(atPath: paths.offline(profile.id).path), "Disconnect removed offline store") }

            // Without a master, OpenSSH still loads the configured key itself.
            try await exitOwnedMaster(config: config, host: host, identity: masterIdentity)
            masterStarted = false
            let directInclude = root.appendingPathComponent("direct config")
            let directConfig = configuration.replacingOccurrences(of: "ControlMaster auto", with: "ControlMaster no")
                .replacingOccurrences(of: "ControlPersist 60", with: "ControlPersist no")
            try Data(directConfig.utf8).write(to: directInclude)
            let direct = ConnectionProfile(name: "Direct SSH", kind: .sftp, openSSH: OpenSSHOptions(host: host, configFile: directInclude.path))
            if offlineEngine {
                selected = direct
                try await engine.testConnection(direct, secret: ConnectionSecret())
                let probeHasSession = await engine.hasSession(direct.id)
                try require(!probeHasSession && !FileManager.default.fileExists(atPath: paths.offline(direct.id).path),
                            "Read-only probe started a mount or initialized an offline store")
                report.checks.append("read-only-connection-probe-without-session")
                try await verifyEngineProfile(engine, direct, paths: paths, large: large)
                selected = nil
            } else {
                let input = try RemoteConfiguration.configurationInput(profile: direct, obscuredPassword: "", obscuredKeyPassphrase: "")
                let listed = try await ProcessRunner.run(executable: binary, arguments: ["lsf", direct.remote, "--config", "/dev/stdin", "--retries", "1", "--low-level-retries", "1"], input: input, seekableInput: true, timeout: 15)
                try require(listed.status == 0 && listed.output.contains("large.bin"), "Configured key authentication without master failed: \(listed.error)")
            }
            report.checks.append("configured-identityfile-without-master")

            if runtimeAliasChange {
                print("[OpenSSH] Checking runtime alias rewrite and durable replay isolation…")
                let runtimeConfig = root.appendingPathComponent("runtime alias config")
                let runtimeProfile = ConnectionProfile(name: "Runtime alias identity", kind: .sftp, cacheGiB: 2,
                    openSSH: OpenSSHOptions(host: host, configFile: runtimeConfig.path))
                selected = runtimeProfile
                let previousService = environment["CLOUDMOUNT_TEST_PREVIOUS_SERVICE_BINARY"].map { URL(fileURLWithPath: $0) }
                try await verifyRuntimeAliasChange(engine, profile: runtimeProfile, root: root, repository: repository,
                    primaryPort: port, configuration: directConfig, paths: paths, rclone: binary, previousService: previousService)
                selected = nil
                report.checks += ["runtime-alias-rewrite-blocks-live-service-replay", "blocked-operation-survives-normal-disconnect",
                                  "blocked-export-preserves-original-operation-and-never-writes-to-other-endpoint",
                                  "restored-target-replays-same-operation-other-endpoint-untouched"]
                if previousService != nil { report.checks.append("restored-offline-backup-opens-in-previous-service-with-durable-pins-and-queue") }
            }

            print("[OpenSSH] Checking configured ProxyJump through an independent SSH channel…")
            let jumpHost = "cloudmount-jump-alias"
            let jumpConfig = root.appendingPathComponent("jump-config")
            let gateway = """

            Host cloudmount-gateway
              HostName 127.0.0.1
              Port \(port)
              User cloudmount-test
              IdentityFile \(sshQuote(identity.path))
              IdentitiesOnly yes
              IdentityAgent none
              UserKnownHostsFile \(sshQuote(knownHosts.path))
              ControlMaster no
              BatchMode yes
              StrictHostKeyChecking yes
            """
            let jumpContents = directConfig.replacingOccurrences(of: "Host \(host)", with: "Host \(jumpHost)\n  ProxyJump cloudmount-gateway") + "\n" + gateway + "\n"
            try Data(jumpContents.utf8).write(to: jumpConfig)
            let jumpProfile = ConnectionProfile(name: "Jump SSH", kind: .sftp, openSSH: OpenSSHOptions(host: jumpHost, configFile: jumpConfig.path))
            if offlineEngine {
                selected = jumpProfile
                try await verifyEngineProfile(engine, jumpProfile, paths: paths, large: large)
                selected = nil
            } else {
                let jumpInput = try RemoteConfiguration.configurationInput(profile: jumpProfile, obscuredPassword: "", obscuredKeyPassphrase: "")
                let jumped = try await ProcessRunner.run(executable: binary, arguments: ["lsf", jumpProfile.remote, "--config", "/dev/stdin", "--retries", "1", "--low-level-retries", "1"], input: jumpInput, seekableInput: true, timeout: 15)
                try require(jumped.status == 0 && jumped.output.contains("large.bin"), "ProxyJump SFTP listing failed: \(jumped.error)")
            }
            report.checks.append(offlineEngine ? "configured-proxyjump-real-engine-nfs-read-and-disconnect" : "configured-proxyjump-real-sftp-listing")

            // Wrong known_hosts and missing client key must fail without an interactive prompt.
            let wrongKnown = root.appendingPathComponent("wrong known hosts")
            let wrongKey = root.appendingPathComponent("wrong key")
            _ = try await successful("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", wrongKey.path])
            let wrongPub = try await successful("/usr/bin/ssh-keygen", ["-y", "-f", wrongKey.path])
            try Data("[127.0.0.1]:\(port) \(wrongPub.output.trimmingCharacters(in: .whitespacesAndNewlines))\n".utf8).write(to: wrongKnown)
            for (name, contents) in [("wrong-host", directConfig.replacingOccurrences(of: sshQuote(knownHosts.path), with: sshQuote(wrongKnown.path))),
                                     ("wrong-client", directConfig.replacingOccurrences(of: sshQuote(identity.path), with: sshQuote(wrongKey.path)))] {
                let rejectedConfig = root.appendingPathComponent(name)
                try Data(contents.utf8).write(to: rejectedConfig)
                let rejected = ConnectionProfile(name: name, kind: .sftp, openSSH: OpenSSHOptions(host: host, configFile: rejectedConfig.path))
                if !offlineEngine {
                    let rejectedInput = try RemoteConfiguration.configurationInput(profile: rejected, obscuredPassword: "", obscuredKeyPassphrase: "")
                    let result = try await ProcessRunner.run(executable: binary, arguments: ["lsf", rejected.remote, "--config", "/dev/stdin", "--retries", "1", "--low-level-retries", "1"], input: rejectedInput, seekableInput: true, timeout: 15)
                    try require(result.status != 0, "\(name) was incorrectly accepted")
                }
                selected = rejected
                let expectedProbe: ConnectionDiagnosis = name == "wrong-host" ? .hostTrust : .authentication
                if offlineEngine {
                    do {
                        try await engine.testConnection(rejected, secret: ConnectionSecret())
                        throw CloudMountError.engine("Probe unexpectedly accepted \(name)")
                    } catch {
                        try require(error.localizedDescription == expectedProbe.message,
                                    "Probe returned the wrong diagnosis for \(name): \(error.localizedDescription)")
                    }
                    report.checks.append(name + "-connection-probe-diagnosis")
                }
                var diagnosticMessage = ""
                var didReject = false
                let diagnosticStart = uptimeSeconds()
                do { try await engine.connect(rejected, secret: ConnectionSecret()) }
                catch { didReject = true; diagnosticMessage = error.localizedDescription }
                try require(didReject, "\(name) engine connection was incorrectly accepted")
                report.checks.append(name + "-rejected-noninteractively")
                let expected = name == "wrong-host" ? "Host key verification failed" : "Permission denied"
                if offlineEngine {
                    let failure = await engine.snapshot(rejected.id)
                    try require(failure.engineVersion == 2 && failure.phase == .failed && !failure.initialized &&
                        uptimeSeconds() - diagnosticStart <= 45 && FileManager.default.fileExists(atPath: paths.offline(rejected.id).path),
                        "\(name) did not fail as a fresh uninitialized offline service")
                    let serviceLog = (try? String(contentsOf: paths.log(rejected.id), encoding: .utf8)) ?? ""
                    try require(diagnosticMessage == expectedProbe.message &&
                                ConnectionDiagnosis.latestStartupCode(in: serviceLog) == expectedProbe,
                                "New offline service did not report the safe \(name) startup diagnosis: \(diagnosticMessage)")
                    report.firstConnectionDiagnostics[name] = expectedProbe.rawValue
                    report.checks.append(name + "-offline-first-connection-ssh-diagnostic")
                } else {
                    try require(diagnosticMessage.contains(expected), "OpenSSH diagnostic did not expose \(name): \(diagnosticMessage)")
                    report.checks.append(name + "-engine-exposes-ssh-diagnostic")
                }
                if await engine.hasSession(rejected.id) { try await engine.disconnect(rejected.id, timeout: 15) }
                selected = nil
            }
            print("[OpenSSH] Checking encrypted key via an isolated ssh-agent…")
            let agentSocket = root.appendingPathComponent("agent.sock")
            let agent = try await successful("/usr/bin/ssh-agent", ["-a", agentSocket.path, "-s"])
            let pidExpression = try NSRegularExpression(pattern: "SSH_AGENT_PID=([0-9]+)")
            if let match = pidExpression.firstMatch(in: agent.output, range: NSRange(agent.output.startIndex..., in: agent.output)),
               let range = Range(match.range(at: 1), in: agent.output), let pid = Int32(agent.output[range]) {
                agentPID = pid; agentBirth = processBirth(pid)
            }
            try require(agentPID != nil && !agentBirth.isEmpty, "Isolated ssh-agent PID identity missing")
            // Public fixture passphrase, never a user credential. The only private key
            // rclone can identify below is a .pub file; signing must come from the agent.
            _ = try await successful("/usr/bin/ssh-keygen", ["-p", "-P", "", "-N", "cloudmount-test-passphrase", "-f", identity.path])
            let askpass = root.appendingPathComponent("fixture-askpass")
            try Data("#!/bin/sh\nprintf '%s\\n' cloudmount-test-passphrase\n".utf8).write(to: askpass)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: askpass.path)
            let added = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ssh-add"), arguments: [identity.path],
                environment: ["SSH_AUTH_SOCK": agentSocket.path, "SSH_ASKPASS": askpass.path, "SSH_ASKPASS_REQUIRE": "force", "DISPLAY": "cloudmount-test"], timeout: 15)
            try require(added.status == 0, "Could not unlock fixture key into isolated agent: \(added.error)")
            let agentConfig = root.appendingPathComponent("agent config")
            try Data(directConfig.replacingOccurrences(of: "IdentityAgent none", with: "IdentityAgent " + sshQuote(agentSocket.path))
                .replacingOccurrences(of: sshQuote(identity.path), with: sshQuote(identity.path + ".pub")).utf8).write(to: agentConfig)
            let agentProfile = ConnectionProfile(name: "Agent SSH", kind: .sftp, openSSH: OpenSSHOptions(host: host, configFile: agentConfig.path))
            if offlineEngine {
                selected = agentProfile
                try await verifyEngineProfile(engine, agentProfile, paths: paths, large: large)
                selected = nil
            } else {
                let agentInput = try RemoteConfiguration.configurationInput(profile: agentProfile, obscuredPassword: "", obscuredKeyPassphrase: "")
                let agentListed = try await ProcessRunner.run(executable: binary, arguments: ["lsf", agentProfile.remote, "--config", "/dev/stdin", "--retries", "1", "--low-level-retries", "1"], input: agentInput, seekableInput: true, timeout: 15)
                try require(agentListed.status == 0 && agentListed.output.contains("large.bin"), "Encrypted key in ssh-agent failed: \(agentListed.error)")
            }
            report.checks.append("encrypted-private-key-through-configured-agent")
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let suffix = report.smallFileCount > 256 ? "-\(report.smallFileCount)" : ""
            let destination = environment["CLOUDMOUNT_TEST_SSH_REPORT"].map { URL(fileURLWithPath: $0) }
                ?? repository.appendingPathComponent("docs/validation-openssh\(offlineEngine ? "-offline" : "")\(suffix).json")
            try encoder.encode(report).write(to: destination, options: .atomic)
            print("PASS: \(report.checks.count) OpenSSH checks; report: \(destination.path)")
            print("Artifacts: \(root.path)")
            terminateOwned(fixturePID, birth: fixtureBirth)
            terminateOwned(agentPID, birth: agentBirth)
            try? fixtureLog?.close()
        } catch {
            if let selected { try? await engine.disconnect(selected.id, timeout: 10) }
            if masterStarted { try? await exitOwnedMaster(config: config, host: host, identity: masterIdentity) }
            terminateOwned(fixturePID, birth: fixtureBirth)
            terminateOwned(agentPID, birth: agentBirth)
            if let fixtureProcess, fixtureProcess.isRunning { fixtureProcess.terminate() }
            try? fixtureLog?.close()
            fputs("FAIL: \(error.localizedDescription)\nArtifacts: \(root.path)\n", stderr)
            exit(1)
        }
    }
}

private func successful(_ path: String, _ arguments: [String]) async throws -> ProcessOutput {
    let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: path), arguments: arguments, timeout: 15)
    try require(result.status == 0, "\(URL(fileURLWithPath: path).lastPathComponent) failed: \(result.error)")
    return result
}
private func sshQuote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
private func uptimeSeconds() -> Double { ProcessInfo.processInfo.systemUptime }
private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw CloudMountError.engine(message) }
}
private func json(_ path: URL) throws -> [String: Any] { try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any] ?? [:] }
private func stats(_ path: URL) throws -> [String: Int] { try json(path).compactMapValues { $0 as? Int } }
private func verifyRuntimeAliasChange(_ engine: MountEngine, profile: ConnectionProfile, root: URL, repository: URL,
                                     primaryPort: UInt16, configuration: String, paths: AppPaths, rclone: URL,
                                     previousService: URL?) async throws {
    // Every path, host key and process belongs to this CLI's UUID-scoped fixture.
    let directory = root.appendingPathComponent("runtime-alias", isDirectory: true)
    let secondRemote = directory.appendingPathComponent("remote", isDirectory: true)
    try FileManager.default.createDirectory(at: secondRemote, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var secondPort = try freePort()
    while secondPort == primaryPort { secondPort = try freePort() }
    let filename = "runtime-target-" + profile.id.uuidString.lowercased() + ".bin"
    let payload = Data(repeating: 0xD4, count: 4096)
    let untouched = Data("second endpoint must retain these original bytes\n".utf8)
    let secondFile = secondRemote.appendingPathComponent(filename)
    try untouched.write(to: secondFile)
    let primaryFile = root.appendingPathComponent("remote", isDirectory: true).appendingPathComponent(filename)
    try require(!FileManager.default.fileExists(atPath: primaryFile.path), "Runtime identity fixture path already exists")
    let knownHosts = root.appendingPathComponent("known hosts")
    let runtimeKnownHosts = directory.appendingPathComponent("known hosts")
    let serverKey = root.appendingPathComponent("server-key")
    let publicKey = try await successful("/usr/bin/ssh-keygen", ["-y", "-f", serverKey.path])
    let trusted = try String(contentsOf: knownHosts, encoding: .utf8) +
        "[127.0.0.1]:\(secondPort) \(publicKey.output.trimmingCharacters(in: .whitespacesAndNewlines))\n"
    try protectedAtomicWrite(Data(trusted.utf8), to: runtimeKnownHosts)
    let config = URL(fileURLWithPath: profile.openSSH!.configFile, isDirectory: false)
    let original = configuration.replacingOccurrences(of: sshQuote(knownHosts.path), with: sshQuote(runtimeKnownHosts.path))
    let changed = original.replacingOccurrences(of: "Port \(primaryPort)", with: "Port \(secondPort)")
    try require(original != changed, "Runtime alias fixture did not change its endpoint")
    try protectedAtomicWrite(Data(original.utf8), to: config)
    let ready = directory.appendingPathComponent("ready.json")
    let uv = ProcessInfo.processInfo.environment["CLOUDMOUNT_UV"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/uv").path
    let logURL = directory.appendingPathComponent("fixture.log")
    FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
    let log = try FileHandle(forWritingTo: logURL)
    let fixture = Process(); fixture.executableURL = URL(fileURLWithPath: uv, isDirectory: false)
    fixture.currentDirectoryURL = repository
    fixture.arguments = ["run", "--no-sync", "python", "scripts/protocol-fixture.py", "sftp", "--root", secondRemote.path,
                         "--port", String(secondPort), "--ready", ready.path, "--key", serverKey.path,
                         "--authorized-key", root.appendingPathComponent("test identity.pub").path,
                         "--stats", directory.appendingPathComponent("requests.json").path]
    fixture.standardOutput = log; fixture.standardError = log
    var pid: Int32?, birth = ""
    defer {
        try? protectedAtomicWrite(Data(original.utf8), to: config)
        terminateOwned(pid, birth: birth)
        if fixture.isRunning { fixture.terminate() }
        try? log.close()
    }
    try fixture.run()
    try await eventually(timeout: 15) {
        guard let info = try? json(ready), let value = info["pid"] as? Int, value > 1,
              (info["port"] as? Int) == Int(secondPort), (info["kind"] as? String) == "sftp" else { return false }
        pid = Int32(value); birth = processBirth(Int32(value))
        return !birth.isEmpty
    }
    try await engine.connect(profile, secret: ConnectionSecret())
    let initial = await engine.snapshot(profile.id)
    try require(initial.engineVersion == 2 && initial.initialized && initial.phase == .mounted && !initial.identityBlocked,
                "Runtime alias fixture did not mount an initialized v2 service")
    try await engine.pause(profile.id)
    let mountedFile = URL(fileURLWithPath: initial.mountPath, isDirectory: true).appendingPathComponent(filename)
    try payload.write(to: mountedFile)
    let handle = try FileHandle(forWritingTo: mountedFile)
    do { try handle.synchronize(); try handle.close() }
    catch { try? handle.close(); throw error }
    let pending = try await identitySnapshot(engine, id: profile.id, stage: "paused local save") { $0.paused && $0.queued > 0 }
    let ids = Set(pending.transferItems.filter { $0.path == filename }.map(\.id))
    try require(!ids.isEmpty && !FileManager.default.fileExists(atPath: primaryFile.path), "Pause did not retain the local operation before replay")
    try require(try Data(contentsOf: mountedFile) == payload, "Runtime identity fixture local durable readback differs")
    try await engine.pin(profile.id, path: filename)

    // Change only our alias while the same service and original connections remain alive.
    try protectedAtomicWrite(Data(changed.utf8), to: config)
    try await engine.resume(profile.id)
    let blocked = try await identitySnapshot(engine, id: profile.id, stage: "live alias rewrite block") { $0.identityBlocked }
    try require(blocked.queued > 0 && ids.isSubset(of: Set(blocked.transferItems.map(\.id))), "Identity guard lost or replaced the queued operation")
    try require(!FileManager.default.fileExists(atPath: primaryFile.path) && (try Data(contentsOf: secondFile)) == untouched,
                "Runtime alias rewrite replayed against an endpoint before identity approval")
    let exportParent = directory.appendingPathComponent("export", isDirectory: true)
    try FileManager.default.createDirectory(at: exportParent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let receipt = try await engine.exportChanges(profile.id, to: exportParent)
    let exportFolder = URL(fileURLWithPath: receipt.directory, isDirectory: true)
    try require(receipt.completeFiles == 1 && receipt.incompleteFiles == 0, "Blocked export did not return one complete file")
    let exportedPayload = try Data(contentsOf: exportFolder.appendingPathComponent("files").appendingPathComponent(filename))
    let manifest = try json(exportFolder.appendingPathComponent("manifest.json"))
    let exportedIDs = Set((manifest["operations"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
    let afterExport = await engine.snapshot(profile.id)
    try require(exportedPayload == payload && ids.isSubset(of: exportedIDs) &&
                ids.isSubset(of: Set(afterExport.transferItems.map(\.id))), "Export changed the payload or its pending operation")
    try require(!FileManager.default.fileExists(atPath: primaryFile.path) && (try Data(contentsOf: secondFile)) == untouched,
                "Export wrote to a fixture remote")
    try await engine.pause(profile.id)
    try await engine.disconnect(profile.id, timeout: 30)
    let closed = await engine.snapshot(profile.id)
    let closedHasSession = await engine.hasSession(profile.id)
    try require(!closedHasSession && !fixtureMounted(initial.mountPath) && closed.queued > 0 &&
                ids.isSubset(of: Set(closed.transferItems.map(\.id))), "Blocked operation was not retained through normal disconnect")

    if let previousService {
        let store = paths.offline(profile.id)
        let backup = directory.appendingPathComponent("offline-backup", isDirectory: true)
        try FileManager.default.copyItem(at: store, to: backup)
        try FileManager.default.moveItem(at: store, to: directory.appendingPathComponent("offline-before-restore"))
        try FileManager.default.copyItem(at: backup, to: store)
        let rollback = MountEngine(binaryURL: rclone, offlineBinaryURL: previousService, paths: paths)
        do {
            try await rollback.connect(profile, secret: ConnectionSecret())
            let rolledBack = try await identitySnapshot(rollback, id: profile.id, stage: "rollback backup opened") {
                $0.initialized && $0.identityBlocked && $0.paused && $0.queued > 0
            }
            try require(try Data(contentsOf: mountedFile) == payload && rolledBack.pinTotal == closed.pinTotal &&
                        rolledBack.pinReady == closed.pinReady &&
                        ids == Set(rolledBack.transferItems.filter { $0.path == filename }.map(\.id)),
                        "The previous service did not recover the backed-up bytes, pins and operations")
            try await rollback.disconnect(profile.id, timeout: 30)
        } catch {
            try? await rollback.disconnect(profile.id, timeout: 15)
            throw error
        }
    }

    try protectedAtomicWrite(Data(original.utf8), to: config)
    try await engine.connect(profile, secret: ConnectionSecret())
    // Restart preserves the identity latch; only explicit resume may revalidate
    // the restored original target and permit these same durable operations.
    let reopened = try await identitySnapshot(engine, id: profile.id, stage: "reopened durable identity block") {
        $0.initialized && $0.identityBlocked && $0.paused && $0.queued > 0
    }
    try require(ids == Set(reopened.transferItems.filter { $0.path == filename }.map(\.id)), "Restart changed the durable operation IDs")
    try require(!FileManager.default.fileExists(atPath: primaryFile.path) && (try Data(contentsOf: secondFile)) == untouched,
                "Restart replayed a blocked operation before explicit resume")
    print("[OpenSSH v2] Identity block and operation IDs survived restart; explicitly revalidating original target…")
    try await engine.resume(profile.id)
    _ = try await identitySnapshot(engine, id: profile.id, stage: "explicit original-target resume") {
        $0.initialized && !$0.identityBlocked && !$0.paused
    }
    try await cleanQueue(engine, profile.id)
    try await eventually(timeout: 30) { (try? Data(contentsOf: primaryFile)) == payload }
    try require(try Data(contentsOf: mountedFile) == payload && Data(contentsOf: secondFile) == untouched,
                "Restored target replay or protected second-endpoint bytes differ")
    try require(try FileManager.default.contentsOfDirectory(atPath: secondRemote.path) == [filename], "Second endpoint received unexpected temporary or extra files")
    try await engine.disconnect(profile.id, timeout: 30)
    let finalHasSession = await engine.hasSession(profile.id)
    try require(!finalHasSession && !fixtureMounted(initial.mountPath), "Runtime alias fixture did not disconnect normally")
}

private func identitySnapshot(_ engine: MountEngine, id: UUID, stage: String, matching predicate: (MountSnapshot) -> Bool) async throws -> MountSnapshot {
    let deadline = uptimeSeconds() + 45
    var lastState = "no snapshot"
    while uptimeSeconds() < deadline {
        let value = await engine.snapshot(id)
        lastState = "phase=\(value.phase), initialized=\(value.initialized), identityBlocked=\(value.identityBlocked), paused=\(value.paused), queued=\(value.queued)"
        if predicate(value) { return value }
        try require(value.phase == .mounted, "Runtime alias fixture service or mount failed at \(stage): \(lastState)")
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    throw CloudMountError.engine("Runtime alias identity state deadline exceeded at \(stage): \(lastState)")
}

private func verifyEngineProfile(_ engine: MountEngine, _ profile: ConnectionProfile, paths: AppPaths, large: Data) async throws {
    print("[OpenSSH v2] Connect/read/disconnect: \(profile.name)")
    try await engine.connect(profile, secret: ConnectionSecret(password: "must-be-ignored", keyPassphrase: "must-be-ignored"))
    let snapshot = await engine.snapshot(profile.id)
    let mount = paths.mount(profile)
    try require(snapshot.engineVersion == 2 && snapshot.phase == .mounted && snapshot.initialized && !snapshot.identityBlocked &&
        snapshot.mountPath == mount.path && fixtureMounted(mount.path, nfsOnly: true, exportName: profile.name), "\(profile.name) is not a real initialized v2 NFS mount")
    let names = try FileManager.default.contentsOfDirectory(atPath: mount.path)
    try require(names.contains("large.bin"), "\(profile.name) NFS listing omitted fixture file")
    let actual = try Data(contentsOf: mount.appendingPathComponent("large.bin"))
    try require(actual == large, "\(profile.name) NFS read differs from fixture bytes")
    try await cleanQueue(engine, profile.id)
    try await engine.disconnect(profile.id, timeout: 30)
    let hasSession = await engine.hasSession(profile.id)
    try require(!hasSession && !fixtureMounted(mount.path), "\(profile.name) normal disconnect retained service or mount")
    try require(FileManager.default.fileExists(atPath: paths.offline(profile.id).path), "\(profile.name) normal disconnect removed store")
}
private func exitOwnedMaster(config: URL, host: String, identity: String) async throws {
    try require(!identity.isEmpty && identity.contains("Master running"), "Missing identity for test-created master; refusing exit")
    let current = try await successful("/usr/bin/ssh", ["-F", config.path, "-O", "check", host])
    try require(current.error == identity, "Test master PID changed; refusing exit")
    _ = try await successful("/usr/bin/ssh", ["-F", config.path, "-O", "exit", host])
}
private func processBirth(_ pid: Int32) -> String {
    var info = proc_bsdinfo()
    guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size else { return "" }
    return "\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
}
private func terminateOwned(_ pid: Int32?, birth: String) {
    guard let pid, !birth.isEmpty, processBirth(pid) == birth else { return }
    kill(pid, SIGTERM)
}
private func fixtureMounted(_ path: String, nfsOnly: Bool = false, exportName: String? = nil) -> Bool {
    var pointer: UnsafeMutablePointer<statfs>?
    let count = getmntinfo(&pointer, MNT_NOWAIT)
    guard count > 0, let pointer else { return false }
    for index in 0..<Int(count) {
        var entry = pointer[index]
        func text<T>(_ field: inout T) -> String {
            withUnsafePointer(to: &field) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) } }
        }
        // Mount-table strings only; do not inspect unrelated NFS volumes.
        let acceptedSources = ["127.0.0.1:/"] + (exportName.map { ["127.0.0.1:/" + $0] } ?? [])
        if text(&entry.f_mntonname) == path && (!nfsOnly || (text(&entry.f_fstypename) == "nfs" && acceptedSources.contains(text(&entry.f_mntfromname)))) { return true }
    }
    return false
}
private func eventually(timeout: Double, _ condition: () throws -> Bool) async throws {
    let deadline = uptimeSeconds() + timeout
    while uptimeSeconds() < deadline {
        if (try? condition()) == true { return }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    throw CloudMountError.engine("Verification timed out")
}
private func filesMatch(_ directory: URL, count: Int) throws -> Bool {
    // Avoid repeatedly reopening the growing prefix of a 4096-file batch.
    // The last file is only an inexpensive readiness hint: every file and
    // byte is still checked below, even when uploads complete out of order.
    if count > 0 && !FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(count - 1).bin").path) { return false }
    for index in 0..<count {
        guard (try? Data(contentsOf: directory.appendingPathComponent("\(index).bin"))) == Data(repeating: UInt8(truncatingIfNeeded: index), count: 4096) else { return false }
    }
    return true
}
private func cleanQueue(_ engine: MountEngine, _ id: UUID) async throws {
    let initial = await engine.snapshot(id)
    // Large offline batches include durable snapshot and result verification.
    // This is a functional deadline; report actual elapsed time independently.
    let deadline = uptimeSeconds() + (initial.engineVersion == 2 ? 600 : 60)
    while uptimeSeconds() < deadline {
        let snapshot = await engine.snapshot(id)
        if snapshot.phase == .mounted && !snapshot.hasPendingWrites {
            if snapshot.engineVersion == 1 { try await Task.sleep(nanoseconds: 3_000_000_000); return }
            if snapshot.initialized && !snapshot.identityBlocked && !snapshot.paused { return }
        }
        try require(snapshot.phase != .failed && !snapshot.identityBlocked, "Service failed or identity blocked while draining writeback queue")
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    throw CloudMountError.engine("Writeback queue did not drain")
}
private func verifyTunnel(uv: String, repository: URL, port: UInt16) async throws {
    let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: uv), arguments: ["run", "--project", repository.path, "--no-sync", "python", "-c",
        "import socket; s=socket.create_connection(('127.0.0.1',\(port)),5); assert s.recv(256).startswith(b'SSH-2.0-'); s.close()"], timeout: 10)
    try require(result.status == 0, "Existing SSH tunnel stopped working: \(result.error)")
}
private func freePort() throws -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    try require(fd >= 0, "socket failed"); defer { close(fd) }
    var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    try require(result == 0, "bind failed")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
    return UInt16(bigEndian: address.sin_port)
}
