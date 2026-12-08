import AppKit
import HarborleafCore
import Darwin
import Foundation

/// The descriptor owns the lock for the entire UI lifetime. Never unlink another owner's lock.
final class InstanceLock {
    private let descriptor: Int32

    init(paths: AppPaths) throws {
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lockURL = paths.root.appendingPathComponent("app.lock")
        let file = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard file >= 0 else {
            throw HarborleafError.unavailable(L("无法打开应用锁：\(String(cString: strerror(errno)))。请检查 \(paths.root.path) 的权限。"))
        }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
            let reason = errno
            close(file)
            if reason == EWOULDBLOCK {
                throw HarborleafError.unavailable(L("Harborleaf 已在运行。请使用已有窗口或菜单栏图标管理连接。此窗口不会接管或停止另一个实例。"))
            }
            throw HarborleafError.unavailable(L("无法取得应用锁：\(String(cString: strerror(reason)))。"))
        }
        descriptor = file
    }

    deinit { close(descriptor) }
}

enum AppResources {
    static func applicationPaths() -> AppPaths {
        #if DEBUG
        // The UI acceptance bundle has its own UUID-scoped test directories.
        // Release builds always use the user's established Harborleaf paths.
        if Bundle.main.bundleIdentifier == "com.sigurd.harborleaf.validation",
           let url = Bundle.main.resourceURL?.appendingPathComponent("validation-paths.json"),
           let data = try? Data(contentsOf: url),
           let values = try? JSONDecoder().decode([String: String].self, from: data),
           let root = values["root"], let mounts = values["mounts"],
           root.hasPrefix("/"), mounts.hasPrefix("/"),
           root.contains("/.test-work/ui/"), mounts.contains("/.test-work/ui/") {
            return AppPaths(root: URL(fileURLWithPath: root), mounts: URL(fileURLWithPath: mounts))
        }
        #endif
        return AppPaths()
    }
    static func archiveHome() -> URL {
        #if DEBUG
        let paths = applicationPaths()
        if Bundle.main.bundleIdentifier == "com.sigurd.harborleaf.validation", paths.root.path.contains("/.test-work/ui/") {
            return paths.root.deletingLastPathComponent().appendingPathComponent("archive-fixture-home", isDirectory: true)
        }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static func offlineServiceURL() throws -> URL {
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent("harborleaf-service"),
                          URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Engine/bin/harborleaf-service")]
        for candidate in candidates.compactMap({ $0 }) where FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        throw HarborleafError.unavailable(L("找不到离线文件服务。请运行 scripts/build-app.sh，或先构建 Engine/bin/harborleaf-service。"))
    }
    static func rcloneURL() throws -> URL {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("rclone")
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "amd64"
        #else
        let architecture = "unsupported"
        #endif
        let vendor = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("Vendor/rclone", isDirectory: true)
        let development = vendor.appendingPathComponent(architecture + "/rclone")
        let legacy = vendor.appendingPathComponent("rclone")
        for candidate in [bundled, development, legacy].compactMap({ $0 }) {
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        throw HarborleafError.unavailable(L("找不到可执行的 rclone。应用包需包含 Resources/rclone；使用 swift run 时，请从包含 Vendor/rclone/\(architecture)/rclone 的项目目录运行（也兼容 Vendor/rclone/rclone）。"))
    }
}

struct HostVerification: Identifiable {
    let id = UUID()
    let endpoint: String
    let keys: String
    let fingerprints: String
}

enum HostTrust {
    static func scan(_ profile: ConnectionProfile) async throws -> HostVerification {
        try profile.validate(requireHostTrust: false)
        guard profile.kind == .sftp, let url = profile.serverURL, let rawHost = url.host else {
            throw HarborleafError.invalid(L("请填写有效的 SFTP 地址。"))
        }
        // URL.host may retain IPv6 brackets; ssh-keyscan expects the address without them.
        let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]") ? String(rawHost.dropFirst().dropLast()) : rawHost
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:_")
        guard !host.isEmpty, !host.hasPrefix("-"), host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw HarborleafError.invalid(L("主机名包含不支持的字符，或以 '-' 开头。请填写 DNS 主机名或 IP 地址。"))
        }
        let scan = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ssh-keyscan"),
            arguments: ["-T", "5", "-p", String(url.port ?? 22), host], timeout: 20)
        let lines = scan.output.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") && !$0.isEmpty }
        var keys: [String] = []
        var fingerprints: [String] = []
        for line in lines {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count == 3 else { continue }
            let algorithm = String(parts[1]), encoded = String(parts[2])
            guard algorithm.hasPrefix("ssh-") || algorithm.hasPrefix("ecdsa-"),
                  Data(base64Encoded: encoded) != nil else { continue }
            let key = algorithm + " " + encoded
            if keys.contains(key) { continue }
            let fingerprint = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
                arguments: ["-E", "sha256", "-lf", "-"], input: Data((key + "\n").utf8), timeout: 10)
            guard fingerprint.status == 0, fingerprint.output.contains("SHA256:") else {
                throw HarborleafError.engine(L("无法计算主机密钥指纹：\(fingerprint.error)"))
            }
            keys.append(key)
            fingerprints.append(fingerprint.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard scan.status == 0, !keys.isEmpty else {
            throw HarborleafError.engine(L("未取得有效主机密钥。请检查地址、端口和网络。\n\(scan.error)"))
        }
        return HostVerification(endpoint: profile.endpoint, keys: keys.joined(separator: ","),
                                fingerprints: fingerprints.joined(separator: "\n"))
    }
}

enum DisplayFormat {
    static func bytes(_ value: Int64) -> String {
        max(0, value).formatted(.byteCount(style: .binary, spellsOutZero: false).locale(HarborleafLanguage.selected.locale))
    }
    static func date(_ value: Date, date: Date.FormatStyle.DateStyle = .omitted,
                     time: Date.FormatStyle.TimeStyle = .shortened) -> String {
        value.formatted(Date.FormatStyle(date: date, time: time, locale: HarborleafLanguage.selected.locale))
    }
    static func speed(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < Double(Int64.max) else { return L("不可用") }
        return bytes(Int64(value)) + "/s"
    }
}
