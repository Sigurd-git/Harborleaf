import Foundation
import HarborleafCore

enum CodexAccountMode: String, CaseIterable, Identifiable {
    case subscription, api
    var id: Self { self }
}

enum AIAccounts {
    private static let claudeID = UUID(uuidString: "7F00C04C-43EB-4BC3-A637-925D46D82A45")!
    private static let secrets = SecretStore(service: "com.sigurd.harborleaf.ai")
    static func claudeKey() throws -> String { try secrets.read(claudeID).password }
    static func saveClaude(_ key: String) throws { try secrets.save(.init(password: key), for: claudeID) }
    static func removeClaude() throws { try secrets.delete(claudeID) }

    static func isolate(_ tool: AITool, provider: AIProvider, mode: CodexAccountMode) throws -> AITool {
        let root = AppPaths().root.appendingPathComponent("AIAccounts", isDirectory: true)
        let folder = root.appendingPathComponent(provider == .claude ? "claude-api" : "codex-" + mode.rawValue, isDirectory: true)
        for path in [root, folder] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
            guard attrs[.type] as? FileAttributeType == .typeDirectory,
                  (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        }
        var env = tool.environment.filter { ["PATH", "TMPDIR", "LANG", "NO_COLOR", "USER", "LOGNAME", "HTTPS_PROXY",
                                             "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy",
                                             "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS"].contains($0.key) }
        env["HOME"] = folder.path
        env[provider == .claude ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME"] = folder.path
        env["HARBORLEAF_AI_ISOLATED"] = "1"
        if provider == .chatgpt { env["HARBORLEAF_CODEX_ACCOUNT_MODE"] = mode.rawValue }
        return AITool(executable: tool.executable, environment: env)
    }

    static func authenticatedTool(_ tool: AITool, provider: AIProvider) throws -> AITool? {
        guard provider == .claude else { return tool }
        let key = try claudeKey()
        guard !key.isEmpty else { return nil }
        var result = tool
        result.environment["ANTHROPIC_API_KEY"] = key
        return result
    }

    static func codex(_ tool: AITool, _ args: [String], key: String? = nil, timeout: TimeInterval = 20) async throws -> ProcessOutput {
        let home = tool.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let method = tool.environment["HARBORLEAF_CODEX_ACCOUNT_MODE"] == "api" ? "api" : "chatgpt"
        return try await ProcessRunner.run(executable: tool.executable,
            arguments: ["-c", #"cli_auth_credentials_store="file""#, "-c", #"model_provider="openai""#,
                        "-c", "forced_login_method=\"\(method)\""] + args,
            environment: tool.environment, input: key.map { Data(($0 + "\n").utf8) },
            timeout: timeout, isolatedEnvironment: true, currentDirectory: home, killTree: true)
    }
}
