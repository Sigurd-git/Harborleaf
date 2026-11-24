import AppKit
import CryptoKit
import Darwin

// Compile with the production sources listed in scripts/test-sheru-native.sh.
// No UI, pasteboard, installed app, CLI process or remote filesystem is used.
private final class TransferResolver: NativePathResolving {
    var stamps: [String: String]
    var registered: [NativeMount]
    var blocked = Set<UUID>()
    var statusCalls: [UUID] = []
    var validated: [NativeOpenItem] = []
    var mountCalls = 0
    var offMain = true

    init(_ mounts: [NativeMount], stamps: [String: String]) {
        registered = mounts; self.stamps = stamps
    }
    func generations() -> [String: String] { stamps }
    func mounts() throws -> [NativeMount] {
        offMain = offMain && !Thread.isMainThread; mountCalls += 1
        return registered
    }
    func status(_ mount: NativeMount) throws -> NativeOpenStatus {
        offMain = offMain && !Thread.isMainThread; statusCalls.append(mount.mountID)
        return NativeOpenStatus(mountID: mount.mountID, root: mount.root, online: true,
            initialized: true, identityBlocked: blocked.contains(mount.mountID), badges: [:])
    }
    func validate(_ item: NativeOpenItem) throws {
        offMain = offMain && !Thread.isMainThread; validated.append(item)
        // Mock only authenticated CLI identity. Exercise production path/type/fsid checks.
        try NativePathResolver().validate(item)
    }
}

private final class TransferMover: NativeFileDragMoving {
    private let real = NativeFileDragMover()
    var preflights = 0
    var copyAttempts = 0
    var copies = 0
    var moves = 0
    var failCopyAt: Int?
    var partialBeforeFailure = false
    var afterPreflight: (() -> Void)?
    var afterCopy: (() -> Void)?
    var offMain = true

    func preflight(_ plan: NativeFileDragPlan) throws {
        offMain = offMain && !Thread.isMainThread; preflights += 1
        try real.preflight(plan)
        afterPreflight?()
    }
    func move(_ source: NativeOpenItem, to target: NativeOpenItem) throws {
        offMain = offMain && !Thread.isMainThread; moves += 1
        try real.move(source, to: target)
    }
    func copy(_ source: URL, to target: NativeOpenItem) throws {
        offMain = offMain && !Thread.isMainThread; copyAttempts += 1
        if copyAttempts == failCopyAt {
            if partialBeforeFailure {
                try FileManager.default.createDirectory(at: target.url, withIntermediateDirectories: false)
                try Data("partial content".utf8).write(to: target.url.appendingPathComponent("partial.txt"))
            }
            throw bridgeError("injected second-copy failure")
        }
        try real.copy(source, to: target); copies += 1
        afterCopy?()
    }
}

private struct TransferFailure: Error, CustomStringConvertible {
    let description: String
}

private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw TransferFailure(description: message) }
}

private final class TransferFixture {
    let root: URL
    let source: NativeMount
    let destination: NativeMount
    let local: URL
    let stamps: [String: String]

