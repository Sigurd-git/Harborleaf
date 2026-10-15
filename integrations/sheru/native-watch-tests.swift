import Foundation
import Darwin

@main
struct NativeWatchTests {
    static func main() throws {
        if CommandLine.arguments.contains("--watch") { try mockCLI(); return }
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) throws {
            guard condition() else { throw bridgeError("FAIL: " + name) }; checks += 1
        }
        func wait(_ condition: () -> Bool) -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            while !condition() && ProcessInfo.processInfo.systemUptime < deadline {
                _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            }
            return condition()
        }
        let id = UUID(), other = UUID()
        let paths = (0..<513).map { "目录/" + String(repeating: "测\"试", count: 60) + String($0) }
        let batches = try NativeWatch.batches(paths, mountID: id)
        let runtimeBatches = try NativeWatch.batches(paths.sorted(), mountID: id)
        try check(batches.flatMap { $0 } == paths, "watch batching preserves 513 long Unicode paths")
        let fits = try batches.allSatisfy {
            try JSONSerialization.data(withJSONObject: ["request": "watch", "subscription": String(repeating: "s", count: 80), "mountID": id.uuidString, "paths": $0]).count <= 65_536 && $0.count <= 256
        }
        try check(fits, "actual escaped JSON and subscription overhead fit both limits")
        var events: [[String: Any]] = []
        var cached: [String: [String: String]] = [:]
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let watch = NativeWatch(launchPath: executable.path) { event in
            events.append(event)
            guard let key = event["subscription"] as? String else { return }
            if event["event"] as? String == "snapshot" { cached[key] = [:] }
            var badges = cached[key] ?? [:]
            for path in event["removed"] as? [String] ?? [] { badges.removeValue(forKey: path) }
            badges.merge(event["badges"] as? [String: String] ?? [:]) { _, new in new }
            cached[key] = badges
        }
        defer { watch.stop() }
        watch.start(); watch.replace([id: Set(paths)])
        try check(wait { events.filter { $0["event"] as? String == "snapshot" }.count == runtimeBatches.count }, "all large batches pass through nonblocking pipe")
        try check(wait { runtimeBatches.allSatisfy { batch in cached.values.contains { badges in
            batch.enumerated().allSatisfy { badges[$0.element] == ($0.offset == 0 ? "pending" : "online") }
        } } }, "burst snapshots and changed paths preserve every subscribed badge")
        let firstPID = try events.compactMap { $0["mockPID"] as? Int32 }.first.unwrap("missing child PID")
        watch.replace([id: ["new"], other: ["other"]])
        try check(wait { cached.values.contains { $0["other"] == "pending" } }, "second mount uses same persistent channel")
        try check(Set(events.compactMap { $0["mockPID"] as? Int32 }) == [firstPID], "subscriptions do not spawn another CLI")
        try check(wait { events.contains { ($0["status"] as? [String: Bool])?["online"] == false } }, "heartbeat status survives delivery coalescing")
        let unrelated = Process(); unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep"); unrelated.arguments = ["10"]
        try unrelated.run(); defer { if unrelated.isRunning { unrelated.terminate() } }
        watch.stop()
        try check(wait { kill(firstPID, 0) != 0 }, "owned watch child is reaped after stop")
        try check(unrelated.isRunning, "unrelated processes are not terminated")
        print("Native watch: \(checks) checks passed")
    }

    private static func mockCLI() throws {
        signal(SIGPIPE, SIG_IGN)
        func emit(_ value: [String: Any]) throws {
            var value = value; value["version"] = 1; value["mockPID"] = getpid()
            try FileHandle.standardOutput.write(contentsOf: JSONSerialization.data(withJSONObject: value) + Data([10]))
        }
        try emit(["event": "mounts", "mounts": []])
        var pending = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if count == 0 { return }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return }
            pending.append(contentsOf: buffer.prefix(count))
            while let end = pending.firstIndex(of: 10) {
                let data = Data(pending[..<end]); pending.removeSubrange(...end)
                guard data.count <= 65_536, let request = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { exit(2) }
                if request["request"] as? String == "close" { return }
                guard request["request"] as? String == "watch", let key = request["subscription"] as? String,
                      let id = request["mountID"] as? String, let paths = request["paths"] as? [String] else { continue }
                guard paths.count <= 256 else { exit(3) }
                var event: [String: Any] = ["event": "snapshot", "subscription": key, "mountID": id, "generation": "1:2", "revision": 1,
                    "badges": Dictionary(uniqueKeysWithValues: paths.map { ($0, "online") }), "removed": [], "status": ["online": true]]
                try emit(event)
                event["event"] = "delta"; event["revision"] = 2
                event["badges"] = paths.first.map { [$0: "pending"] } ?? [:]
                try emit(event)
                event["event"] = "heartbeat"; event["badges"] = [:]; event["status"] = ["online": false]
                try emit(event)
            }
        }
    }
}

private extension Optional {
    func unwrap(_ message: String) throws -> Wrapped {
        guard let value = self else { throw bridgeError(message) }; return value
    }
}
