import Foundation
import CryptoKit
import Darwin

public enum SheruCompatibilityState: String, Codable, Sendable {
    case loaded, installedNotRunning, missing, unsupported
}

public struct SheruCompatibilityResult: Sendable, Equatable {
    public let state: SheruCompatibilityState
    public let bridgeVersion: String?
    public let detail: String
    public let canRestore: Bool
    public let isRunning: Bool
}

public struct SheruCompatibilityPaths: Sendable {
    public let application: URL
    /// An explicit backup, or the preferred stable location. Default discovery
    /// is performed lazily and verifies historical backups before selecting one.
    public let officialBackup: URL
    public let runtimeDirectory: URL
    let backupDirectory: URL
    let discoversOfficialBackup: Bool
    public init(application: URL = URL(fileURLWithPath: "/Applications/Sheru.app"),
                officialBackup: URL? = nil, runtimeDirectory: URL? = nil) {
        let root = AppPaths().root
        self.init(application: application, officialBackup: officialBackup,
            backupDirectory: root.appendingPathComponent("Sheru-backups"),
            runtimeDirectory: runtimeDirectory ?? root.appendingPathComponent("Sheru-runtime"))
    }

    /// Allows independent temporary-directory tests without changing AppPaths
    /// or adding a public override for the default discovery boundary.
    init(application: URL, officialBackup: URL? = nil, backupDirectory: URL, runtimeDirectory: URL) {
        self.application = application
        self.officialBackup = officialBackup ?? backupDirectory.appendingPathComponent("Sheru.app")
        self.runtimeDirectory = runtimeDirectory
        self.backupDirectory = backupDirectory
        self.discoversOfficialBackup = officialBackup == nil
    }
}

public struct SheruRestoreResult: Sendable {
    public let application: URL
    /// The previous installed copy is preserved, never deleted automatically.
    public let preservedApplication: URL?
}

public enum SheruCompatibilityError: Error, LocalizedError {
    case unsupported, running, invalidBackup, changed, unsafePath, verification
    public var errorDescription: String? {
        switch self {
        case .unsupported: return "Sheru 版本或桥接校验失败；未修改应用。"
        case .running: return "请先正常退出所有 Sheru 窗口和进程，再恢复官方备份。"
        case .invalidBackup: return "官方 Sheru 备份的版本、SHA256 或签名校验失败；未修改应用。"
        case .changed: return "Sheru 在准备期间发生变化，已停止恢复。"
        case .unsafePath: return "应用或备份路径不安全，已停止恢复。"
        case .verification: return "Sheru 签名、权限或运行标记验证失败。"
        }
    }
}

struct SheruLoadedMarker: Codable {
    let version: Int
    let bridgeVersion: String
    let executablePath: String
    let executableSHA256: String
    let bridgeSHA256: String
    let pid: Int32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
}

struct SheruProcessIdentity: Equatable, Sendable {
    let executablePath: String
    let startSeconds: UInt64
    let startMicroseconds: UInt64
}

struct SheruBundleIdentity: Equatable, Sendable {
    let executable: URL
    let executableSHA256: String
    let bridgeSHA256: String?
    let bridgeVersion: String?
}

struct SheruVerifiedBackup {
    let url: URL
    let identity: SheruBundleIdentity
}

struct SheruBackupDiscoveryError: Error, LocalizedError {
    let detail: String
    var errorDescription: String? { detail }
}

/// This helper does no UI, preference writes, launches, or process termination.
/// Expensive hashing/copying/signature checks always run off MainActor.
public enum SheruCompatibility {
    public static let bridgeVersion = "0.2.15"
    public static let officialExecutableSHA256 = "59f8cba6239f1aa59dac3892d922516d30ceefdfa6e7df7d06a79f61cf6666db"
    static let officialRunnerSHA256 = "e8db130228c1469cac8d336defc866788a42f2124518c9b5f344fa7a2f8af33e"
    // Immutable official executable payload, excluding header padding and the
    // signature blob that codesign necessarily replaces in the staged copy.
    static let officialPayloadSHA256 = "f99aa22b5e01213caaf93dbb7472c1202c5c1cb3669bb6a0a93211d5a3d41a42"
    static let signatureOffset = 94_221_600
    static let maximumBackupEntries = 512
    static let maximumBackupCandidates = 16