    init(readOnlySource: Bool = false) throws {
        // /tmp and /var are symlinks on macOS; the production validator rejects
        // symlink ancestors. Use a unique, disposable canonical repository path.
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        root = repository.appendingPathComponent(".test-work/native-transfer-" + UUID().uuidString)
        let sourceURL = root.appendingPathComponent("Source")
        let destinationURL = root.appendingPathComponent("Destination")
        local = root.appendingPathComponent("Local")
        for url in [sourceURL, destinationURL, local] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        source = NativeMount(mountID: UUID(), root: sourceURL.path, readOnly: readOnlySource, state: "mounted")
        destination = NativeMount(mountID: UUID(), root: destinationURL.path, readOnly: false, state: "mounted")
        var values: [String: String] = [:]
        for url in [sourceURL, destinationURL] {
            var filesystem = statfs()
            try require(statfs(url.path, &filesystem) == 0, "fixture statfs failed")
            values[url.path] = "\(filesystem.f_fsid.val.0):\(filesystem.f_fsid.val.1)"
        }
        stamps = values
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func item(_ path: String, in mount: NativeMount? = nil, directory: Bool = false) -> NativeOpenItem {
        let value = mount ?? source
        return NativeOpenItem(mount: value, path: path, generation: stamps[value.root]!, isDirectory: directory)
    }
    var target: NativeOpenItem { item("", in: destination, directory: true) }
    func plan(_ paths: [String]) -> NativeFileDragPlan {
        // Deliberately use isDirectory=false, as external file URLs do. Production
        // must determine directory types from metadata rather than trust UI flags.
        NativeFileDragPlan(sources: paths.map { item($0) }, destination: target, copy: true)
    }
    func localPlan(_ paths: [String]) -> NativeFileDragPlan {
        NativeFileDragPlan(sources: [], destination: target, copy: true,
            localSources: paths.map { NativeLocalDragItem(url: local.appendingPathComponent($0)) })
    }
    func resolver() -> TransferResolver { TransferResolver([source, destination], stamps: stamps) }

    @discardableResult
    func write(_ path: String, under directory: URL? = nil, bytes: Data? = nil) throws -> URL {
        let url = (directory ?? URL(fileURLWithPath: source.root)).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Includes NULs, non-UTF8 bytes and repeated blocks; a text-only or
        // truncated copy cannot pass the size + SHA-256 comparison below.
        let contents = bytes ?? Data((0..<65_793).map { UInt8(($0 * 37 + 19) % 256) })
        try contents.write(to: url)
        return url
    }

    func populate(under directory: URL? = nil) throws {
        try write("音频 sample.bin", under: directory)
        try write("Session/nested/deeper/data.bin", under: directory, bytes: Data((0..<8_193).map { UInt8($0 % 251) }))
        try write("Session/empty.dat", under: directory, bytes: Data())
        try FileManager.default.createDirectory(at: (directory ?? URL(fileURLWithPath: source.root))
            .appendingPathComponent("Session/empty directory"), withIntermediateDirectories: true)
    }
}

// A tree inventory does not follow links or read special files (in particular
// FIFOs). Include empty directories, byte lengths and SHA-256 for every file.
private func inventory(_ url: URL) throws -> [String: String] {
    var result: [String: String] = [:]
    func visit(_ candidate: URL, relative: String) throws {
        var metadata = stat()
        try require(lstat(candidate.path, &metadata) == 0, "lstat failed: " + candidate.path)
        switch metadata.st_mode & S_IFMT {
        case S_IFDIR:
            result[relative] = "directory"
            for child in try FileManager.default.contentsOfDirectory(at: candidate, includingPropertiesForKeys: nil)
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                try visit(child, relative: relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent)
            }
        case S_IFREG:
            let bytes = try Data(contentsOf: candidate)
            try require(Int64(bytes.count) == metadata.st_size, "fixture byte count disagrees with stat")
            result[relative] = "\(bytes.count):" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        case S_IFLNK:
            result[relative] = "symlink:" + (try FileManager.default.destinationOfSymbolicLink(atPath: candidate.path))
        case S_IFIFO: result[relative] = "fifo"
        default: result[relative] = "special:\(metadata.st_mode & S_IFMT)"
        }
    }
    try visit(url, relative: "")
    return result
}

private func runTransfer(_ plan: NativeFileDragPlan, resolver: TransferResolver, mover: TransferMover,
                         copies: Int, refresh: Bool, failure: String? = nil) throws {
    var messages: [String] = [], events: [String] = []
    var finished = false, callbacksOnMain = true
    let pipeline = NativeFileDragPipeline(resolver: resolver, mover: mover) { message in
        callbacksOnMain = callbacksOnMain && Thread.isMainThread; messages.append(message)
    }
    pipeline.didFinish = {
        callbacksOnMain = callbacksOnMain && Thread.isMainThread; finished = true
    }
    try require(pipeline.submit(plan, isCurrent: { true }, refresh: {
        callbacksOnMain = callbacksOnMain && Thread.isMainThread; events.append("refresh")
    }, cancel: {
        callbacksOnMain = callbacksOnMain && Thread.isMainThread; events.append("cancel")
    }), "valid transfer was refused")
    try require(!pipeline.submit(plan, isCurrent: { true }, refresh: {}, cancel: {}), "busy transfer accepted a duplicate batch")
    let deadline = ProcessInfo.processInfo.systemUptime + 10
    while !finished && ProcessInfo.processInfo.systemUptime < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
    }
    // Do not let a timed-out worker race fixture cleanup or the next scenario.
    guard finished else { fatalError("transfer timed out; possible blocking special-file read") }
    try require(!pipeline.busy, "completion left the pipeline busy")
    try require(mover.copies == copies && mover.moves == 0,
        "expected \(copies) copies and no moves; got \(mover.copies)/\(mover.moves), reports: \(messages)")
    try require(resolver.offMain && mover.offMain && callbacksOnMain, "filesystem/CLI work or completion ran on the wrong thread")
    try require(events == [refresh ? "refresh" : "cancel"], "wrong refresh/cancel result: \(events)")
    if let failure {
        try require(messages.count == 1 && messages[0].contains("已完成 \(copies)/\(plan.count) 个项目") && messages[0].contains(failure),
            "missing completed count or failure reason: \(messages)")
    } else { try require(messages.isEmpty, "successful copy reported an error: \(messages)") }
}

