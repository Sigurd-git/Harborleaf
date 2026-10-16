import AppKit
import Darwin

// Compile with all production native sources using scripts/test-sheru-native.sh.
// Only authenticated CLI replies are mocked. Atomic creation uses real local
// descriptors and fsid; no installed app, UI, CLI process or remote is touched.
private struct CreateTestFailure: Error, CustomStringConvertible {
    let description: String
}

private final class CreateChecks {
    private(set) var count = 0

    func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw CreateTestFailure(description: "FAIL: " + message) }
        count += 1
    }

    func rejects(_ message: String, containing fragment: String? = nil, _ body: () throws -> Void) throws {
        // Do not catch our own assertion: an unexpectedly successful operation
        // must fail this test, rather than masquerade as the expected rejection.
        do { try body() }
        catch {
            if let fragment {
                try require(error.localizedDescription.contains(fragment), message + ": unexpected error: \(error)")
            } else { count += 1 }
            return
        }
        throw CreateTestFailure(description: "FAIL: " + message + " unexpectedly succeeded")
    }
}

private final class CreateFixture {
    let root: URL
    let mount: NativeMount
    let generation: String
    private let manager = FileManager.default

    init() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        let workspace = repository.appendingPathComponent(".test-work", isDirectory: true)
        try manager.createDirectory(at: workspace, withIntermediateDirectories: true)
        let canonical = workspace.resolvingSymlinksInPath()
        guard canonical.path == workspace.path else {
            throw CreateTestFailure(description: "Refusing a symlinked .test-work directory")
        }
        var filesystem = statfs()
        guard statfs(canonical.path, &filesystem) == 0,
              filesystem.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw CreateTestFailure(description: "Fixture requires a local filesystem")
        }
        root = canonical.appendingPathComponent("native-create-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        guard root.resolvingSymlinksInPath().path == root.path, statfs(root.path, &filesystem) == 0 else {
            try? manager.removeItem(at: root)
            throw CreateTestFailure(description: "Fixture is not canonical or statfs failed")
        }
        generation = "\(filesystem.f_fsid.val.0):\(filesystem.f_fsid.val.1)"
        mount = NativeMount(mountID: UUID(), root: root.path, readOnly: false, state: "mounted")
    }

    deinit { try? manager.removeItem(at: root) }

    func item(_ path: String = "", mount override: NativeMount? = nil,
              generation identity: String? = nil, directory: Bool = true) -> NativeOpenItem {
        NativeOpenItem(mount: override ?? mount, path: path, generation: identity ?? generation, isDirectory: directory)
    }

    func directory(_ path: String) throws -> NativeOpenItem {
        try manager.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: false)
        return item(path)
    }

    func url(_ item: NativeOpenItem, _ name: String) -> URL { item.url.appendingPathComponent(name) }

    func write(_ item: NativeOpenItem, _ name: String, _ bytes: Data) throws {
        try bytes.write(to: url(item, name), options: .withoutOverwriting)
    }

    func names(_ item: NativeOpenItem) throws -> [String] {
        try manager.contentsOfDirectory(at: item.url, includingPropertiesForKeys: nil).map(\.lastPathComponent).sorted()
    }

    func type(_ item: NativeOpenItem, _ name: String) throws -> mode_t {
        var metadata = stat()
        guard lstat(url(item, name).path, &metadata) == 0 else {
            throw CreateTestFailure(description: "lstat failed for fixture entry " + name)
        }
        return metadata.st_mode & S_IFMT
    }
}

private final class CreateResolver: NativeCreateResolving {
    var identities: [String: String]
    var registered: [NativeMount]
    var value: NativeOpenStatus
    var failMounts = false
    var failStatus = false
    var failCreate = false
    var afterStatus: (() -> Void)?
    var afterCreate: (() -> Void)?
    private(set) var mountCalls = 0
    private(set) var statusCalls = 0
    private(set) var createCalls = 0
    private(set) var created: [String] = []
    private(set) var offMain = true