    public static func inspect(paths: SheruCompatibilityPaths = .init()) async -> SheruCompatibilityResult {
        await Task.detached(priority: .utility) { await inspectLocal(paths: paths) }.value
    }

    static func inspectLocal(paths: SheruCompatibilityPaths,
                             verify: (URL, Bool) async throws -> SheruBundleIdentity = verifiedBundle,
                             processIsRunning: (URL) -> Bool = isSheruRunning) async -> SheruCompatibilityResult {
        let running = processIsRunning(paths.application)
        let backup: Bool, backupDetail: String
        do {
            _ = try await selectOfficialBackup(paths: paths, verify: verify)
            backup = true; backupDetail = ""
        } catch {
            backup = false; backupDetail = " " + error.localizedDescription
        }
        guard FileManager.default.fileExists(atPath: paths.application.path) else {
            return .init(state: .missing, bridgeVersion: nil, detail: "未找到 Sheru 应用。" + backupDetail, canRestore: backup && !running, isRunning: running)
        }
        do {
            let installed = try await verify(paths.application, false)
            let loaded = validMarker(directory: paths.runtimeDirectory, identity: installed)
            return .init(state: loaded ? .loaded : (running ? .unsupported : .installedNotRunning), bridgeVersion: installed.bridgeVersion,
                detail: (loaded ? "CloudMount \(bridgeVersion) 桥接已在当前 Sheru 进程载入，身份与文件摘要已验证。" :
                    (running ? "Sheru 正在运行，但未验证到当前桥接的有效载入标记；请正常退出后重新打开。" : "兼容桥接已安装，Sheru 尚未运行。")) + backupDetail,
                canRestore: backup && !running, isRunning: running)
        } catch {
            // Restoring an unrecognized app is deliberately not offered. The
            // official original is safe to restore over itself, but has no bridge.
            let official = (try? await verify(paths.application, true)) != nil
            return .init(state: .unsupported, bridgeVersion: nil,
                detail: (official ? "当前为已验证的官方 Sheru 0.1.17，尚未安装 CloudMount \(bridgeVersion) 桥接。" : "Sheru 版本、桥接或签名不受支持；没有修改应用。") + backupDetail,
                canRestore: official && backup && !running, isRunning: running)
        }
    }

    /// Both inspection and restore use this exact selection policy. Explicit
    /// paths never fall back; defaults stay within one bounded backup directory.
    static func selectOfficialBackup(paths: SheruCompatibilityPaths,
                                     verify: (URL, Bool) async throws -> SheruBundleIdentity = verifiedBundle) async throws -> SheruVerifiedBackup {
        if !paths.discoversOfficialBackup {
            let backup = paths.officialBackup
            guard backup.pathExtension == "app", let descriptor = openDirectoryWithoutSymlinks(backup) else {
                throw SheruBackupDiscoveryError(detail: "指定的官方 Sheru 备份不存在、不可读取或路径含符号链接；不会搜索其他备份。")
            }
            close(descriptor)
            do { return .init(url: backup, identity: try await verify(backup, true)) }
            catch { throw SheruBackupDiscoveryError(detail: "指定的官方 Sheru 备份未通过精确版本、SHA256 或签名校验；不会搜索其他备份。") }
        }
        guard let directory = openDirectoryWithoutSymlinks(paths.backupDirectory) else {
            throw SheruBackupDiscoveryError(detail: "Sheru-backups 备份目录不存在、不可读取或路径含符号链接；无法恢复官方 Sheru。")
        }
        defer { close(directory) }
        let stable = paths.backupDirectory.appendingPathComponent("Sheru.app")
        var checked = 0
        if isBackupDirectory(parent: directory, name: "Sheru.app") {
            checked += 1
            if let identity = try? await verify(stable, true) { return .init(url: stable, identity: identity) }
        }
        let names = try backupDirectoryNames(directory).filter(isBackupTimestamp).sorted(by: >)
        let historical = names.filter { name in
            guard let parent = openatDirectory(directory, name) else { return false }
            defer { close(parent) }
            return isBackupDirectory(parent: parent, name: "Sheru.app")
        }
        let budget = maximumBackupCandidates - checked
        for name in historical.prefix(budget) {
            let candidate = paths.backupDirectory.appendingPathComponent(name).appendingPathComponent("Sheru.app")
            checked += 1
            if let identity = try? await verify(candidate, true) { return .init(url: candidate, identity: identity) }
        }
        let limit = historical.count > budget ? "；已达到最多 \(maximumBackupCandidates) 个候选的校验上限" : ""
        let reason = checked == 0 ? "未找到稳定位置或时间戳目录中的官方 Sheru 备份" : "已检查的 \(checked) 个备份均未通过官方 Sheru 0.1.17 的精确版本、SHA256 或签名校验"
        throw SheruBackupDiscoveryError(detail: reason + limit + "；无法恢复。")
    }