@main
struct NativeTransferTests {
    static func main() throws {
        var passed = 0, failures: [String] = []
        func scenario(_ name: String, _ body: () throws -> Void) {
            do { try body(); passed += 1; print("PASS: " + name) }
            catch { failures.append(name + ": " + String(describing: error)); print("FAIL: " + failures.last!) }
        }

        scenario("cross-mount file and nested directory copy preserves source and all bytes") {
            let fixture = try TransferFixture()
            try fixture.populate()
            let before = try inventory(URL(fileURLWithPath: fixture.source.root))
            let resolver = fixture.resolver(), mover = TransferMover()
            let plan = fixture.plan(["音频 sample.bin", "Session"])
            try runTransfer(plan, resolver: resolver, mover: mover, copies: 2, refresh: true)
            try require(try inventory(URL(fileURLWithPath: fixture.source.root)) == before, "copy changed source tree or file hashes")
            try require(try inventory(URL(fileURLWithPath: fixture.destination.root)) == before, "destination tree, file sizes or SHA-256 differ")
            try require(resolver.mountCalls == 1 && resolver.statusCalls.count == 2 &&
                Set(resolver.statusCalls) == Set([fixture.source.mountID, fixture.destination.mountID]), "both mounts must be authenticated exactly once")
            try require(resolver.validated.contains(where: { $0.mount == fixture.source && $0.path == "Session" && $0.isDirectory }),
                "external directory type was not checked by production path validation")
        }

        scenario("read-only source mount and non-writable source file can be copied") {
            let fixture = try TransferFixture(readOnlySource: true)
            let file = try fixture.write("locked.bin")
            try require(chmod(file.path, 0o444) == 0, "could not make fixture file read-only")
            let before = try inventory(URL(fileURLWithPath: fixture.source.root))
            let resolver = fixture.resolver(), mover = TransferMover()
            try runTransfer(fixture.plan(["locked.bin"]), resolver: resolver, mover: mover, copies: 1, refresh: true)
            try require(try inventory(URL(fileURLWithPath: fixture.source.root)) == before, "read-only source was changed")
            try require(try inventory(URL(fileURLWithPath: fixture.destination.root)) == before, "read-only file bytes differ")
            var metadata = stat()
            try require(lstat(file.path, &metadata) == 0 && metadata.st_mode & 0o222 == 0, "copy changed source permissions")
        }

        scenario("Option selects same-mount copy and executes without deleting source") {
            let fixture = try TransferFixture()
            let file = try fixture.write("option.bin")
            let destination = URL(fileURLWithPath: fixture.source.root).appendingPathComponent("Drop")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let before = try inventory(file)
            let ordinary = NativeFileDragPlan.operation(mask: [.copy, .move], option: false)
            let option = NativeFileDragPlan.operation(mask: [.copy, .move], option: true)
            try require(ordinary == .move && option == .copy, "Option did not change move into copy")
            try require(NativeFileDragPlan.operation(mask: [.move], option: true).isEmpty,
                "Option silently fell back to a destructive move")
            try require(NativeFileDragPlan.operation(mask: [.copy], option: false) == .copy &&
                NativeFileDragPlan.operation(mask: [.generic], option: true).isEmpty, "unsupported source masks were misclassified")
            let plan = NativeFileDragPlan(sources: [fixture.item("option.bin")],
                destination: fixture.item("Drop", directory: true), copy: option == .copy)
            let resolver = TransferResolver([fixture.source], stamps: fixture.stamps), mover = TransferMover()
            try runTransfer(plan, resolver: resolver, mover: mover, copies: 1, refresh: true)
            try require(try inventory(file) == before, "Option copy removed or changed source")
            try require(try inventory(destination.appendingPathComponent("option.bin")) == before, "Option copy changed bytes")
            try require(resolver.statusCalls == [fixture.source.mountID], "same mount was authenticated more than once")
        }

        scenario("local file and nested directory import preserves local source and hashes") {
            let fixture = try TransferFixture()
            try fixture.populate(under: fixture.local)
            let before = try inventory(fixture.local)
            let resolver = TransferResolver([fixture.destination], stamps: fixture.stamps), mover = TransferMover()
            try runTransfer(fixture.localPlan(["音频 sample.bin", "Session"]), resolver: resolver, mover: mover, copies: 2, refresh: true)
            try require(try inventory(fixture.local) == before, "local import changed source")
            try require(try inventory(URL(fileURLWithPath: fixture.destination.root)) == before, "local import lost subtree or changed bytes")
            try require(resolver.statusCalls == [fixture.destination.mountID] &&
                resolver.validated.allSatisfy { $0.mount == fixture.destination }, "unmanaged local source required a CloudMount identity")
        }

        for local in [false, true] {
            let kind = local ? "local" : "mounted"
            scenario("\(kind) second-item collision preflights entire batch without writes") {
                let fixture = try TransferFixture()
                let source = local ? fixture.local : URL(fileURLWithPath: fixture.source.root)
                try fixture.write("first.bin", under: source)
                try fixture.write("collision/nested/data.bin", under: source)
                try fixture.write("collision", under: URL(fileURLWithPath: fixture.destination.root), bytes: Data("keep existing".utf8))
                let beforeSource = try inventory(source)
                let beforeDestination = try inventory(URL(fileURLWithPath: fixture.destination.root))
                let resolver = fixture.resolver(), mover = TransferMover()
                let plan = local ? fixture.localPlan(["first.bin", "collision"]) : fixture.plan(["first.bin", "collision"])
                try runTransfer(plan, resolver: resolver, mover: mover, copies: 0, refresh: false, failure: "同名")
                try require(mover.copyAttempts == 0 && mover.preflights == 1, "collision was discovered after a write attempt")
                try require(try inventory(source) == beforeSource, "collision changed source")
                try require(try inventory(URL(fileURLWithPath: fixture.destination.root)) == beforeDestination, "collision wrote first item or overwrote existing bytes")
            }

            for hazard in ["source symlink", "subtree file symlink", "subtree directory symlink", "source FIFO", "subtree FIFO"] {
                scenario("\(kind) \(hazard) rejects whole batch before first write") {
                    let fixture = try TransferFixture()
                    let source = local ? fixture.local : URL(fileURLWithPath: fixture.source.root)
                    try fixture.write("first.bin", under: source)
                    let outside = try fixture.write("outside/sentinel.bin", under: fixture.root)
                    let outsideBefore = try inventory(outside.deletingLastPathComponent())
                    let dangerous = source.appendingPathComponent("hazard")
                    if hazard.hasPrefix("subtree") {
                        try fixture.write("hazard/ordinary.bin", under: source)
                    }
                    switch hazard {
                    case "source symlink":
                        try FileManager.default.createSymbolicLink(at: dangerous, withDestinationURL: outside)
                    case "subtree file symlink":
                        try FileManager.default.createSymbolicLink(at: dangerous.appendingPathComponent("link"), withDestinationURL: outside)
                    case "subtree directory symlink":
                        try FileManager.default.createSymbolicLink(at: dangerous.appendingPathComponent("link"), withDestinationURL: outside.deletingLastPathComponent())
                    default:
                        let fifo = hazard == "source FIFO" ? dangerous : dangerous.appendingPathComponent("pipe")
                        try require(mkfifo(fifo.path, 0o600) == 0, "could not create FIFO fixture")
                    }
                    let beforeSource = try inventory(source)
                    let beforeDestination = try inventory(URL(fileURLWithPath: fixture.destination.root))
                    let resolver = fixture.resolver(), mover = TransferMover()
                    let plan = local ? fixture.localPlan(["first.bin", "hazard"]) : fixture.plan(["first.bin", "hazard"])
                    try runTransfer(plan, resolver: resolver, mover: mover, copies: 0, refresh: false,
                        failure: hazard.contains("symlink") || (!local && hazard == "source FIFO") ? "符号链接" : "特殊文件")
                    try require(mover.copyAttempts == 0, "unsafe source reached copy API")
                    try require(try inventory(source) == beforeSource, "unsafe batch changed source")
                    try require(try inventory(URL(fileURLWithPath: fixture.destination.root)) == beforeDestination, "unsafe second item allowed first item to be written")
                    try require(try inventory(outside.deletingLastPathComponent()) == outsideBefore, "symlink escape changed outside files")
                }
            }
        }

        for sourceChanges in [true, false] {
            for phase in ["before submit", "after preflight", "after first copy"] {
                let side = sourceChanges ? "source" : "destination"
                scenario("\(side) generation changes \(phase) stop remaining copies") {
                    let fixture = try TransferFixture()
                    try fixture.write("first.bin"); try fixture.write("second.bin")
                    let before = try inventory(URL(fileURLWithPath: fixture.source.root))
                    let resolver = fixture.resolver(), mover = TransferMover()
                    let root = sourceChanges ? fixture.source.root : fixture.destination.root
                    let change = { resolver.stamps[root] = "remounted-fixture" }
                    if phase == "before submit" { change() }
                    if phase == "after preflight" { mover.afterPreflight = change }
                    if phase == "after first copy" { mover.afterCopy = change }
                    let count = phase == "after first copy" ? 1 : 0
                    try runTransfer(fixture.plan(["first.bin", "second.bin"]), resolver: resolver, mover: mover,
                        copies: count, refresh: count == 1 && sourceChanges, failure: "重新连接")
                    try require(mover.copyAttempts == count, "stale identity reached another copy attempt")
                    try require(try inventory(URL(fileURLWithPath: fixture.source.root)) == before, "generation failure deleted or modified source")
                    let destination = URL(fileURLWithPath: fixture.destination.root)
                    if count == 1 {
                        try require(try inventory(destination.appendingPathComponent("first.bin")) == inventory(fixture.item("first.bin").url), "completed copy lost bytes")
                        try require(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("second.bin").path), "copied second item after remount")
                    } else {
                        try require(try inventory(destination) == ["": "directory"], "generation failure wrote destination")
                    }
                }
            }

            scenario("\(sourceChanges ? "source" : "destination") forged fsid reaches and fails production validator") {
                let fixture = try TransferFixture()
                try fixture.write("identity.bin")
                let resolver = fixture.resolver(), mover = TransferMover()
                let root = sourceChanges ? fixture.source.root : fixture.destination.root
                let forged = "0:0"
                resolver.stamps[root] = forged
                let source = NativeOpenItem(mount: fixture.source, path: "identity.bin",
                    generation: sourceChanges ? forged : fixture.stamps[fixture.source.root]!)
                let destination = NativeOpenItem(mount: fixture.destination, path: "",
                    generation: sourceChanges ? fixture.stamps[fixture.destination.root]! : forged, isDirectory: true)
                let before = try inventory(URL(fileURLWithPath: fixture.source.root))
                try runTransfer(NativeFileDragPlan(sources: [source], destination: destination, copy: true),
                    resolver: resolver, mover: mover, copies: 0, refresh: false, failure: sourceChanges ? "重新连接" : "连接已经变化")
                try require(resolver.validated.contains(where: { $0.mount.root == root && $0.generation == forged }), "mock intercepted forged fsid before production validation")
                try require(mover.preflights == 0 && mover.copyAttempts == 0, "fsid mismatch reached mover")
                try require(try inventory(URL(fileURLWithPath: fixture.source.root)) == before, "fsid mismatch changed source")
                try require(try inventory(URL(fileURLWithPath: fixture.destination.root)) == ["": "directory"], "fsid mismatch wrote destination")
            }
        }