    init(_ fixture: CreateFixture) {
        identities = [fixture.mount.root: fixture.generation]
        registered = [fixture.mount]
        value = NativeOpenStatus(mountID: fixture.mount.mountID, root: fixture.mount.root,
            online: true, initialized: true, identityBlocked: false, badges: [:])
    }

    func generations() -> [String: String] { identities }
    func mounts() throws -> [NativeMount] {
        offMain = offMain && !Thread.isMainThread; mountCalls += 1
        if failMounts { throw bridgeError("injected mounts failure") }
        return registered
    }
    func status(_ mount: NativeMount) throws -> NativeOpenStatus {
        offMain = offMain && !Thread.isMainThread; statusCalls += 1
        if failStatus { throw bridgeError("injected status failure") }
        afterStatus?()
        return value
    }
    func create(_ action: NativeCreateAction, in target: NativeOpenItem, isCurrent: () -> Bool) throws -> String {
        offMain = offMain && !Thread.isMainThread; createCalls += 1
        if failCreate { throw bridgeError("injected create failure") }
        let name = try NativeCreateAtomic.create(in: target, directory: action == .folder,
                                                base: action.name, isCurrent: isCurrent)
        created.append(name)
        afterCreate?()
        return name
    }
}

private final class CreateConcurrentResults {
    private let lock = NSLock()
    private(set) var names: [String] = []
    private(set) var failures: [String] = []

    func append(_ result: Result<String, Error>) {
        lock.lock(); defer { lock.unlock() }
        switch result {
        case .success(let name): names.append(name)
        case .failure(let error): failures.append(String(describing: error))
        }
    }
}

@main struct NativeCreateTests {
    // Plain reflected local-node fields exercise Capture without Sheru classes
    // or runtime hooks, so the test module needs no special module name.
    struct LocalNode { let localURL: URL; let isDirectory: Bool }
    struct UnknownNode { let localURL: URL }
    struct Provider { let id: String }
    struct RemoteNode { let provider: Provider; let path: String; let isDirectory: Bool }

