import AppKit
import Darwin

private struct Provider { let id: String }
private struct RemoteNode {
    let provider: Provider
    let path: String
    let isDirectory: Bool
}
private struct LocalNode {
    let localURL: URL
    let isDirectory: Bool
}
private struct UnknownNode {
    let provider: Provider
    let path: String
}

private final class Resolver: NativePathResolving {
    let mount: NativeMount
    var current: [NativeMount]
    var identities: [String: String]
    var value: NativeOpenStatus
    var statuses: [UUID: NativeOpenStatus] = [:]
    var mountCalls = 0, statusCalls = 0, metadataCalls = 0
    var cliOnWorker = true, metadataOnWorker = true
    var failMounts = false, failStatus = false, failMetadataAt: Int?
    var afterMetadata: (() -> Void)?
    var onMainGeneration: (() -> Void)?
    init(_ mount: NativeMount) {
        self.mount = mount; current = [mount]; identities = [mount.root: "g1"]
        value = NativeOpenStatus(mountID: mount.mountID, root: mount.root, online: false,
                                 initialized: true, identityBlocked: false, badges: [:])
    }
    func generations() -> [String: String] {
        if Thread.isMainThread { onMainGeneration?() }
        return identities
    }
    func mounts() throws -> [NativeMount] {
        mountCalls += 1; cliOnWorker = cliOnWorker && !Thread.isMainThread
        if failMounts { throw bridgeError("fixture CLI failure") }
        return current
    }
    func status(_ mount: NativeMount) throws -> NativeOpenStatus {
        statusCalls += 1; cliOnWorker = cliOnWorker && !Thread.isMainThread
        if failStatus { throw bridgeError("fixture status failure") }
        return statuses[mount.mountID] ?? value
    }
    func validate(_ item: NativeOpenItem) throws {
        metadataCalls += 1; metadataOnWorker = metadataOnWorker && !Thread.isMainThread
        if failMetadataAt == metadataCalls { throw bridgeError("fixture unsafe metadata") }
        afterMetadata?()
    }
}

private final class Output: NativePathOutputting {
    var calls: [(NativePathAction, [URL])] = []
    var onMain = true
    var fail = false
    func perform(_ action: NativePathAction, urls: [URL]) throws {
        onMain = onMain && Thread.isMainThread
        if fail { throw bridgeError("fixture output failure") }
        calls.append((action, urls))
    }
}