        scenario("blocked source identity is checked independently of healthy destination") {
            let fixture = try TransferFixture()
            try fixture.write("blocked.bin")
            let before = try inventory(URL(fileURLWithPath: fixture.source.root))
            let resolver = fixture.resolver(), mover = TransferMover()
            resolver.blocked.insert(fixture.source.mountID)
            try runTransfer(fixture.plan(["blocked.bin"]), resolver: resolver, mover: mover, copies: 0, refresh: false, failure: "连接的状态")
            try require(Set(resolver.statusCalls) == Set([fixture.source.mountID, fixture.destination.mountID]), "source status was not authenticated separately")
            try require(resolver.validated.isEmpty && mover.preflights == 0 && mover.copyAttempts == 0, "blocked source reached metadata or writes")
            try require(try inventory(URL(fileURLWithPath: fixture.source.root)) == before, "blocked source changed")
            try require(try inventory(URL(fileURLWithPath: fixture.destination.root)) == ["": "directory"], "blocked identity wrote destination")
        }

        scenario("second copy failure reports 1/3, keeps first result and every source") {
            let fixture = try TransferFixture()
            for path in ["first.bin", "second.bin", "third.bin"] { try fixture.write(path) }
            let before = try inventory(URL(fileURLWithPath: fixture.source.root))
            let resolver = fixture.resolver(), mover = TransferMover()
            mover.failCopyAt = 2
            try runTransfer(fixture.plan(["first.bin", "second.bin", "third.bin"]), resolver: resolver, mover: mover,
                copies: 1, refresh: true, failure: "injected second-copy failure")
            try require(mover.copyAttempts == 2, "pipeline continued after failed copy")
            try require(try inventory(URL(fileURLWithPath: fixture.source.root)) == before, "partial failure changed sources")
            let destination = URL(fileURLWithPath: fixture.destination.root)
            try require(try inventory(destination.appendingPathComponent("first.bin")) == inventory(fixture.item("first.bin").url), "completed copy was rolled back or corrupted")
            let tree = try inventory(destination)
            try require(Set(tree.keys) == Set(["", "first.bin"]), "failed or unattempted items appeared in destination")
        }

