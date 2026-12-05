import Foundation

/// OpenSSH remains the authority for Host/Match/Include, keys, jump hosts and multiplexing.
/// Harborleaf never rewrites SSH configuration, imports keys, or exits a user's master.
public struct OpenSSHOptions: Codable, Equatable, Sendable {
    public var host: String
    public var configFile: String
    public var controlPath: String

    public init(host: String = "", configFile: String = "", controlPath: String = "") {
        self.host = host; self.configFile = configFile; self.controlPath = controlPath
    }

    public func validate() throws {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:[]")
        guard !host.isEmpty, !host.hasPrefix("-"), host.unicodeScalars.allSatisfy(allowed.contains) else {
            throw HarborleafError.invalid(L("请输入 SSH 配置中的主机别名或主机名，不含用户名、空格或命令参数。"))
        }
        for path in [configFile, controlPath] {
            guard !path.contains("\0"), !path.contains("\n"), !path.contains("\r") else {
                throw HarborleafError.invalid(L("SSH 配置路径不能包含换行或空字符。"))
            }
        }
        if !configFile.isEmpty && !FileManager.default.isReadableFile(atPath: expandedPath(configFile)) {
            throw HarborleafError.invalid(L("找不到或无法读取指定的 SSH config 文件。"))
        }
    }

    public var arguments: [String] {
        // A subsystem needs binary stdin/stdout and must not launch RemoteCommand or
        // duplicate configured tunnel forwards. These options do not close old forwards.
        var result = ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                      "-o", "UpdateHostKeys=no",
                      "-o", "RemoteCommand=none", "-o", "ClearAllForwardings=yes",
                      "-o", "ForkAfterAuthentication=no", "-o", "ConnectTimeout=10"]
        if !configFile.isEmpty { result += ["-F", expandedPath(configFile)] }
        if !controlPath.isEmpty { result += ["-S", expandedPath(controlPath)] }
        result.append(host)
        return result
    }

    /// rclone SpaceSepList is a space-delimited CSV, not shell syntax. exec uses argv.
    public var rcloneCommand: String {
        (["/usr/bin/ssh"] + arguments).map { argument in
            "\"" + argument.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }.joined(separator: " ")
    }
}