    private static func atomic(_ fixture: CreateFixture, _ checks: CreateChecks) throws {
        let manager = FileManager.default
        let bytes = Data([0, 255, 17, 128]) + Data("preserve existing bytes\n".utf8)
        let target = try fixture.directory("sequential")
        for (directory, base, expected) in [
            (true, "untitled folder", ["untitled folder", "untitled folder 2"]),
            (false, "untitled.txt", ["untitled.txt", "untitled 2.txt"])
        ] {
            let first = try NativeCreateAtomic.create(in: target, directory: directory, base: base)
            if directory { try fixture.write(fixture.item("sequential/" + first), "sentinel", bytes) }
            else { try bytes.write(to: fixture.url(target, first)) }
            let second = try NativeCreateAtomic.create(in: target, directory: directory, base: base)
            try checks.require([first, second] == expected, "consecutive names for \(base)")
            try checks.require(try fixture.type(target, second) == (directory ? S_IFDIR : S_IFREG), "new entry has correct type")
            let existing = directory ? fixture.url(target, first).appendingPathComponent("sentinel") : fixture.url(target, first)
            try checks.require(try Data(contentsOf: existing) == bytes, "existing content preserved for \(base)")
            if directory { try checks.require(try fixture.names(fixture.item("sequential/" + second)).isEmpty, "new folder is empty") }
            else { try checks.require(try Data(contentsOf: fixture.url(target, second)).isEmpty, "new file is empty") }
        }

        let collisions = try fixture.directory("mixed-types")
        try fixture.write(collisions, "untitled folder", bytes)
        try manager.createDirectory(at: fixture.url(collisions, "untitled.txt"), withIntermediateDirectories: false)
        try fixture.write(fixture.item("mixed-types/untitled.txt"), "sentinel", bytes)
        try checks.require(try NativeCreateAtomic.create(in: collisions, directory: true, base: "untitled folder") == "untitled folder 2", "folder skips existing file")
        try checks.require(try NativeCreateAtomic.create(in: collisions, directory: false, base: "untitled.txt") == "untitled 2.txt", "file skips existing directory")
        try checks.require(try Data(contentsOf: fixture.url(collisions, "untitled folder")) == bytes, "opposite-type file preserved")
        try checks.require(try Data(contentsOf: fixture.url(collisions, "untitled.txt/sentinel")) == bytes, "opposite-type directory content preserved")

        let extensions = try fixture.directory("extensions")
        for (base, directory, expected) in [
            ("archive.tar.gz", false, "archive.tar 2.gz"),
            ("report.v1.final.txt", false, "report.v1.final 2.txt"),
            ("README", false, "README 2"),
            ("folder.with.dots", true, "folder.with.dots 2"),
            ("音频 文稿.txt", false, "音频 文稿 2.txt")
        ] {
            _ = try NativeCreateAtomic.create(in: extensions, directory: directory, base: base)
            try checks.require(try NativeCreateAtomic.create(in: extensions, directory: directory, base: base) == expected, "number before final extension: \(base)")
        }

        let bounded = try fixture.directory("bounded")
        for number in 1...3 { try fixture.write(bounded, NativeCreateAtomic.name("cap.txt", number: number, directory: false), bytes) }
        let before = try fixture.names(bounded)
        var admissions = 0
        try checks.rejects("bounded collisions stop at limit", containing: "3") {
            _ = try NativeCreateAtomic.create(in: bounded, directory: false, base: "cap.txt", limit: 3,
                                             isCurrent: { admissions += 1; return true })
        }
        try checks.require(admissions == 3 && (try fixture.names(bounded)) == before, "exactly three attempts and no fourth file")
        for name in before { try checks.require(try Data(contentsOf: fixture.url(bounded, name)) == bytes, "bounded collision preserves \(name)") }
        try manager.removeItem(at: fixture.url(bounded, "cap 3.txt"))
        try checks.require(try NativeCreateAtomic.create(in: bounded, directory: false, base: "cap.txt", limit: 3) == "cap 3.txt", "last allowed number succeeds")
        try checks.require(try NativeCreateAtomic.create(in: bounded, directory: false, base: "single.txt", limit: 1) == "single.txt", "limit one permits available base")
        try checks.require(NativeCreateAtomic.maximumAttempts == 10_000, "production retry ceiling stays bounded")
        for limit in [Int.min, -1, 0, NativeCreateAtomic.maximumAttempts + 1, Int.max] {
            try checks.rejects("invalid attempt limit \(limit)") {
                _ = try NativeCreateAtomic.create(in: bounded, directory: false, base: "invalid.txt", limit: limit)
            }
        }

        let invalid = try fixture.directory("invalid")
        for base in ["", ".", "..", "a/b", "../escape", "/absolute", ".cloudmount-status.json", ".cloudmount-trash",
                     "null\0.txt", "line\n.txt", "return\r.txt", "tab\t.txt", String(repeating: "x", count: 256), String(repeating: "界", count: 86)] {
            try checks.rejects("invalid basename \(base.debugDescription.prefix(50))") {
                _ = try NativeCreateAtomic.create(in: invalid, directory: false, base: base)
            }
        }
        try checks.require(try fixture.names(invalid).isEmpty, "invalid names cause no mutation")
        let longBase = String(repeating: "x", count: 251) + ".txt"
        try fixture.write(invalid, longBase, bytes)
        try checks.rejects("numbered candidate byte overflow", containing: "长度") {
            _ = try NativeCreateAtomic.create(in: invalid, directory: false, base: longBase)
        }
        try checks.require(try fixture.names(invalid) == [longBase], "length overflow creates no truncated candidate")
        try checks.require(try Data(contentsOf: fixture.url(invalid, longBase)) == bytes, "maximum-length existing name preserved")

        let safety = try fixture.directory("safety")
        let readOnly = NativeMount(mountID: fixture.mount.mountID, root: fixture.mount.root, readOnly: true, state: "mounted")
        for directory in [false, true] {
            try checks.rejects("read-only mount rejects creation") {
                _ = try NativeCreateAtomic.create(in: fixture.item("safety", mount: readOnly), directory: directory, base: "denied")
            }
        }
        for bad in [fixture.item("safety", generation: "wrong-fsid"), fixture.item("safety", generation: ""),
                    fixture.item("safety", directory: false), fixture.item("missing"), fixture.item("../escape"),
                    fixture.item("safety/../sequential"), fixture.item("safety//child"), fixture.item(".cloudmount-trash")] {
            try checks.rejects("unsafe target rejected: \(bad.path)") {
                _ = try NativeCreateAtomic.create(in: bad, directory: false, base: "denied")
            }
        }
        try fixture.write(safety, "ordinary-file", bytes)
        try checks.rejects("regular file cannot serve as parent") {
            _ = try NativeCreateAtomic.create(in: fixture.item("safety/ordinary-file"), directory: false, base: "denied")
        }
        let linkTarget = try fixture.directory("link-target")
        try fixture.write(linkTarget, "sentinel", bytes)
        try manager.createSymbolicLink(atPath: fixture.url(safety, "parent-link").path, withDestinationPath: linkTarget.url.path)
        try checks.rejects("symlink relative parent rejected") {
            _ = try NativeCreateAtomic.create(in: fixture.item("safety/parent-link"), directory: false, base: "denied")
        }
        let linkedMount = NativeMount(mountID: UUID(), root: fixture.url(safety, "parent-link").path,
                                      readOnly: false, state: "mounted")
        try checks.rejects("symlink mount root rejected") {
            _ = try NativeCreateAtomic.create(in: fixture.item(mount: linkedMount), directory: true, base: "denied")
        }
        _ = try fixture.directory("link-target/nested")
        let ancestorMount = NativeMount(mountID: UUID(), root: fixture.url(safety, "parent-link/nested").path,
                                        readOnly: false, state: "mounted")
        try checks.rejects("symlink in mount ancestor rejected") {
            _ = try NativeCreateAtomic.create(in: fixture.item(mount: ancestorMount), directory: false, base: "denied")
        }
        try checks.require(try fixture.names(linkTarget) == ["nested", "sentinel"], "symlink parents never receive new entries")
        try checks.require(try fixture.names(fixture.item("link-target/nested")).isEmpty, "symlink mount ancestor never receives entries")
        try checks.require(try Data(contentsOf: fixture.url(linkTarget, "sentinel")) == bytes, "symlink target bytes preserved")
        for directory in [false, true] {
            let base = directory ? "linked folder" : "linked.txt"
            try manager.createSymbolicLink(atPath: fixture.url(safety, base).path, withDestinationPath: fixture.url(linkTarget, "sentinel").path)
            let created = try NativeCreateAtomic.create(in: safety, directory: directory, base: base)
            try checks.require(created == (directory ? "linked folder 2" : "linked 2.txt"), "symlink candidate is a collision")
            try checks.require(try fixture.type(safety, base) == S_IFLNK, "existing candidate symlink preserved")
        }
        try checks.require(try Data(contentsOf: fixture.url(linkTarget, "sentinel")) == bytes, "candidate symlink target never truncated")

        let cancellation = try fixture.directory("cancellation")
        try checks.rejects("navigation cancelled before mutation", containing: "取消") {
            _ = try NativeCreateAtomic.create(in: cancellation, directory: true, base: "cancelled", isCurrent: { false })
        }
        try fixture.write(cancellation, "cancel.txt", bytes)
        admissions = 0
        try checks.rejects("navigation rechecked on collision retry", containing: "取消") {
            _ = try NativeCreateAtomic.create(in: cancellation, directory: false, base: "cancel.txt", isCurrent: {
                admissions += 1; return admissions == 1
            })
        }
        try checks.require(admissions == 2 && (try fixture.names(cancellation)) == ["cancel.txt"], "cancelled retry leaves only original")

        let replaced = try fixture.directory("replaced-parent")
        try fixture.write(replaced, "sentinel", bytes)
        var moved = false
        var replacementError: Error?
        try checks.rejects("parent inode replacement rejected", containing: "替换") {
            _ = try NativeCreateAtomic.create(in: replaced, directory: false, base: "denied", isCurrent: {
                do {
                    try manager.moveItem(at: replaced.url, to: fixture.root.appendingPathComponent("held-parent"))
                    try manager.createDirectory(at: replaced.url, withIntermediateDirectories: false)
                    moved = true
                } catch { replacementError = error; return false }
                return true
            })
        }
        try checks.require(moved && replacementError == nil, "parent replacement fixture executed")
        try checks.require(try fixture.names(replaced).isEmpty, "replacement parent stays empty")
        try checks.require(try fixture.names(fixture.item("held-parent")) == ["sentinel"], "held parent receives no stale creation")
        try checks.require(try Data(contentsOf: fixture.root.appendingPathComponent("held-parent/sentinel")) == bytes, "moved parent's content preserved")

        // Parallel requests all race on identical names. The production kernel
        // exclusivity, rather than a test-side lock, chooses each destination.
        for directory in [false, true] {
            let concurrent = try fixture.directory(directory ? "concurrent-folders" : "concurrent-files")
            let base = directory ? "untitled folder" : "untitled.txt"
            _ = try NativeCreateAtomic.create(in: concurrent, directory: directory, base: base)
            let sentinel = directory ? fixture.url(concurrent, base).appendingPathComponent("sentinel") : fixture.url(concurrent, base)
            try bytes.write(to: sentinel)
            let results = CreateConcurrentResults()
            let workers = 16
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                results.append(Result { try NativeCreateAtomic.create(in: concurrent, directory: directory, base: base) })
            }
            let expected = Set((2...(workers + 1)).map { NativeCreateAtomic.name(base, number: $0, directory: directory) })
            try checks.require(results.failures.isEmpty, "concurrent create has no errors: \(results.failures)")
            try checks.require(results.names.count == workers && Set(results.names) == expected, "all concurrent names unique and consecutive")
            try checks.require(Set(try fixture.names(concurrent)) == expected.union([base]), "every concurrent create materialized once")
            try checks.require(try Data(contentsOf: sentinel) == bytes, "concurrent creation preserves existing content")
            for name in results.names {
                try checks.require(try fixture.type(concurrent, name) == (directory ? S_IFDIR : S_IFREG), "concurrent result type")
                if directory { try checks.require(try fixture.names(fixture.item(concurrent.path + "/" + name)).isEmpty, "concurrent folder empty") }
                else { try checks.require(try Data(contentsOf: fixture.url(concurrent, name)).isEmpty, "concurrent file empty") }
            }
        }
        print("Native create atomic: local numbering, collisions, concurrency and descriptor safety passed.")
    }

    private static func pipeline(_ fixture: CreateFixture, _ checks: CreateChecks) throws {
        var serial = 0
        func run(_ label: String, action: NativeCreateAction = .file, succeeds: Bool = false,
                 createCalls: Int = 0, refreshes expectedRefreshes: Int = 0, error: String? = nil,
                 current: @escaping () -> Bool = { true }, configure: (CreateResolver) -> Void = { _ in }) throws {
            serial += 1
            let target = try fixture.directory("pipeline-\(serial)")
            let resolver = CreateResolver(fixture)
            configure(resolver)
            defer { resolver.afterStatus = nil; resolver.afterCreate = nil }
            var messages: [String] = [], refreshes = 0, cancellations = 0, finishes = 0, onMain = true
            let pipeline = NativeCreatePipeline(resolver: resolver) {
                onMain = onMain && Thread.isMainThread; messages.append($0)
            }
            pipeline.didFinish = { onMain = onMain && Thread.isMainThread; finishes += 1 }
            pipeline.submit(action, target: target, isCurrent: {
                onMain = onMain && Thread.isMainThread; return current()
            }, refresh: {
                onMain = onMain && Thread.isMainThread; refreshes += 1
            }, cancel: {
                onMain = onMain && Thread.isMainThread; cancellations += 1
            })
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while finishes == 0, ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.002))
            }
            try checks.require(finishes == 1, label + ": completed once before deadline")
            try checks.require(onMain && resolver.offMain, label + ": worker operations and main callbacks separated")
            try checks.require(resolver.createCalls == createCalls, label + ": expected create calls")
            try checks.require(refreshes == expectedRefreshes, label + ": expected refresh count")
            try checks.require(cancellations == (expectedRefreshes == 1 ? 0 : 1), label + ": expected cancellation count")
            try checks.require(messages.count == (succeeds ? 0 : 1), label + ": expected error count")
            if let error { try checks.require(messages.first?.contains(error) == true, label + ": specific error") }
            let expectedNames = succeeds ? [action.name] : []
            try checks.require(try fixture.names(target) == expectedNames, label + ": actual filesystem effect")
            try checks.require(resolver.created == expectedNames, label + ": resolver success matches disk")
        }

        try run("create file", succeeds: true, createCalls: 1, refreshes: 1)
        try run("create directory", action: .folder, succeeds: true, createCalls: 1, refreshes: 1)
        try run("offline initialized writable mount", succeeds: true, createCalls: 1, refreshes: 1, configure: {
            $0.value = NativeOpenStatus(mountID: fixture.mount.mountID, root: fixture.mount.root,
                online: false, initialized: true, identityBlocked: false, badges: [:])
        })
        try run("unmounted generation", error: "卸载", configure: { $0.identities = [:] })
        try run("remounted generation", error: "重新挂载", configure: { $0.identities[fixture.mount.root] = "changed" })
        try run("mount removed", error: "连接", configure: { $0.registered = [] })
        try run("mount now read-only", error: "读写", configure: {
            $0.registered = [NativeMount(mountID: fixture.mount.mountID, root: fixture.mount.root, readOnly: true, state: "mounted")]
        })
        try run("mount UUID replaced", error: "连接", configure: {
            $0.registered = [NativeMount(mountID: UUID(), root: fixture.mount.root, readOnly: false, state: "mounted")]
        })
        try run("mount CLI fails", error: "mounts failure", configure: { $0.failMounts = true })
        try run("status CLI fails", error: "status failure", configure: { $0.failStatus = true })
        for mismatch in 0..<4 {
            try run("status mismatch \(mismatch)", error: "身份或状态", configure: {
                $0.value = NativeOpenStatus(mountID: mismatch == 0 ? UUID() : fixture.mount.mountID,
                    root: mismatch == 1 ? fixture.root.appendingPathComponent("wrong-root").path : fixture.mount.root,
                    online: true, initialized: mismatch != 2, identityBlocked: mismatch == 3, badges: [:])
            })
        }
        try run("remount during status", error: "重新挂载", configure: { resolver in
            resolver.afterStatus = { resolver.identities = [:] }
        })
        try run("atomic create error", createCalls: 1, error: "create failure", configure: { $0.failCreate = true })
        try run("navigation cancelled", createCalls: 1, error: "取消", current: { false })
        var stillCurrent = true
        try run("navigation changed during status", createCalls: 1, error: "取消", current: { stillCurrent }, configure: {
            $0.afterStatus = { DispatchQueue.main.sync { stillCurrent = false } }
        })
        stillCurrent = true
        try run("navigation after successful syscall", succeeds: true, createCalls: 1, current: { stillCurrent }, configure: {
            $0.afterCreate = { DispatchQueue.main.sync { stillCurrent = false } }
        })
        try run("remount after successful syscall", succeeds: true, createCalls: 1, configure: { resolver in
            resolver.afterCreate = { resolver.identities = [:] }
        })

        let resolver = CreateResolver(fixture)
        var messages: [String] = [], cancelled = 0, finished = 0, refreshed = 0
        let pipeline = NativeCreatePipeline(resolver: resolver) { messages.append($0) }
        pipeline.didFinish = { finished += 1 }
        let readOnly = NativeMount(mountID: fixture.mount.mountID, root: fixture.mount.root, readOnly: true, state: "mounted")
        for target in [fixture.item(directory: false), fixture.item("../escape"), fixture.item(generation: ""), fixture.item(mount: readOnly)] {
            pipeline.submit(.file, target: target, isCurrent: { true }, refresh: { refreshed += 1 }, cancel: { cancelled += 1 })
        }
        try checks.require(messages.count == 4 && cancelled == 4 && finished == 0 && refreshed == 0, "invalid admission rejected synchronously")
        try checks.require(resolver.mountCalls == 0 && resolver.statusCalls == 0 && resolver.createCalls == 0, "invalid admission has no worker side effects")
        messages = []; cancelled = 0
        let target = try fixture.directory("pipeline-busy")
        pipeline.submit(.file, target: target, isCurrent: { true }, refresh: { refreshed += 1 }, cancel: { cancelled += 1 })
        pipeline.submit(.folder, target: target, isCurrent: { true }, refresh: { refreshed += 1 }, cancel: { cancelled += 1 })
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while finished == 0, ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.002))
        }
        try checks.require(finished == 1 && refreshed == 1 && cancelled == 1, "busy second request rejected without cancelling first")
        try checks.require(messages.count == 1 && messages[0].contains("等待"), "busy feedback reported once")
        try checks.require(resolver.createCalls == 1 && (try fixture.names(target)) == ["untitled.txt"], "busy request cannot duplicate or queue mutation")
        pipeline.submit(.folder, target: target, isCurrent: { true }, refresh: { refreshed += 1 }, cancel: { cancelled += 1 })
        let nextDeadline = ProcessInfo.processInfo.systemUptime + 5
        while finished < 2, ProcessInfo.processInfo.systemUptime < nextDeadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.002))
        }
        try checks.require(finished == 2 && refreshed == 2 && resolver.createCalls == 2, "pipeline reusable after finish")
        try checks.require(try fixture.names(target) == ["untitled folder", "untitled.txt"], "next admitted request reaches filesystem")
        print("Native create pipeline: authenticated status, navigation cancellation and admission passed.")
    }

    private static func capture(_ fixture: CreateFixture, _ checks: CreateChecks) throws {
        let target = try fixture.directory("capture")
        let root = LocalNode(localURL: target.url, isDirectory: true)
        let location = NativeNavigationLocation.local(target.url.path)
        func capture(_ node: Any, location requested: NativeNavigationLocation? = nil,
                     mounts: [NativeMount]? = nil, generations: [String: String]? = nil) -> NativeCreateCapture.Result {
            NativeCreateCapture.capture(root: node, location: requested ?? location,
                mounts: mounts ?? [fixture.mount], roots: [fixture.mount.root],
                generations: generations ?? [fixture.mount.root: fixture.generation])
        }
        func rejected(_ result: NativeCreateCapture.Result) -> Bool { if case .rejected = result { return true }; return false }
        func native(_ result: NativeCreateCapture.Result) -> Bool { if case .native = result { return true }; return false }
        guard case .target(let captured) = capture(root) else { throw CreateTestFailure(description: "FAIL: writable local capture") }
        try checks.require(captured == target, "capture preserves mount, path, directory and real generation")
        let mountRoot = LocalNode(localURL: fixture.root, isDirectory: true)
        guard case .target(let capturedRoot) = capture(mountRoot, location: .local(fixture.root.path)) else {
            throw CreateTestFailure(description: "FAIL: writable mount root capture")
        }
        try checks.require(capturedRoot == fixture.item(), "mount root is a valid create target")
        try checks.require(rejected(capture(root, location: .local(fixture.root.path))), "navigation and root mismatch rejected")
        try checks.require(rejected(NativeCreateCapture.capture(root: root, location: nil, mounts: [fixture.mount],
            roots: [fixture.mount.root], generations: [fixture.mount.root: fixture.generation])), "missing navigation rejected for owned root")
        try checks.require(rejected(capture(root, mounts: [])), "disconnected owned directory cannot fall through")
        try checks.require(rejected(capture(root, generations: [:])), "missing authenticated generation rejected")
        try checks.require(rejected(capture(root, generations: [fixture.mount.root: ""])), "empty authenticated generation rejected")
        let readOnly = NativeMount(mountID: fixture.mount.mountID, root: fixture.mount.root, readOnly: true, state: "mounted")
        try checks.require(rejected(capture(root, mounts: [readOnly])), "read-only captured directory rejected")
        try checks.require(rejected(capture(LocalNode(localURL: target.url, isDirectory: false))), "file cannot be captured as parent")
        try checks.require(rejected(capture(UnknownNode(localURL: target.url))), "unknown node type fails closed")
        let unsafe = LocalNode(localURL: URL(fileURLWithPath: fixture.mount.root + "/capture/../escape"), isDirectory: true)
        try checks.require(rejected(capture(unsafe, location: NativeNavigationLocation.root(unsafe))), "noncanonical owned path rejected")
        let ordinary = LocalNode(localURL: fixture.root.deletingLastPathComponent(), isDirectory: true)
        try checks.require(native(capture(ordinary, location: .local(ordinary.localURL.path))), "unrelated local location remains native")
        let sibling = LocalNode(localURL: URL(fileURLWithPath: fixture.mount.root + "-sibling"), isDirectory: true)
        try checks.require(native(capture(sibling, location: .local(sibling.localURL.path))), "mount root prefix respects component boundary")
        try checks.require(rejected(capture(ordinary)), "owned navigation with unrelated stale root rejected")
        let aggregate = RemoteNode(provider: Provider(id: "cloudmount"), path: "", isDirectory: true)
        try checks.require(rejected(capture(aggregate, location: .remote("cloudmount", ""))), "aggregate provider root cannot become filesystem create target")

        let bridge = NativeCreate(resolver: CreateResolver(fixture), mountGenerations: { [:] })
        bridge.remember([fixture.mount], generations: [fixture.mount.mountID: fixture.generation])
        try checks.require(bridge.verifiedGenerations([fixture.mount.root: fixture.generation]) == [fixture.mount.root: fixture.generation], "authenticated snapshot bound to matching current fsid")
        try checks.require(bridge.verifiedGenerations([fixture.mount.root: "replacement"]).isEmpty, "remount invalidates remembered generation")
        try checks.require(bridge.verifiedGenerations([:]).isEmpty, "unmount invalidates remembered generation")
        for stamps in [[:], [UUID(): fixture.generation], [fixture.mount.mountID: ""], [fixture.mount.mountID: String(repeating: "g", count: 81)]] {
            bridge.remember([fixture.mount], generations: stamps)
            try checks.require(bridge.verifiedGenerations([fixture.mount.root: fixture.generation]).isEmpty, "invalid snapshot cannot authenticate root")
        }
        bridge.remember([fixture.mount], generations: [fixture.mount.mountID: fixture.generation])
        bridge.remember([])
        try checks.require(bridge.verifiedGenerations([fixture.mount.root: fixture.generation]).isEmpty, "disconnect clears previous snapshot")
        try checks.require(try fixture.names(target).isEmpty, "capture and snapshot tests perform no create")
        print("Native create capture: local ownership, read-only and generation boundaries passed.")
    }

    static func main() throws {
        let checks = CreateChecks()
        try checks.require(Thread.isMainThread, "test entry runs on main thread")
        let fixture = try CreateFixture()
        try atomic(fixture, checks)
        try pipeline(fixture, checks)
        try capture(fixture, checks)
        print("Native create: \(checks.count) checks passed (real local exclusive creates/fsid; mock CLI; no UI or remote files).")
    }
}