    private static func openatDirectory(_ parent: Int32, _ name: String) -> Int32? {
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        return descriptor >= 0 ? descriptor : nil
    }

    private static func openDirectoryWithoutSymlinks(_ url: URL) -> Int32? {
        guard url.isFileURL, url.path.hasPrefix("/"), url.path == url.standardizedFileURL.path,
              url.path.utf8.count < Int(PATH_MAX) else { return nil }
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var components = Array(url.pathComponents.dropFirst())
        // Foundation preserves /var in its standard temporary-directory URLs,
        // even after resolvingSymlinksInPath(). Accept only macOS's root-owned
        // system alias; every component inside the backup still uses NOFOLLOW.
        if components.first == "var" {
            var information = stat()
            if lstat("/var", &information) == 0 && information.st_mode & S_IFMT == S_IFLNK {
                guard information.st_uid == 0,
                      let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var"),
                      target == "private/var" || target == "/private/var" else {
                    close(descriptor)
                    return nil
                }
                components.replaceSubrange(0..<1, with: ["private", "var"])
            }
        }
        for component in components {
            let next = openatDirectory(descriptor, component)
            close(descriptor)
            guard let next else { return nil }
            descriptor = next
        }
        return descriptor
    }

    private static func isBackupDirectory(parent: Int32, name: String) -> Bool {
        guard let descriptor = openatDirectory(parent, name) else { return false }
        close(descriptor)
        return true
    }

    private static func isBackupTimestamp(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        return bytes.count == 15 && bytes[8] == 45 && bytes.enumerated().allSatisfy {
            $0.offset == 8 || (48...57).contains($0.element)
        }
    }

