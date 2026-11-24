import Foundation
import AppKit

private final class CollectionReads { var count = 0 }
private struct CountedNodes: RandomAccessCollection {
    let reads: CollectionReads
    let startIndex = 0
    let endIndex = 100_000
    subscript(index: Int) -> Int { reads.count += 1; return index }
}

@main
struct NativeBridgePolicyCheck {
    static func main() throws {
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) throws {
            guard condition() else { throw bridgeError("FAIL: " + name) }
            checks += 1
        }
        let id = UUID(), otherID = UUID()
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("CloudMount/test").path
        let mount = NativeMount(mountID: id, root: root, readOnly: false, state: "mounted")
        let other = NativeMount(mountID: otherID, root: root + "/nested", readOnly: false, state: "mounted")
        let provider = "cloudmount/" + id.uuidString
        try check(NativeSelection.remote(provider: provider, path: "目录 空格/quote \"测试.txt", mounts: [mount])?.1 == "目录 空格/quote \"测试.txt", "preserve unicode spaces and quotes")
        try check(NativeSelection.remote(provider: "cloudmount", path: id.uuidString + "/a/b", mounts: [mount])?.1 == "a/b", "aggregate connector uses UUID wire prefix")
        try check(NativeSelection.remote(provider: provider, path: "folder/", mounts: [mount])?.1 == "folder", "directory trailing slash")
        for path in ["../x", "a/../x", "a/./b", "/etc/passwd", "a//b", "x\0y", ".cloudmount-status.json", ".cloudmount-trash/receipt"] {
            try check(NativeSelection.remote(provider: provider, path: path, mounts: [mount]) == nil, "reject invalid or synthetic path: " + path)
        }
        try check(NativeSelection.remote(provider: "other/" + id.uuidString, path: "a", mounts: [mount]) == nil, "reject other provider")
        try check(NativeSelection.remote(provider: provider, path: "a", mounts: []) == nil, "reject unavailable mount")
        try check(NativeSelection.remote(provider: provider, path: "a", mounts: [mount, mount]) == nil, "reject duplicate mount identities")
        try check(NativeSelection.local(url: URL(fileURLWithPath: root + "2/a"), mounts: [mount]) == nil, "component boundary for local roots")
        try check(NativeSelection.local(url: URL(fileURLWithPath: root + "/nested/a"), mounts: [mount, other]) == nil, "reject ambiguous nested mounts")
        try check(NativeSelection.local(url: URL(fileURLWithPath: root + "/a"), mounts: [mount])?.1 == "a", "local node maps to mount-relative path")
        try check(NativeSelection.local(url: URL(string: "https://example.test/a")!, mounts: [mount]) == nil, "reject non-file URL")
        try check(NativeSelection.make([(mount, "a"), (other, "b")]) == nil, "reject selection across connections")
        try check(NativeSelection.make([]) == nil, "reject empty selection")
        try check(NativeSelection.make(Array(repeating: (mount, "a"), count: 257)) == nil, "bound selection before deduplication")
        let selected = NativeSelection.make([(mount, "folder/child"), (mount, "folder"), (mount, "folder"), (mount, "other")])!
        try check(selected.paths == ["folder", "folder/child", "other"], "deduplicate immutable paths")
        try check(selected.deletionPaths == ["folder", "other"], "fold parent-child deletion once")
        try check(nativeMountGeneration("/not-a-real-cloudmount-mount") == nil, "missing mount cannot acquire a generation")
        try check(nativeSnapshotIsFresh(10, now: 17.99), "current snapshot is usable")
        try check(!nativeSnapshotIsFresh(10, now: 18), "later slow batch cannot renew an older success state")
        try check(!nativeSnapshotIsFresh(-.infinity, now: 20) && !nativeSnapshotIsFresh(21, now: 20), "invalid snapshot clocks fail closed")