@main
struct NativePathActionsTests {
    /// Compile the production status method verbatim against the production
    /// wire decoder/validator. Replacing the whole resolver (as the pipeline
    /// tests do) cannot catch an invalid request dictionary. This fixture only
    /// replaces NativeCLI's transport; it never launches cloudmountctl.
    private static func requestContract() throws -> String {
        let integration = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let repository = integration.deletingLastPathComponent().deletingLastPathComponent()
        func source(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
        func slice(_ text: String, from start: String, until end: String) throws -> String {
            guard let begin = text.range(of: start), let finish = text.range(of: end, range: begin.upperBound..<text.endIndex) else {
                throw bridgeError("Contract fixture cannot locate production declaration: " + start)
            }
            return String(text[begin.lowerBound..<finish.lowerBound])
        }
        func declaration(_ text: String, _ start: String) throws -> String {
            try slice(text, from: start, until: "\n}\n") + "\n}"
        }
        let paths = try source(integration.appendingPathComponent("native-path-actions.swift"))
        let bridge = try source(integration.appendingPathComponent("native-bridge.swift"))
        let open = try source(integration.appendingPathComponent("native-open.swift"))
        let core = try source(repository.appendingPathComponent("Sources/CloudMountCore/FileIntegration.swift"))
        let offline = try source(repository.appendingPathComponent("Sources/CloudMountCore/OfflineControl.swift"))
        let resolver = try slice(paths, from: "struct NativePathResolver:", until: "\nprotocol NativePathOutputting")
        let status = try slice(resolver, from: "    func status(_ mount:", until: "\n    func validate(")
        let fileValidation = try slice(core, from: "    public static func validate(_ path:", until: "    public static func relativePath(")
        let offlineValidation = try slice(offline, from: "    static func validatePath(_ path:", until: "\n    func request(")
        let fixture = try """
        import Foundation
        import Darwin
        \(declaration(bridge, "struct NativeMount:"))
        \(declaration(open, "struct NativeOpenStatus:"))
        \(declaration(core, "public enum FileIntegrationError:"))
        \(declaration(core, "public struct IntegrationRequest:"))
        enum CloudMountError: Error { case invalid(String) }
        enum OfflineControl {
        \(offlineValidation)
        }
        enum FilePathSafety {
        \(fileValidation)
        }
        enum NativeCLI {
            static var received: [String: Any] = [:]
            static func call(_ request: [String: Any]) throws -> Any {
                let bytes = try JSONSerialization.data(withJSONObject: request)
                let decoded = try IntegrationRequest.decode(bytes)
                try decoded.validate()
                precondition(decoded.request == "status")
                precondition(decoded.mountID == expected.mountID)
                precondition(decoded.paths == [""], "path action status must request the mount root")
                precondition(Set(request.keys) == Set(["request", "mountID", "paths"]))
                received = request
                return ["mountID": expected.mountID.uuidString, "root": expected.root,
                        "online": false, "initialized": true, "identityBlocked": false,
                        "badges": [:]] as [String: Any]
            }
        }
        struct ContractResolver {
        \(status)
        }
        let expected = NativeMount(mountID: UUID(), root: "/tmp/contract-root", readOnly: true, state: "mounted")
        let reply: NativeOpenStatus
        do { reply = try ContractResolver().status(expected) }
        catch FileIntegrationError.invalidRequest {
            print("Rejected invalid status request"); exit(42)
        }
        precondition(reply.mountID == expected.mountID && reply.root == expected.root && reply.initialized)
        precondition(!reply.online && !reply.identityBlocked && reply.badges.isEmpty)
        precondition(NativeCLI.received["paths"] as? [String] == [""])
        var negativeChecks = 0
        func rejects(_ fields: [String: Any]) throws {
            do {
                let decoded = try IntegrationRequest.decode(JSONSerialization.data(withJSONObject: fields))
                try decoded.validate()
            } catch { negativeChecks += 1; return }
            throw NSError(domain: "ContractAcceptedInvalidRequest", code: 1)
        }
        let base: [String: Any] = ["request": "status", "mountID": expected.mountID.uuidString]
        for invalid in [[], Array(repeating: "", count: 257), ["../outside"], ["/absolute"], ["a\\\\b"]] as [[String]] {
            var request = base; request["paths"] = invalid; try rejects(request)
        }
        var unknown = base; unknown["unexpected"] = true; try rejects(unknown)
        var wrongUUID = base; wrongUUID["mountID"] = "bad-uuid"; try rejects(wrongUUID)
        var missingUUID = base; missingUUID.removeValue(forKey: "mountID"); try rejects(missingUUID)
        var scalarPath = base; scalarPath["path"] = ""; try rejects(scalarPath)
        precondition(negativeChecks == 9)
        print("Production status request: root paths accepted; 9 invalid wire requests rejected.")
        """
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cloudmount-path-contract-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixtureURL = directory.appendingPathComponent("contract.swift")
        let executable = directory.appendingPathComponent("contract")
        try fixture.write(to: fixtureURL, atomically: true, encoding: .utf8)
        func run(_ executable: URL, _ arguments: [String], expectedStatus: Int32 = 0) throws -> String {
            let output = directory.appendingPathComponent(UUID().uuidString + ".log")
            guard FileManager.default.createFile(atPath: output.path, contents: nil) else { throw bridgeError("Cannot create contract output") }
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            let process = Process(); process.executableURL = executable; process.arguments = arguments
            process.standardOutput = handle; process.standardError = handle
            try process.run()
            let deadline = ProcessInfo.processInfo.systemUptime + 30
            while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.01) }
            if process.isRunning {
                process.terminate(); kill(process.processIdentifier, SIGKILL); process.waitUntilExit()
                throw bridgeError("Production request contract fixture timed out")
            }
            let result = try source(output)
            guard process.terminationStatus == expectedStatus else { throw bridgeError("Production request contract fixture failed: " + result) }
            return result
        }
        let compileArguments = ["-swift-version", "5", "-module-cache-path", directory.appendingPathComponent("cache").path,
                                fixtureURL.path, "-o", executable.path]
        let compiler = URL(fileURLWithPath: "/usr/bin/swiftc")
        _ = try run(compiler, compileArguments)
        let positive = try run(executable, [])
        // Prove this test detects the reported regression, rather than merely
        // accepting a separately hand-written correct dictionary. Only mutate
        // a disposable copy; the production source stays untouched.
        let rootArgument = "\"paths\": [\"\"]"
        guard fixture.components(separatedBy: rootArgument).count == 2 else {
            throw bridgeError("Contract mutation must identify exactly one production root-path argument")
        }
        try fixture.replacingOccurrences(of: rootArgument, with: "\"paths\": []")
            .write(to: fixtureURL, atomically: true, encoding: .utf8)
        _ = try run(compiler, compileArguments)
        let negative = try run(executable, [], expectedStatus: 42)
        guard negative.contains("Rejected invalid status request") else { throw bridgeError("Empty-path regression was not detected") }
        return positive + "Empty-path production-request mutation rejected.\n"
    }

    static func main() throws {
        var checks = 0
        func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            guard try condition() else { throw bridgeError("FAIL: " + message) }; checks += 1
        }
        func rejects(_ body: () throws -> Void, _ message: String) throws {
            do { try body() } catch { checks += 1; return }
            throw bridgeError("FAIL: " + message)
        }
        let contract = try requestContract()
        try check(contract.contains("root paths accepted; 9 invalid wire requests rejected"), "production status constructor satisfies real IntegrationRequest contract")
        print(contract.trimmingCharacters(in: .whitespacesAndNewlines))
        let mount = NativeMount(mountID: UUID(), root: "/tmp/cloudmount-path-fixture", readOnly: true, state: "mounted")
        let provider = Provider(id: "cloudmount/" + mount.mountID.uuidString)
        let file = RemoteNode(provider: provider, path: "目录 空格/figure #1%.ai", isDirectory: false)
        let folder = RemoteNode(provider: provider, path: "directory", isDirectory: true)
        let root = RemoteNode(provider: provider, path: "", isDirectory: true)
        func capture(_ nodes: [Any], mounts: [NativeMount]? = nil, generations: [String: String]? = nil) -> NativePathCapture.Result {
            NativePathCapture.capture(nodes, mounts: mounts ?? [mount], roots: [mount.root],
                                      generations: generations ?? [mount.root: "g1"], isRemote: { $0 is RemoteNode || $0 is UnknownNode })
        }
        func items(_ value: NativePathCapture.Result) throws -> [NativeOpenItem] {
            guard case .items(let items) = value else { throw bridgeError("FAIL: expected captured items") }
            return items
        }
        func rejected(_ value: NativePathCapture.Result) -> Bool { if case .rejected = value { return true }; return false }
        func native(_ value: NativePathCapture.Result) -> Bool { if case .native = value { return true }; return false }
        let selected = try items(capture([file, folder, root]))
        try check(selected.map(\.path) == [file.path, folder.path, ""], "multi-select preserves order and root")
        try check(selected.map(\.isDirectory) == [false, true, true], "files and directories may be selected together")
        let local = LocalNode(localURL: selected[0].url, isDirectory: false)
        try check(try items(capture([file, local, file])).count == 1, "remote/local duplicate path collapses")
        let aggregate = RemoteNode(provider: Provider(id: "cloudmount"), path: mount.mountID.uuidString + "/" + file.path, isDirectory: false)
        try check(try items(capture([aggregate])) == [selected[0]], "aggregate provider maps through mount UUID")
        try check(try items(capture([LocalNode(localURL: URL(fileURLWithPath: mount.root), isDirectory: true)]))[0].path == "", "local mount root is supported")
        try check(native(capture([])), "empty selection stays native")
        let unrelated = LocalNode(localURL: URL(fileURLWithPath: "/tmp/unrelated"), isDirectory: false)
        try check(native(capture([unrelated])), "unrelated local selection stays native")
        let other = RemoteNode(provider: Provider(id: "sftp"), path: file.path, isDirectory: false)
        try check(native(capture([other])), "unrelated provider stays native")
        try check(rejected(capture([file, unrelated])), "mixed local/CloudMount selection rejected")
        try check(rejected(capture([file, other])), "mixed providers rejected")
        try check(rejected(capture([file], mounts: [])), "remembered local roots and provider ownership survive disconnect")
        try check(rejected(capture([local], mounts: [])), "stale local node never falls through")
        try check(rejected(capture([file], generations: [:])), "unmounted root rejected without CLI")
        try check(rejected(capture(Array(repeating: file, count: 257))), "selection bounded before deduplication")
        let full = (0..<256).map { RemoteNode(provider: provider, path: "file\($0)", isDirectory: false) }
        try check(try items(capture(full)).count == 256, "256 items accepted")
        try check(rejected(capture([UnknownNode(provider: provider, path: "a")])), "unknown node type metadata rejected")
        try check(rejected(capture([RemoteNode(provider: provider, path: "", isDirectory: false)])), "root must be a directory")
        try check(rejected(capture([file, RemoteNode(provider: provider, path: file.path, isDirectory: true)])), "conflicting duplicate types rejected")
        for path in ["../x", "a/../b", "/etc/passwd", "a/./b", "a//b", ".cloudmount-status.json", ".cloudmount-trash/a", "a\0b", "a\nb", "a\rb", "a\tb", String(repeating: "x", count: 4097)] {
            try check(rejected(capture([RemoteNode(provider: provider, path: path, isDirectory: false)])), "unsafe path rejected: \(path.debugDescription.prefix(80))")
        }
        let traversal = LocalNode(localURL: URL(fileURLWithPath: mount.root + "/a/../b"), isDirectory: false)
        try check(rejected(capture([traversal])), "local traversal rejected before normalization")
        let hostURL = URL(string: "file://evil.invalid" + mount.root + "/file")!
        try check(rejected(capture([LocalNode(localURL: hostURL, isDirectory: false)])), "nonlocal file URL rejected")
        let queryURL = URL(string: "file://" + mount.root + "/file?extra=1")!
        try check(rejected(capture([LocalNode(localURL: queryURL, isDirectory: false)])), "file URL query rejected")
        try check(native(capture([LocalNode(localURL: URL(fileURLWithPath: mount.root + "-sibling/a"), isDirectory: false)])), "root prefix must end on path boundary")
        let overlap = NativeMount(mountID: UUID(), root: mount.root + "/nested", readOnly: false, state: "mounted")
        try check(rejected(capture([file], mounts: [mount, overlap])), "ambiguous nested roots rejected")
        let second = NativeMount(mountID: UUID(), root: "/tmp/cloudmount-path-second", readOnly: false, state: "mounted")
        let cross = NativePathCapture.capture([file, RemoteNode(provider: Provider(id: "cloudmount/" + second.mountID.uuidString), path: "d", isDirectory: true)],
                                                  mounts: [mount, second], roots: [mount.root, second.root],
                                                  generations: [mount.root: "g1", second.root: "g2"], isRemote: { $0 is RemoteNode })
        try check(try items(cross).map(\.mount) == [mount, second], "multiple CloudMount connections supported")

        func run(_ action: NativePathAction = .copyPath, items batch: [NativeOpenItem]? = nil,
                 configure: (Resolver, Output) -> Void = { _, _ in }, current: @escaping () -> Bool = { true },
                 success: Bool, error: String? = nil) throws {
            let resolver = Resolver(mount), output = Output()
            var messages: [String] = [], finished = false
            let pipeline = NativePathPipeline(resolver: resolver, output: output) { messages.append($0) }
            pipeline.didFinish = { finished = true }
            configure(resolver, output)
            pipeline.submit(action, items: batch ?? selected, isCurrent: current)
            let deadline = ProcessInfo.processInfo.systemUptime + 4
            while !finished, ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
            }
            try check(finished, "worker finished within deadline")
            try check(output.calls.count == (success ? 1 : 0), "all-or-nothing output")
            try check(resolver.cliOnWorker && resolver.metadataOnWorker && output.onMain, "CLI/metadata off main and output on main")
            if success {
                try check(messages.isEmpty, "successful action has no error")
                try check(output.calls[0].0 == action, "correct action delivered")
                let expected = batch ?? selected
                try check(output.calls[0].1.map(\.path) == expected.map { $0.path.isEmpty ? $0.mount.root : $0.mount.root + "/" + $0.path }, "original absolute mount paths delivered")
                try check(output.calls[0].1.allSatisfy(\.isFileURL), "only local file URLs delivered")
            } else {
                try check(messages.count == 1, "one failure report, no partial success")
                if let error { try check(messages[0].contains(error), "specific error \(error)") }
            }
        }
        try run(success: true) // Offline is allowed: no bytes are opened/read.
        try run(.revealInFinder, success: true)
        try run(items: [selected[2]], success: true)
        try run(items: try items(capture(full)), configure: { resolver, _ in
            resolver.afterMetadata = { precondition(resolver.mountCalls == 1 && resolver.statusCalls == 1) }
        }, success: true)
        let crossItems = try items(cross)
        try run(.revealInFinder, items: crossItems, configure: { resolver, _ in
            resolver.current.append(second); resolver.identities[second.root] = "g2"
            resolver.statuses[second.mountID] = NativeOpenStatus(mountID: second.mountID, root: second.root, online: false,
                initialized: true, identityBlocked: false, badges: [:])
            resolver.afterMetadata = { precondition(resolver.statusCalls == 2) }
        }, success: true)
        try run(items: crossItems, configure: { resolver, _ in
            resolver.current.append(second); resolver.identities[second.root] = "stale"
        }, success: false, error: "重新挂载")
        try run(configure: { resolver, _ in resolver.identities = [:] }, success: false, error: "卸载")
        try run(configure: { resolver, _ in resolver.current = [] }, success: false, error: "连接已变化")
        try run(configure: { resolver, _ in resolver.failMounts = true }, success: false, error: "CLI failure")
        try run(configure: { resolver, _ in resolver.failStatus = true }, success: false, error: "status failure")
        for mismatch in 0..<3 {
            try run(configure: { resolver, _ in
                resolver.value = NativeOpenStatus(mountID: mismatch == 0 ? UUID() : mount.mountID,
                    root: mismatch == 1 ? "/tmp/wrong" : mount.root, online: true,
                    initialized: mismatch != 2, identityBlocked: false, badges: [:])
            }, success: false, error: "身份或状态")
        }
        // Copy Path and Reveal in Finder only use the local mount path, so a
        // paused SSH identity does not block them.
        for action in [NativePathAction.copyPath, .revealInFinder] {
            try run(action, configure: { resolver, _ in
                resolver.value = NativeOpenStatus(mountID: mount.mountID, root: mount.root, online: false,
                    initialized: true, identityBlocked: true, badges: [:])
            }, success: true)
        }
        try run(configure: { resolver, _ in resolver.failMetadataAt = 2 }, success: false, error: "unsafe metadata")
        try run(configure: { resolver, _ in resolver.afterMetadata = { resolver.identities = [mount.root: "g2"] } }, success: false, error: "重新挂载")
        try run(configure: { resolver, _ in resolver.onMainGeneration = { resolver.identities = [:] } }, success: false, error: "卸载")
        try run(current: { false }, success: false, error: "选择已变化")
        try run(configure: { _, output in output.fail = true }, success: false, error: "output failure")

        // Admission errors are synchronous; no CLI or output may run. Busy
        // rejection also cannot enqueue a second clipboard/Finder operation.
        let admissionResolver = Resolver(mount), admissionOutput = Output()
        var admissionMessages: [String] = [], admissionFinished = false
        let admission = NativePathPipeline(resolver: admissionResolver, output: admissionOutput) { admissionMessages.append($0) }
        admission.didFinish = { admissionFinished = true }
        admission.submit(.copyPath, items: [], isCurrent: { true })
        admission.submit(.copyPath, items: [selected[0], selected[0]], isCurrent: { true })
        admission.submit(.copyPath, items: [NativeOpenItem(mount: mount, path: "../escape", generation: "g1")], isCurrent: { true })
        try check(admissionMessages.count == 3 && admissionResolver.mountCalls == 0 && admissionOutput.calls.isEmpty, "invalid admission never invokes CLI or output")
        admissionMessages = []
        admission.submit(.copyPath, items: selected, isCurrent: { true })
        admission.submit(.revealInFinder, items: selected, isCurrent: { true })
        let admissionDeadline = ProcessInfo.processInfo.systemUptime + 4
        while !admissionFinished, ProcessInfo.processInfo.systemUptime < admissionDeadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        try check(admissionFinished && admissionOutput.calls.count == 1 && admissionOutput.calls[0].0 == .copyPath, "busy request cannot queue or duplicate side effect")
        try check(admissionMessages.count == 1 && admissionMessages[0].contains("等待"), "busy request has explicit feedback")

        // Real descriptor-based checks use only this new local fixture. No
        // mount, provider, CloudMount CLI, general clipboard or Finder is used.
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("cloudmount-path-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let regular = directory.appendingPathComponent("file #%.txt")
        try Data("local fixture".utf8).write(to: regular)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("folder"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("link").path, withDestinationPath: regular.path)
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("dirlink").path, withDestinationPath: directory.appendingPathComponent("folder").path)
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("outside").path, withDestinationPath: "/etc")
        try check(mkfifo(directory.appendingPathComponent("fifo").path, 0o600) == 0, "create local FIFO fixture")
        var filesystem = statfs()
        try check(statfs(directory.path, &filesystem) == 0, "read fixture fsid")
        let generation = "\(filesystem.f_fsid.val.0):\(filesystem.f_fsid.val.1)"
        let localMount = NativeMount(mountID: UUID(), root: directory.path, readOnly: false, state: "mounted")
        func localItem(_ path: String, directory: Bool = false, identity: String? = nil) -> NativeOpenItem {
            NativeOpenItem(mount: localMount, path: path, generation: identity ?? generation, isDirectory: directory)
        }
        let real = NativePathResolver()
        try real.validate(localItem("", directory: true)); checks += 1
        try real.validate(localItem(regular.lastPathComponent)); checks += 1
        try real.validate(localItem("folder", directory: true)); checks += 1
        for bad in [localItem("missing"), localItem("link"), localItem("dirlink", directory: true), localItem("outside/passwd"),
                    localItem("fifo"), localItem("folder"), localItem(regular.lastPathComponent, directory: true),
                    localItem("", directory: true, identity: "stale"), localItem(regular.lastPathComponent, identity: "stale"), localItem("../etc/passwd")] {
            try rejects({ try real.validate(bad) }, "unsafe real metadata rejected")
        }

        // Exercise the production output adapter with a private pasteboard and
        // an injected Finder callback. This never activates Finder or replaces
        // the user's general clipboard.
        let board = NSPasteboard(name: NSPasteboard.Name("CloudMountPathTests-" + UUID().uuidString))
        defer { board.releaseGlobally() }
        var revealed: [URL] = [], boardRequests = 0
        let adapter = NativePathOutput(pasteboard: { boardRequests += 1; return board }, reveal: { revealed = $0 })
        let urls = [regular, directory.appendingPathComponent("folder", isDirectory: true), directory]
        try adapter.perform(.copyPath, urls: urls)
        try check(board.string(forType: .string) == urls.map(\.path).joined(separator: "\n"), "real private clipboard contains newline-separated absolute paths")
        try check(revealed.isEmpty && boardRequests == 1, "copy does not call Finder")
        try adapter.perform(.revealInFinder, urls: urls)
        try check(revealed == urls && boardRequests == 1, "reveal sends all URLs once without modifying clipboard")
        try check(NativePathAction(rawValue: "copyPath:") == .copyPath && NativePathAction(rawValue: "revealInFinder:") == .revealInFinder,
                  "metadata selectors map exactly")
        try check(NativePathAction(rawValue: "copySharePath:") == nil, "share path action is not intercepted")
        print("Native path actions: \(checks) checks passed (mock CLI/Finder; real local descriptor and private clipboard checks).")
    }
}
