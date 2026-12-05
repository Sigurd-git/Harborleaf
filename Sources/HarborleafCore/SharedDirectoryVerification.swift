import Foundation

/// Only fixed result codes and the user's own relative file path cross the UI
/// boundary; raw SSH diagnostics may contain private configuration values.
public struct SharedDirectoryVerification: Sendable, Equatable {
    public let verifiedFiles: Int
    public let verifiedBytes: Int64
    public let remoteUpdatedFiles: Int
    public let remoteRemovedItems: Int

    public init(verifiedFiles: Int, verifiedBytes: Int64, remoteUpdatedFiles: Int = 0, remoteRemovedItems: Int = 0) {
        self.verifiedFiles = verifiedFiles; self.verifiedBytes = verifiedBytes
        self.remoteUpdatedFiles = remoteUpdatedFiles; self.remoteRemovedItems = remoteRemovedItems
    }

    /// Progress of the content check, parsed from the maintenance process log.
    public struct Progress: Sendable, Equatable {
        public let files: Int
        public let bytes: Int64

        /// The service writes `files=<n> bytes=<n>` lines; the last one wins.
        public static func latest(in log: String) -> Progress? {
            var result: Progress?
            for line in log.split(whereSeparator: \.isNewline) {
                var files: Int?, bytes: Int64?
                for field in line.split(separator: " ") {
                    if field.hasPrefix("files=") { files = Int(field.dropFirst(6)) }
                    if field.hasPrefix("bytes=") { bytes = Int64(field.dropFirst(6)) }
                }
                if let files, let bytes, files >= 0, bytes >= 0 { result = Progress(files: files, bytes: bytes) }
            }
            return result
        }
    }

    private struct Result: Decodable {
        let ok: Bool
        let code: String?
        let reason: String?
        let path: String?
        let verifiedFiles: Int?
        let verifiedBytes: Int64?
        let remoteUpdatedFiles: Int?
        let remoteRemovedItems: Int?
    }

    @discardableResult
    static func check(_ output: ProcessOutput) throws -> SharedDirectoryVerification {
        guard output.output.utf8.count <= 4096,
              let result = try? JSONDecoder().decode(Result.self, from: Data(output.output.utf8)) else {
            throw HarborleafError.engine(L("没有收到完整的核对结果。已下载的文件都还在，请看一下连接状态后再试一次。"))
        }
        if output.status == 0, result.ok,
           let files = result.verifiedFiles, files > 0, let bytes = result.verifiedBytes, bytes > 0 {
            return .init(verifiedFiles: files, verifiedBytes: bytes,
                         remoteUpdatedFiles: max(0, result.remoteUpdatedFiles ?? 0),
                         remoteRemovedItems: max(0, result.remoteRemovedItems ?? 0))
        }
        // A file name is the user's own data, but never trust its shape.
        let name = result.path.flatMap { path -> String? in
            let cleaned = path.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            return cleaned.isEmpty ? nil : "「" + String(String.UnicodeScalarView(cleaned).prefix(300)) + "」"
        }
        switch result.code {
        case "pending_writes":
            throw HarborleafError.pending(L("这台 Mac 上还有没同步的修改或没处理的冲突。请先处理冲突，或把未同步的修改导出到本机，然后再核对。"))
        case "content_mismatch":
            switch result.reason {
            case "changed_during_check":
                throw HarborleafError.pending(L("核对时\(name ?? L("有文件"))正在被修改，这次没有恢复同步。等服务器上的写入结束后，再点一次“核对并恢复同步”即可。"))
            case "local_cache":
                throw HarborleafError.engine(L("这台 Mac 上保存的\(name ?? L("某个文件"))读不出来，这次没有恢复同步。请查看日志，或为新位置新建一个连接。"))
            default:
                throw HarborleafError.invalid(L("\(name ?? L("有一个文件"))在服务器上的内容和这台 Mac 上保存的不一样，但大小和修改时间却相同，无法确认这是原来那个文件夹，所以没有恢复同步。请确认 SSH 别名指向的仍是原来的共享目录；如果确实是，请在服务器上重新保存一次这个文件后再试。"))
            }
        case "mostly_missing":
            throw HarborleafError.invalid(L("这台 Mac 上保存的文件，有一半以上在服务器上已经找不到了，无法确认这是原来那个文件夹，所以没有恢复同步。请确认 SSH 别名和远端目录没有填错；如果文件确实都被删除或移走了，请新建一个连接。"))
        case "insufficient_cache":
            throw HarborleafError.invalid(L("这台 Mac 上保存的文件内容太少，不足以确认这是原来那个文件夹，所以没有恢复同步。请把 SSH 设置改回原来的，或为新位置新建一个连接。"))
        case "invalid_state":
            throw HarborleafError.pending(L("这个连接正在被使用，或状态刚刚发生了变化，这次没有核对。请稍等片刻再试。"))
        default:
            throw HarborleafError.unavailable(L("没能连上服务器完成核对，已下载的文件和原来的设置都没有变。请检查 SSH 连接是否正常，然后再试一次。"))
        }
    }
}
