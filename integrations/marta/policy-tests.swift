import Foundation

@main
struct MartaPolicyTests {
    static func main() throws {
        let root = "/Users/fixture/Harborleaf/连接-AAAAAA"
        let mount = MartaMount(mountID: UUID(), root: root, readOnly: false, state: "mounted")
        let other = MartaMount(mountID: UUID(), root: "/Users/fixture/Harborleaf/other", readOnly: true, state: "mounted")
        let generations = [mount.mountID: "1:2", other.mountID: "3:4"]
        var checks = 0
        func resolve(_ paths: [String], _ available: [MartaMount] = [mount, other], _ ids: [UUID: String]? = nil) -> MartaSelection? {
            MartaSelection.resolve(paths, mounts: available, generations: ids ?? generations)
        }
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message); checks += 1
        }
        check(resolve([root])?.paths == [""], "A mount root must be representable for pin/evict")
        check(resolve([root + "/目录 空格/quote \"文.txt"])?.paths == ["目录 空格/quote \"文.txt"], "Unicode paths remain exact")
        check(resolve([root + "/a", root + "/a"])?.paths == ["a"], "Duplicate selection dispatches once")
        check(resolve([root + "/b", root + "/a"])?.paths == ["a", "b"], "Stable multi-selection")
        check(resolve([root + "/a", root + "/a/b", root + "/b"])?.deletionPaths == ["a", "b"], "Parent deletion folds children")
        check(resolve([other.root])?.mount.readOnly == true, "Read-only remains explicit")
        check(resolve([root + "/a"], [mount], [:]) == nil, "Unmounted/stale identity rejects")
        check(resolve([root + "/a", other.root + "/b"]) == nil, "Cross-mount selection rejects")
        check(resolve([root + "/a"], [mount, mount]) == nil, "Ambiguous roots reject")
        check(resolve([]) == nil, "No selection rejects")
        check(resolve(Array(repeating: root + "/a", count: 257)) == nil, "Bound selection before deduplication")
        for path in ["/etc/passwd", root + "-other/a", root + "/../escape", root + "/a/./b", root + "/a//b",
                     root + "/a/", root + "/.harborleaf-status.json", root + "/a\0", root + "/a\n", root + "/a\\b",
                     "file://" + root + "/a", "relative", root + "/" + String(repeating: "a", count: 4096)] {
            check(resolve([path]) == nil, "Unsafe or unsupported path: \(path)")
        }
        let many = (0..<513).map { "目录/file-\($0)" }
        let batches = try MartaCLI.statusBatches(many, mountID: mount.mountID)
        check(batches.map(\.count) == [256, 256, 1], "Multiple panes batch at the request's count limit")
        check(batches.flatMap { $0 } == many, "Batching loses no watched path")
        let long = (0..<80).map { String(repeating: "目录/", count: 350) + "file-\($0)" }
        let longBatches = try MartaCLI.statusBatches(long, mountID: mount.mountID)
        check(longBatches.flatMap { $0 } == long, "Long Unicode paths remain intact")
        for batch in longBatches {
            let data = try JSONSerialization.data(withJSONObject: ["request": "status", "mountID": mount.mountID.uuidString, "paths": batch])
            precondition(data.count <= 65_536 && batch.count <= 256, "Every encoded request must fit the actual CLI limits")
        }
        check(longBatches.count > 1, "Batch by JSON byte count as well as item count")
        print("Marta policy checks passed: \(checks)")
    }
}
