import Foundation

/// A catalog comes from the same installed CLI that handles requests.
public struct AIModelCatalog: Decodable, Equatable, Sendable {
    public struct Model: Decodable, Equatable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let description: String?
        public let isDefault: Bool?
    }
    public let models: [Model]
    public let source: String
}

public enum AIModelCatalogService {
    public static func load(service: URL, provider: AIProvider, tool: AITool) async throws -> AIModelCatalog {
        guard service.isFileURL, tool.executable.isFileURL, tool.executable.path.hasPrefix("/") else {
            throw HarborleafError.invalid(L("无法确定 AI 工具路径。"))
        }
        let output = try await ProcessRunner.run(executable: service,
            arguments: ["model-catalog", "--provider", provider == .claude ? "claude" : "codex", "--tool", tool.executable.path],
            environment: tool.environment, timeout: 22, isolatedEnvironment: true, killTree: true)
        guard output.status == 0, let data = output.output.data(using: .utf8),
              let catalog = try? JSONDecoder().decode(AIModelCatalog.self, from: data), catalog.source == "cli",
              catalog.models.allSatisfy({ !$0.id.isEmpty && !$0.name.isEmpty }),
              Set(catalog.models.map(\.id)).count == catalog.models.count else {
            throw HarborleafError.engine(L("无法从 AI 工具读取模型列表。"))
        }
        return catalog
    }
}
