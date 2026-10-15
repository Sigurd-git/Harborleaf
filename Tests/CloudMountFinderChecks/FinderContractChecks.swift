import Foundation

@main
enum FinderContractChecks {
    static func main() throws {
        let root = "/example/CloudMount Space/中文"
        let fixture = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let snapshot = try JSONDecoder().decode(FinderSnapshot.self, from: fixture).normalized()
        let file = URL(fileURLWithPath: root + "/nested/file%name.txt")
        try require(snapshot.roots == [root] && snapshot.badgeIdentifier(for: file) == "online",
                    "extension reads the actual host wire fixture (spaces, Unicode, percent)")
        let selected = snapshot.selectedPaths([
            file, file, URL(fileURLWithPath: root), URL(fileURLWithPath: root + "/nested"),
            URL(fileURLWithPath: root + "-outside/file"), URL(fileURLWithPath: root + "/../outside/file"),
            URL(string: "https://example.com/file")!, URL(string: "file://other-host" + file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!)!
        ])
        try require(selected == [root, root + "/nested", file.path].sorted(), "selection keeps root, nested folders and files; filters outside/remote URLs")
        let empty = FinderSnapshot.empty
        try require(empty.selectedPaths([file]).isEmpty && empty.badgeIdentifier(for: file).isEmpty,
                    "removed roots revoke action authority and clear requested badges")
        try require(FinderSnapshot(roots: ["/"], badges: ["/outside": "ready"]).normalized() == empty,
                    "invalid filesystem-wide root cannot pollute Finder")
        var changed = snapshot
        changed.badges[file.path] = "error"
        try require(changed.badgeIdentifier(for: file) == "error", "state transition updates the requested file")
        changed.badges.removeValue(forKey: file.path)
        try require(changed.badgeIdentifier(for: file).isEmpty, "removed badge clears rather than retaining ready state")

        let container = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        for action in FinderAction.allCases {
            let command = FinderCommand(action: action, paths: selected)
            let url = try FinderCommandQueue.enqueue(command, container: container)
            let decoded = try decoder.decode(FinderCommand.self, from: Data(contentsOf: url))
            try require(decoded.action == action && decoded.paths == selected && decoded.id == command.id,
                        "\(action.rawValue) retains exact multi-selection in atomic queue")
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            try require((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "\(action.rawValue) command remains private")
        }
        try rejected([], container: container, name: "empty selection")
        try rejected(Array(repeating: file.path, count: 257), container: container, name: "over consumer limit")
        try rejected([root + "/../outside"], container: container, name: "noncanonical traversal path")
        try rejected(["relative"], container: container, name: "relative path")
        let files = try FileManager.default.contentsOfDirectory(at: container.appendingPathComponent("Commands"), includingPropertiesForKeys: nil)
        try require(files.count == FinderAction.allCases.count && files.allSatisfy { $0.pathExtension == "json" }, "all committed actions; no partial or rejected commands")
        print("PASS Finder contract checks; no Finder callbacks or menu clicks simulated")
    }

    static func rejected(_ paths: [String], container: URL, name: String) throws {
        do {
            try FinderCommandQueue.enqueue(FinderCommand(action: .pin, paths: paths), container: container)
        } catch let error as NSError where error.domain == "CloudMountFinder" {
            print("PASS rejects \(name)"); return
        }
        throw NSError(domain: "FinderContractChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: "accepted \(name)"])
    }

    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw NSError(domain: "FinderContractChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
        print("PASS \(message)")
    }
}