        scenario("first recursive copy partial failure refreshes destination and preserves every source") {
            let fixture = try TransferFixture()
            try fixture.populate()
            let before = try inventory(URL(fileURLWithPath: fixture.source.root))
            let resolver = fixture.resolver(), mover = TransferMover()
            mover.failCopyAt = 1; mover.partialBeforeFailure = true
            try runTransfer(fixture.plan(["Session", "音频 sample.bin"]), resolver: resolver, mover: mover,
                copies: 0, refresh: true, failure: "复制“Session”未完成，目标可能包含部分内容")
            try require(mover.copyAttempts == 1, "partial copy did not stop remaining items")
            try require(try inventory(URL(fileURLWithPath: fixture.source.root)) == before, "partial first copy changed source")
            let destination = URL(fileURLWithPath: fixture.destination.root)
            try require(try Data(contentsOf: destination.appendingPathComponent("Session/partial.txt")) == Data("partial content".utf8), "partial result was hidden by destructive rollback")
            try require(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("音频 sample.bin").path), "unattempted item was copied")
        }

        scenario("mounted plus unmanaged local mixed batch is refused without any work") {
            let fixture = try TransferFixture()
            try fixture.write("remote.bin"); try fixture.write("local.bin", under: fixture.local)
            let before = try inventory(fixture.root)
            let resolver = fixture.resolver(), mover = TransferMover()
            let plan = NativeFileDragPlan(sources: [fixture.item("remote.bin")], destination: fixture.target, copy: true,
                localSources: [NativeLocalDragItem(url: fixture.local.appendingPathComponent("local.bin"))])
            var callback = false
            let pipeline = NativeFileDragPipeline(resolver: resolver, mover: mover) { _ in callback = true }
            pipeline.didFinish = { callback = true }
            try require(!pipeline.submit(plan, isCurrent: { true }, refresh: { callback = true }, cancel: { callback = true }), "mixed source batch was accepted")
            try require(!pipeline.busy && !callback && resolver.mountCalls == 0 && resolver.statusCalls.isEmpty &&
                resolver.validated.isEmpty && mover.preflights == 0 && mover.copyAttempts == 0, "mixed batch scheduled work or callbacks")
            try require(try inventory(fixture.root) == before, "mixed batch mutated files")
        }

        print("Native transfer: \(passed) scenarios passed, \(failures.count) failed (real local trees and SHA-256; mocked mount identity; no UI or remote access).")
        if !failures.isEmpty { throw TransferFailure(description: failures.joined(separator: "\n")) }
    }
}