        let reads = CollectionReads()
        let visible = nativeIndexedValues(CountedNodes(reads: reads), indexes: [0, 50_000, 99_999])
        try check(reads.count == 3 && visible[50_000] as? Int == 50_000, "large grid only reads requested nodes")
        let slice = nativeIndexedValues(Array(0..<100)[50..<100], indexes: [0, 49, -1, 50])
        try check(slice.count == 2 && slice[0] as? Int == 50 && slice[49] as? Int == 99, "collection offsets and bounds")
        try check(nativeIndexedValues([1, 2, 3], indexes: Array(0..<257)).isEmpty, "bound visible/selected collection requests")
        try check(nativeIndexedValues(123, indexes: [0]).isEmpty, "unknown collection layout opts out")
        try check(NativeBadges.visibleRows(NSRange(location: NSNotFound, length: 1), count: 10).isEmpty, "offscreen outline has no rows")
        try check(NativeBadges.visibleRows(NSRange(location: 999, length: Int.max), count: 1_000) == 999..<1_000, "overflow-safe visible range")
        try check(NativeBadges.visibleRows(NSRange(location: 0, length: 100_000), count: 100_000).count == 256, "cap visible row work")
        struct LocalNode { let localURL: URL }
        try check(NativeBadges.target(LocalNode(localURL: URL(fileURLWithPath: root + "/a")), mounts: [mount]) == NativeBadgeTarget(mountID: id, path: "a"), "local mounted file maps to badge identity")
        try check(NativeBadges.target(LocalNode(localURL: URL(fileURLWithPath: "/tmp/ordinary.txt")), mounts: [mount]) == nil, "ordinary files get no CloudMount badge")
        try check(NativeBadges.target(LocalNode(localURL: URL(fileURLWithPath: root + "/.cloudmount-status.json")), mounts: [mount]) == nil, "synthetic nodes get no file badge")
        let badge = NativeBadgeView(frame: NSRect(x: 0, y: 0, width: 13, height: 13))
        badge.update(state: "ready", name: "a")
        try check(badge.accessibilityLabel() == "a：已下载，断网也能用", "badge exposes state to accessibility")
        try check(badge.hitTest(.zero) == nil && !badge.acceptsFirstResponder, "badge preserves file clicks and selection")
        badge.update(state: "conflict", name: "b")
        try check(badge.accessibilityLabel() == "b：两边都改过，等你选择", "reused badge updates both identity and state")
        try check(Set(["online", "ready", "downloading", "pending", "conflict", "error"].map { NativeBadgeView.appearance($0).symbol }).count == 6, "states remain distinct without color")

        let statusPaths = (0..<300).map { "目录/" + String(repeating: "测\"试", count: 90) + String($0) }
        let batches = try NativeCLI.statusBatches(statusPaths, mountID: id)
        try check(batches.flatMap { $0 } == statusPaths, "status batching preserves every path")
        let batchesFit = try batches.allSatisfy { try JSONSerialization.data(withJSONObject: ["request": "status", "mountID": id.uuidString, "paths": $0]).count <= 65_536 && $0.count <= 256 }
        try check(batchesFit, "status batches fit wire size and path limits")

        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let executable = temporary.appendingPathComponent("mock-cli")
        try "#!/bin/sh\nread -r input\nprintf '%s\\n' '{\"ok\":true,\"result\":{\"accepted\":true}}'\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let reply = try NativeCLI.call(["request": "list"], launchPath: executable.path) as? [String: Bool]
        try check(reply?["accepted"] == true, "private file transport reads CLI JSON response")
        try "#!/bin/sh\ntrap '' TERM\nexec /bin/sleep 5\n".write(to: executable, atomically: true, encoding: .utf8)
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try NativeCLI.call(["request": "list"], timeoutSeconds: 0.1, launchPath: executable.path)
            throw bridgeError("FAIL: hung CLI must time out")
        } catch NativeCLIError.uncertain {
            try check(ProcessInfo.processInfo.systemUptime - start < 2, "hung CLI has a hard deadline even when TERM is ignored")
        }
        print("Native bridge policy: \(checks) checks passed")
    }
}
