import Darwin
import Foundation

@main
enum FinderContractChecks {
    static func main() throws {
        let root = "/example/Harborleaf Space/中文"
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
        try checkGroupGate(container: container)
        print("PASS Finder contract checks; no Finder callbacks or menu clicks simulated")
    }

    static func checkGroupGate(container: URL) throws {
        let suite = "com.sigurd.harborleaf.tests.finder.extension." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var resolutions = 0
        let disabled = FinderGroupAccess(authorized: false, defaults: defaults) {
            resolutions += 1
            return container
        }
        disabled.resume()
        try refused(disabled)
        try require(resolutions == 0, "disabled extension refuses group access even after resume")

        let unavailable = FinderGroupAccess(authorized: true, defaults: defaults) {
            resolutions += 1
            return nil
        }
        try refused(unavailable)
        try refused(unavailable)
        try require(unavailable.isSuspended && resolutions == 1, "nil extension resolver suspends access without repeated probes")

        let relaunched = FinderGroupAccess(authorized: true, defaults: UserDefaults(suiteName: suite)!) {
            resolutions += 1
            return container
        }
        try refused(relaunched)
        try require(relaunched.isSuspended && resolutions == 1, "extension refusal persists across fresh gate instances")
        relaunched.resume()
        try require(resolutions == 1 && !relaunched.isSuspended, "extension resume clears refusal without accessing the group")
        try require(try relaunched.perform { $0 } == container, "extension resumes operations on the next attempt")
        do {
            try relaunched.perform { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            try require(!relaunched.isSuspended, "missing extension files do not suspend group access")
        }
        let permissionError = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue,
                                      userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))])
        do {
            try relaunched.perform { _ in throw permissionError }
        } catch let error as NSError where error == permissionError {}
        try require(relaunched.isSuspended, "extension suspends after a nested filesystem permission error")
        let previousResolutions = resolutions
        try refused(relaunched)
        try require(resolutions == previousResolutions, "suspended extension neither re-resolves nor executes queued operations")
    }

    static func refused(_ access: FinderGroupAccess) throws {
        var ran = false
        do {
            try access.perform { _ in ran = true }
        } catch where !ran {
            return
        }
        throw NSError(domain: "FinderContractChecks", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "denied Finder group operation was not refused"])
    }

    static func rejected(_ paths: [String], container: URL, name: String) throws {
        do {
            try FinderCommandQueue.enqueue(FinderCommand(action: .pin, paths: paths), container: container)
        } catch let error as NSError where error.domain == "HarborleafFinder" {
            print("PASS rejects \(name)"); return
        }
        throw NSError(domain: "FinderContractChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: "accepted \(name)"])
    }

    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw NSError(domain: "FinderContractChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
        print("PASS \(message)")
    }
}
