import Foundation
import Darwin

public enum ConnectionDiagnosis: String, Decodable, Sendable {
    case authentication, hostTrust = "host_trust", directory, network
    case identityChanged = "identity_changed", permissionDenied = "permission_denied"
    case unsupported, configuration, serviceStart = "service_start", unknownState = "unknown_state"

    public var message: String {
        switch self {
        case .authentication: return L("服务器未接受认证。请核对登录凭据。使用本机 OpenSSH 时，请先在终端完成登录并解锁所需密钥。")
        case .hostTrust: return L("无法验证 SSH 主机身份。请通过可信渠道核对主机指纹，再更新本机 SSH 信任记录。")
        case .directory: return L("打不开你填的服务器上的文件夹。请检查文件夹路径，以及这个账号有没有权限查看它。")
        case .network: return L("无法连接服务器。请检查地址、端口及所需的网络或 VPN，再重试。")
        case .identityChanged: return L("同步暂停了：SSH 设置和上次连接时不一样。请在连接页面点“查看怎么恢复”。")
        case .permissionDenied: return L("服务器拒绝此操作。请核对该账号在目标目录的权限。")
        case .unsupported: return L("服务器缺少这项操作所需的协议能力。请改用支持该操作的服务器，或在只读连接中浏览文件。")
        case .configuration: return L("连接的设置有问题。请检查服务器地址、服务器上的文件夹和账号。")
        case .serviceStart: return L("本地文件服务未能启动。请查看本次连接的日志，核对安装和本机状态后重试。")
        case .unknownState: return L("这个文件的传输状态看不明白。请先不要删除这个连接，点“查看帮助”。")
        }
    }

    static func checkProbe(_ output: ProcessOutput) throws {
        struct Result: Decodable { let ok: Bool; let code: String }
        guard output.output.utf8.count <= 4096,
              let response = try? JSONDecoder().decode(Result.self, from: Data(output.output.utf8)) else {
            throw HarborleafError.engine(Self.serviceStart.message)
        }
        if response.ok && response.code == "ok" && output.status == 0 { return }
        throw HarborleafError.unavailable((Self(rawValue: response.code) ?? .serviceStart).message)
    }

    static func readStartup(at url: URL, since offset: UInt64) -> Self? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard let end = try? file.seekToEnd(), end > offset else { return nil }
        let start = max(offset, end > 65_536 ? end - 65_536 : 0)
        guard (try? file.seek(toOffset: start)) != nil,
              let data = try? file.read(upToCount: Int(end - start)) else { return nil }
        return latestStartupCode(in: String(decoding: data, as: UTF8.self))
    }

    public static func latestStartupCode(in log: String) -> Self? {
        let marker = "HARBORLEAF_STARTUP "
        for line in log.split(whereSeparator: \.isNewline).reversed() {
            guard let start = line.range(of: marker)?.upperBound else { continue }
            if let code = Self(rawValue: String(line[start...])) { return code }
        }
        return nil
    }
}
