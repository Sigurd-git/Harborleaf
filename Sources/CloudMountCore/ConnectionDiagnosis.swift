import Foundation
import Darwin

public enum ConnectionDiagnosis: String, Decodable, Sendable {
    case authentication, hostTrust = "host_trust", directory, network
    case identityChanged = "identity_changed", permissionDenied = "permission_denied"
    case unsupported, configuration, serviceStart = "service_start", unknownState = "unknown_state"

    public var message: String {
        switch self {
        case .authentication: return "服务器未接受认证。请核对登录凭据。使用本机 OpenSSH 时，请先在终端完成登录并解锁所需密钥。"
        case .hostTrust: return "无法验证 SSH 主机身份。请通过可信渠道核对主机指纹，再更新本机 SSH 信任记录。"
        case .directory: return "无法读取所设远端目录。请核对目录路径及该账号的读取权限。"
        case .network: return "无法连接服务器。请检查地址、端口及所需的网络或 VPN，再重试。"
        case .identityChanged: return "SSH 目标已改变。请从连接详情打开恢复选项，核对原共享目录。"
        case .permissionDenied: return "服务器拒绝此操作。请核对该账号在目标目录的权限。"
        case .unsupported: return "服务器缺少这项操作所需的协议能力。请改用支持该操作的服务器，或在只读连接中浏览文件。"
        case .configuration: return "连接配置未通过检查。请核对地址、远端路径和认证设置。"
        case .serviceStart: return "本地文件服务未能启动。请查看本次连接的日志，核对安装和本机状态后重试。"
        case .unknownState: return "此任务的状态无法识别。请保留本地缓存，检查日志后再处理。"
        }
    }

    static func checkProbe(_ output: ProcessOutput) throws {
        struct Result: Decodable { let ok: Bool; let code: String }
        guard output.output.utf8.count <= 4096,
              let response = try? JSONDecoder().decode(Result.self, from: Data(output.output.utf8)) else {
            throw CloudMountError.engine(Self.serviceStart.message)
        }
        if response.ok && response.code == "ok" && output.status == 0 { return }
        throw CloudMountError.unavailable((Self(rawValue: response.code) ?? .serviceStart).message)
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
        let marker = "CLOUDMOUNT_STARTUP "
        for line in log.split(whereSeparator: \.isNewline).reversed() {
            guard let start = line.range(of: marker)?.upperBound else { continue }
            if let code = Self(rawValue: String(line[start...])) { return code }
        }
        return nil
    }
}
