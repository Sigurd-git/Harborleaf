import Foundation

struct ArchiveTransfer: ArchiveRemote {
    private struct Request: Encodable {
        let remote: OfflineServiceConfiguration.Remote
        let directory: String
        let progress: Bool
        let operation: String
        let path: String?
        let localPath: String?
        let sha256: String?
        let size: Int64?
        let password: String?
        let passphrase: String?
    }

    private struct Reply: Decodable {
        let code: String
        let ids: [String]?
    }

    private var byteSink: ArchiveByteSink?
    func tracking(_ sink: @escaping ArchiveByteSink) -> any ArchiveRemote {
        var copy = self; copy.byteSink = sink; return copy
    }
    private let service: URL
    private let remote: OfflineServiceConfiguration.Remote
    private let directory: String
    private let secret: ConnectionSecret?
    private let environment: [String: String]

    init(profile: ConnectionProfile, secret: ConnectionSecret, service: URL, directory: String,
         sshIdentity: [String: String]?) throws {
        self.service = service
        self.directory = directory
        let prefix = "RCLONE_CONFIG_" + profile.remoteName.uppercased() + "_"
        let settings = try RemoteConfiguration.environment(profile: profile, obscuredPassword: "", obscuredKeyPassphrase: "")
        let options = Dictionary(uniqueKeysWithValues: settings.map { (String($0.key.dropFirst(prefix.count)).lowercased(), $0.value) })
        remote = .init(kind: profile.kind.rawValue, name: profile.remoteName, root: profile.remotePath,
                       options: options, sshIdentity: sshIdentity)
        self.secret = profile.usesOpenSSH ? nil : secret
        if profile.usesOpenSSH {
            let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            environment = ["SSH_ASKPASS_REQUIRE": "never", "PATH": path + ":/opt/homebrew/bin:/usr/local/bin"]
        } else {
            environment = [:]
        }
    }

    func prepare() async throws {
        _ = try await run("prepare")
    }

    func put(_ source: URL, at path: String, sha: String, size: Int64) async throws {
        _ = try await run("put", path: path, localPath: source.path, sha: sha, size: size)
    }

    func fetch(_ path: String, into directory: URL) async throws -> URL {
        let download = directory.appendingPathComponent("download-" + UUID().uuidString)
        do {
            _ = try await run("fetch", path: path, localPath: download.path)
            return download
        } catch {
            try? FileManager.default.removeItem(at: download)
            throw error
        }
    }

    func manifests() async throws -> [ArchiveManifestFile] {
        try await run("list-records").ids?.map {
            guard let manifest = ArchiveManifestFile(filename: $0) else { throw ArchiveError.invalid }
            return manifest
        } ?? []
    }
    func inventory() async throws -> ArchiveInventory {
        var records = Set<ArchiveManifestFile>(), objects = Set<String>()
        for name in try await run("inventory").ids ?? [] {
            if let manifest = ArchiveManifestFile(filename: name) {
                records.insert(manifest)
            } else if name.hasSuffix(".bin"), name.utf8.count == 68 {
                objects.insert(String(name.dropLast(4)))
            } else { throw ArchiveError.invalid }
        }
        return ArchiveInventory(manifests: records, objects: objects)
    }

    private func run(_ operation: String, path: String? = nil, localPath: String? = nil,
                     sha: String? = nil, size: Int64? = nil) async throws -> Reply {
        let request = Request(remote: remote, directory: directory, progress: byteSink != nil, operation: operation, path: path, localPath: localPath,
                              sha256: sha, size: size, password: secret?.password, passphrase: secret?.keyPassphrase)
        let output: ProcessOutput
        let parser = ArchiveTransferProgress(sink: byteSink)
        do {
            output = try await ProcessRunner.run(executable: service, arguments: ["archive-transfer"], environment: environment,
                                                 input: JSONEncoder().encode(request), timeout: 6 * 3600, killTree: true, errorProgress: { parser.accept($0) })
        } catch {
            try Task.checkCancellation()
            throw ArchiveError.transfer(ConnectionDiagnosis.serviceStart.message)
        }
        try Task.checkCancellation()
        guard output.status == 0, let reply = try? JSONDecoder().decode(Reply.self, from: Data(output.output.utf8)) else {
            throw ArchiveError.transfer(ConnectionDiagnosis.serviceStart.message)
        }
        switch reply.code {
        case "ok": return reply
        case "invalid": throw ArchiveError.invalid
        case "checksum": throw ArchiveError.checksum
        case "conflict": throw ArchiveError.conflict
        case "missing": throw ArchiveError.missing
        default:
            let message = ConnectionDiagnosis(rawValue: reply.code)?.message ?? L("无法完成归档传输，请检查连接和远端文件夹。")
            throw ArchiveError.transfer(message)
        }
    }
}

// ProcessRunner delivers stderr serially; a chunk may split records between reads.
private final class ArchiveTransferProgress: @unchecked Sendable {
    let sink: ArchiveByteSink?
    private var tail = ""
    init(sink: ArchiveByteSink?) { self.sink = sink }
    func accept(_ chunk: String) {
        guard let sink else { return }
        let lines = (tail + chunk).components(separatedBy: "\n")
        tail = String((lines.last ?? "").suffix(100))
        for line in lines.dropLast() {
            let parts = line.split(separator: " ")
            if parts.count == 3, parts[0] == "HLBYTES",
               let phase = ArchiveBytePhase(rawValue: String(parts[1])), let done = Int64(parts[2]), done >= 0 {
                sink(phase, done)
            }
        }
    }
}