    private static func backupDirectoryNames(_ directory: Int32) throws -> [String] {
        let descriptor = dup(directory)
        guard descriptor >= 0 else { throw SheruBackupDiscoveryError(detail: "无法读取 Sheru-backups 备份目录；无法恢复。") }
        guard let stream = fdopendir(descriptor) else {
            close(descriptor)
            throw SheruBackupDiscoveryError(detail: "无法读取 Sheru-backups 备份目录；无法恢复。")
        }
        defer { closedir(stream) }
        var names: [String] = []
        // Include room for . and .., plus one entry to detect overflow. Never
        // use an arbitrary filesystem-order prefix as the candidate order.
        for _ in 0..<(maximumBackupEntries + 3) {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw SheruBackupDiscoveryError(detail: "读取 Sheru-backups 备份目录失败；无法恢复。") }
                return names
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            if name == "." || name == ".." { continue }
            guard names.count < maximumBackupEntries else {
                throw SheruBackupDiscoveryError(detail: "Sheru-backups 超过 \(maximumBackupEntries) 个目录项的扫描上限；请将有效官方备份放在稳定位置 Sheru-backups/Sheru.app。")
            }
            names.append(name)
        }
        throw SheruBackupDiscoveryError(detail: "Sheru-backups 超过有界目录扫描上限；无法恢复。")
    }

    public static func restoreOfficialBackup(paths: SheruCompatibilityPaths = .init()) async throws -> SheruRestoreResult {
        try await Task.detached(priority: .utility) {
            try await restore(paths: paths, verify: { try await verifiedBundle($0, official: $1) }, running: { isSheruRunning(application: paths.application) })
        }.value
    }

    /// Injectable verification only for independent temporary-bundle tests.
    static func restore(paths: SheruCompatibilityPaths,
                        verify: (URL, Bool) async throws -> SheruBundleIdentity,
                        running: () -> Bool) async throws -> SheruRestoreResult {
        guard !running() else { throw SheruCompatibilityError.running }
        let selected: SheruVerifiedBackup
        do { selected = try await selectOfficialBackup(paths: paths, verify: verify) }
        catch { throw SheruCompatibilityError.invalidBackup }
        let app = paths.application, backup = selected.url
        guard app.isFileURL, backup.isFileURL, app.path == app.standardizedFileURL.path,
              backup.path == backup.standardizedFileURL.path, app.pathExtension == "app", backup.pathExtension == "app",
              app != backup, !app.path.hasPrefix(backup.path + "/"), !backup.path.hasPrefix(app.path + "/"),
              app.deletingLastPathComponent().resolvingSymlinksInPath().path == app.deletingLastPathComponent().path,
              backup.resolvingSymlinksInPath().path == backup.path else { throw SheruCompatibilityError.unsafePath }
        let official = selected.identity
        let existed = FileManager.default.fileExists(atPath: app.path)
        let original: SheruBundleIdentity?
        if existed {
            guard app.resolvingSymlinksInPath().path == app.path else { throw SheruCompatibilityError.unsafePath }
            if let patched = try? await verify(app, false) { original = patched }
            else if let unmodified = try? await verify(app, true) { original = unmodified }
            else { throw SheruCompatibilityError.unsupported }
        } else { original = nil }
        let stage = app.deletingLastPathComponent().appendingPathComponent(".CloudMount-Sheru-preserved-" + UUID().uuidString + ".app")
        guard !FileManager.default.fileExists(atPath: stage.path) else { throw SheruCompatibilityError.unsafePath }
        var swapped = false
        defer { if !swapped { try? FileManager.default.removeItem(at: stage) } }
        try FileManager.default.copyItem(at: backup, to: stage)
        let staged = try await verify(stage, true)
        guard staged.executableSHA256 == official.executableSHA256 else { throw SheruCompatibilityError.invalidBackup }
        guard !running() else { throw SheruCompatibilityError.running }
        if let original {
            let current = try await verify(app, original.bridgeVersion == nil)
            guard current == original else { throw SheruCompatibilityError.changed }
            guard !running() else { throw SheruCompatibilityError.running }
            // Both names are on the same filesystem. If the exchange fails,
            // the installed app remains untouched. The previous app is kept.
            guard renamex_np(stage.path, app.path, UInt32(RENAME_SWAP)) == 0 else { throw SheruCompatibilityError.changed }
            swapped = true
            return .init(application: app, preservedApplication: stage)
        }
        guard !running() else { throw SheruCompatibilityError.running }
        guard renamex_np(stage.path, app.path, UInt32(RENAME_EXCL)) == 0 else { throw SheruCompatibilityError.changed }
        swapped = true
        return .init(application: app, preservedApplication: nil)
    }

    static func hash(_ url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SheruCompatibilityError.verification }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size <= 268_435_456 else { throw SheruCompatibilityError.verification }
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty { digest.update(data: chunk) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verifiedBundle(_ bundle: URL, official: Bool) async throws -> SheruBundleIdentity {
        guard bundle.isFileURL, bundle.resolvingSymlinksInPath().path == bundle.path else { throw SheruCompatibilityError.unsafePath }
        let infoURL = bundle.appendingPathComponent("Contents/Info.plist")
        let infoData = try boundedRead(infoURL, limit: 1_048_576, privateFile: false)
        guard let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == "tech.typesafe.sheru",
              info["CFBundleShortVersionString"] as? String == "0.1.17",
              info["CFBundleVersion"] as? String == "0.1.17",
              info["CFBundleExecutable"] as? String == "Sheru" else { throw SheruCompatibilityError.unsupported }
        let exe = bundle.appendingPathComponent("Contents/MacOS/Sheru")
        let library = bundle.appendingPathComponent("Contents/Resources/CloudMountSheruBridge.dylib")
        let runner = bundle.appendingPathComponent("Contents/Resources/sheru-extension-runner")
        let digest = try hash(exe)
        guard try hash(runner) == officialRunnerSHA256 else { throw SheruCompatibilityError.verification }
        let bridgeDigest: String?
        if official {
            guard digest == officialExecutableSHA256, info["CloudMountNativeBridgeVersion"] == nil,
                  !FileManager.default.fileExists(atPath: library.path) else { throw SheruCompatibilityError.invalidBackup }
            bridgeDigest = nil
        } else {
            guard info["CloudMountNativeBridgeVersion"] as? String == bridgeVersion,
                  info["CloudMountOriginalExecutableSHA256"] as? String == officialExecutableSHA256 else { throw SheruCompatibilityError.unsupported }
            bridgeDigest = try hash(library)
            guard info["CloudMountNativeBridgeSHA256"] as? String == bridgeDigest else { throw SheruCompatibilityError.verification }
            let data = try Data(contentsOf: exe, options: .mappedIfSafe)
            guard data.count > signatureOffset, data.count < 268_435_456,
                  data.prefix(8) == Data([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1]),
                  SHA256.hash(data: data[8304..<signatureOffset]).map({ String(format: "%02x", $0) }).joined() == officialPayloadSHA256,
                  data[8176..<8304].range(of: Data("@executable_path/../Resources/CloudMountSheruBridge.dylib\0".utf8)) != nil else {
                throw SheruCompatibilityError.verification
            }
        }
        for target in [bundle, runner] + (official ? [] : [library]) {
            let check = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
                arguments: ["--verify", "--deep", "--strict", target.path], timeout: 15)
            guard check.status == 0 else { throw SheruCompatibilityError.verification }
        }
        let display = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--display", "--verbose=4", bundle.path], timeout: 5)
        let details = display.output + display.error
        guard display.status == 0, details.contains("runtime"), official || details.contains("Signature=adhoc") else { throw SheruCompatibilityError.verification }
        let entitlementOutput = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--display", "--entitlements", ":-", bundle.path], timeout: 5)
        let expected = ["com.apple.security.cs.allow-jit": true, "com.apple.security.cs.allow-unsigned-executable-memory": true,
                        "com.apple.security.cs.disable-library-validation": true]
        guard entitlementOutput.status == 0,
              let entitlements = try PropertyListSerialization.propertyList(from: Data(entitlementOutput.output.utf8), format: nil) as? [String: Bool],
              entitlements == expected else { throw SheruCompatibilityError.verification }
        return .init(executable: exe, executableSHA256: digest, bridgeSHA256: bridgeDigest, bridgeVersion: official ? nil : bridgeVersion)
    }

    static func processIdentity(_ pid: Int32) -> SheruProcessIdentity? {
        var info = proc_bsdinfo(), path = [CChar](repeating: 0, count: 4096)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size,
              info.pbi_uid == getuid(), proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return .init(executablePath: String(cString: path), startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
    }

    static func isSheruRunning(application: URL) -> Bool {
        let count = proc_listallpids(nil, 0)
        guard count > 0, count < 65_536 else { return true }
        var pids = [Int32](repeating: 0, count: Int(count) + 128)
        let actual = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard actual > 0, actual <= pids.count else { return true }
        return pids.prefix(Int(actual)).contains { pid in
            guard let process = processIdentity(pid) else { return false }
            return process.executablePath == application.appendingPathComponent("Contents/MacOS/Sheru").path || process.executablePath.hasSuffix("/Sheru.app/Contents/MacOS/Sheru")
        }
    }

    static func boundedRead(_ url: URL, limit: Int, privateFile: Bool) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw SheruCompatibilityError.verification }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_nlink == 1, metadata.st_size > 0, metadata.st_size <= limit,
              !privateFile || (metadata.st_uid == getuid() && metadata.st_mode & 0o077 == 0) else { throw SheruCompatibilityError.verification }
        return try handle.read(upToCount: limit + 1) ?? Data()
    }

    static func markerMatches(_ marker: SheruLoadedMarker, identity: SheruBundleIdentity,
                              process: (Int32) -> SheruProcessIdentity? = processIdentity) -> Bool {
        guard marker.version == 1, marker.bridgeVersion == bridgeVersion, identity.bridgeVersion == bridgeVersion,
              marker.executablePath == identity.executable.path, marker.executableSHA256 == identity.executableSHA256,
              marker.bridgeSHA256 == identity.bridgeSHA256, let actual = process(marker.pid),
              actual.executablePath == marker.executablePath, actual.startSeconds == marker.startSeconds,
              actual.startMicroseconds == marker.startMicroseconds else { return false }
        return true
    }

    static func validMarker(directory: URL, identity: SheruBundleIdentity) -> Bool {
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == getuid(), metadata.st_mode & 0o077 == 0 else { return false }
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil), entries.count <= 512 else { return false }
        for url in entries where url.pathExtension == "json" {
            guard let data = try? boundedRead(url, limit: 16_384, privateFile: true),
                  let marker = try? JSONDecoder().decode(SheruLoadedMarker.self, from: data),
                  url.deletingPathExtension().lastPathComponent == String(marker.pid) else { continue }
            if markerMatches(marker, identity: identity) { return true }
        }
        return false
    }
}
