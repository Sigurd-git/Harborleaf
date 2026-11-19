import Foundation

/// Only fixed result codes cross the UI boundary; raw SSH diagnostics may
/// contain private configuration paths or values.
public struct SharedDirectoryVerification: Sendable {
    public let verifiedFiles: Int
    public let verifiedBytes: Int64
    public let remoteUpdatedFiles: Int

    private struct Result: Decodable {
        let ok: Bool
        let code: String?
        let verifiedFiles: Int?
        let verifiedBytes: Int64?
        let remoteUpdatedFiles: Int?
    }

    @discardableResult
    static func check(_ output: ProcessOutput) throws -> SharedDirectoryVerification {
        guard output.output.utf8.count <= 4096,
              let result = try? JSONDecoder().decode(Result.self, from: Data(output.output.utf8)) else {
            throw CloudMountError.engine("未收到完整的共享目录验证结果。缓存已保留，已尝试重新挂载以核对身份状态；请查看连接状态后重试。")
        }
        if output.status == 0, result.ok,
           let files = result.verifiedFiles, files > 0, let bytes = result.verifiedBytes, bytes > 0 {
            return .init(verifiedFiles: files, verifiedBytes: bytes, remoteUpdatedFiles: max(0, result.remoteUpdatedFiles ?? 0))
        }
        switch result.code {
        case "pending_writes":
            throw CloudMountError.pending("缓存中仍有未同步修改、冲突或恢复记录。请在恢复选项中处理冲突，或将未同步修改导出到本机。")
        case "content_mismatch":
            throw CloudMountError.invalid("当前远端目录与缓存中的路径或内容不一致，未更换缓存身份。请确认仍是原共享目录；远端文件可能已发生修改。")
        case "insufficient_cache":
            throw CloudMountError.invalid("没有足够的缓存文件内容可供核对，未更换缓存身份。请恢复原 SSH 目标，或为新目标新建连接。")
        case "invalid_state":
            throw CloudMountError.pending("缓存仍在使用，或连接状态已改变，未执行身份恢复。请安全推出后重新挂载再试。")
        default:
            throw CloudMountError.unavailable("无法完成远端内容核验，缓存和原身份已保留。请检查 SSH 连接后重试。")
        }
    }
}
