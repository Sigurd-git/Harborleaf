import Foundation
import Darwin

/// Owns exactly the child it launched. All I/O and recovery happen on a serial
/// utility queue; neither writes nor process termination block AppKit.
final class NativeWatch {
    private let queue = DispatchQueue(label: "com.sigurd.cloudmount.sheru-watch", qos: .utility)
    private let receive: ([String: Any]) -> Void
    private let launchPath: String
    private var child: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var source: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var outbound: [Data] = []
    private var writeOffset = 0
    private var queuedAt = ProcessInfo.processInfo.systemUptime
    private var pending = Data()
    private var interests: [UUID: Set<String>] = [:]
    private var subscriptions: [String: (UUID, Set<String>)] = [:]
    private var serial: UInt64 = 0
    private var started = false
    private var stopped = false
    private var lastFrame = ProcessInfo.processInfo.systemUptime
    private var recovery: DispatchSourceTimer?
    private var pendingEvents: [String: (UInt64, [String: Any])] = [:]
    private var deliverySerial: UInt64 = 0
    private var delivering = false

    init(launchPath: String = NativeCLI.executable, receive: @escaping ([String: Any]) -> Void) {
        self.launchPath = launchPath; self.receive = receive
    }

    func start() { queue.async { self.started = true; self.ensureStarted() } }
    func stop() { queue.async { self.stopped = true; self.recovery?.cancel(); self.recovery = nil; self.pendingEvents.removeAll(); self.closeChild() } }
    func refresh() { queue.async { self.write(["request": "refresh"]) } }
    func replace(_ interests: [UUID: Set<String>]) {
        queue.async {
            guard !self.stopped, self.interests != interests else { return }
            self.interests = interests
            self.reconcile()
        }
    }

    private func ensureStarted() {
        guard !stopped, child == nil else { return }
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: launchPath); process.arguments = ["--watch"]
        process.standardInput = stdin; process.standardOutput = stdout; process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self, weak process] _ in
            guard let self else { return }
            self.queue.async {
                guard self.child === process else { return }
                self.closeChild(); self.deliver(["event": "disconnected"])
            }
        }
        do { try process.run() } catch { scheduleRecovery(); return }
        try? stdin.fileHandleForReading.close(); try? stdout.fileHandleForWriting.close()
        child = process; input = stdin.fileHandleForWriting; output = stdout.fileHandleForReading
        _ = fcntl(input!.fileDescriptor, F_SETNOSIGPIPE, 1)
        _ = fcntl(output!.fileDescriptor, F_SETFL, O_NONBLOCK)
        _ = fcntl(input!.fileDescriptor, F_SETFL, O_NONBLOCK)
        pending.removeAll(); lastFrame = ProcessInfo.processInfo.systemUptime
        let source = DispatchSource.makeReadSource(fileDescriptor: output!.fileDescriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        self.source = source; source.resume()
        subscriptions.removeAll(); reconcile(); scheduleRecovery()
    }

    private func scheduleRecovery() {
        guard recovery == nil, !stopped else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            if self.child != nil && ProcessInfo.processInfo.systemUptime - self.lastFrame > 40 {
                self.closeChild(); self.deliver(["event": "disconnected"])
            }
            if !self.outbound.isEmpty && ProcessInfo.processInfo.systemUptime - self.queuedAt > 5 {
                self.closeChild(); self.deliver(["event": "disconnected"])
            }
            if self.started { self.ensureStarted() }
        }
        recovery = timer; timer.resume()
    }

    private func closeChild() {
        let process = child
        child = nil; source?.cancel(); source = nil; writeSource?.cancel(); writeSource = nil
        try? input?.close(); try? output?.close(); input = nil; output = nil
        subscriptions.removeAll(); pending.removeAll()
        outbound.removeAll(); writeOffset = 0
        guard let process, process.isRunning else { return }
        process.terminate()
        queue.asyncAfter(deadline: .now() + 0.25) {
            // Retain Process until reaped; its identity cannot be replaced by
            // a newly launched child in this instance.
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    private func write(_ object: [String: Any]) {
        guard input != nil, let data = try? JSONSerialization.data(withJSONObject: object), data.count <= 65_536 else { return }
        guard outbound.reduce(0, { $0 + $1.count }) + data.count <= 4_194_304 else { closeChild(); deliver(["event": "disconnected"]); return }
        if outbound.isEmpty { queuedAt = ProcessInfo.processInfo.systemUptime }
        outbound.append(data + Data([10])); flushWrites()
    }

    private func flushWrites() {
        guard let input else { return }
        for _ in 0..<128 {
            guard let bytes = outbound.first else { writeSource?.cancel(); writeSource = nil; return }
            let result = bytes.withUnsafeBytes { Darwin.write(input.fileDescriptor, $0.baseAddress!.advanced(by: writeOffset), $0.count - writeOffset) }
            if result < 0 && errno == EINTR { continue }
            if result < 0 && errno == EAGAIN {
                if writeSource == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: input.fileDescriptor, queue: queue)
                    source.setEventHandler { [weak self] in self?.flushWrites() }
                    writeSource = source; source.resume()
                }
                return
            }
            guard result > 0 else { closeChild(); deliver(["event": "disconnected"]); return }
            writeOffset += result
            if writeOffset == bytes.count { outbound.removeFirst(); writeOffset = 0 }
        }
        // The queue is finite; continue without monopolizing it.
        queue.async { self.flushWrites() }
    }

    private func reconcile() {
        guard child != nil else { return }
        for (key, value) in subscriptions where interests[value.0] != value.1 && !value.1.isSubset(of: interests[value.0] ?? []) {
            write(["request": "unwatch", "subscription": key]); subscriptions.removeValue(forKey: key)
            pendingEvents.removeValue(forKey: key)
        }
        // Regroup only changed mounts; stable sets keep both stream and cache.
        let represented = Dictionary(grouping: subscriptions.values, by: { $0.0 }).mapValues { $0.reduce(into: Set<String>()) { $0.formUnion($1.1) } }
        for (id, paths) in interests where !paths.isEmpty && represented[id] != paths {
            for (key, value) in subscriptions where value.0 == id {
                write(["request": "unwatch", "subscription": key]); subscriptions.removeValue(forKey: key)
                pendingEvents.removeValue(forKey: key)
            }
            guard let batches = try? Self.batches(paths.sorted(), mountID: id) else { continue }
            for batch in batches {
                add(id: id, paths: batch)
            }
        }
    }

    static func batches(_ paths: [String], mountID: UUID) throws -> [[String]] {
        let base = try JSONSerialization.data(withJSONObject: ["request": "watch", "subscription": String(repeating: "s", count: 80), "mountID": mountID.uuidString, "paths": []]).count
        var batches: [[String]] = [], batch: [String] = [], size = base
        for path in paths {
            let bytes = try JSONSerialization.data(withJSONObject: path, options: .fragmentsAllowed).count
            guard base + bytes <= 65_536 else { throw NativeCLIError.uncertain }
            if !batch.isEmpty && (batch.count == 256 || size + bytes + 1 > 65_536) {
                batches.append(batch); batch = []; size = base
            }
            size += bytes + (batch.isEmpty ? 0 : 1); batch.append(path)
        }
        if !batch.isEmpty { batches.append(batch) }
        return batches
    }

    private func add(id: UUID, paths: [String]) {
        guard subscriptions.count < 64, subscriptions.values.reduce(0, { $0 + $1.1.count }) + paths.count <= 4096 else { return }
        serial &+= 1; let key = "s" + String(serial)
        subscriptions[key] = (id, Set(paths))
        write(["request": "watch", "subscription": key, "mountID": id.uuidString, "paths": paths])
    }

    private func readAvailable() {
        guard let output else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        for _ in 0..<128 {
            let count = Darwin.read(output.fileDescriptor, &buffer, buffer.count)
            if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
            if count <= 0 { closeChild(); deliver(["event": "disconnected"]); return }
            pending.append(contentsOf: buffer.prefix(count))
            while let end = pending.firstIndex(of: 10) {
                let data = Data(pending[..<end]); pending.removeSubrange(...end)
                guard data.count <= 2_097_152,
                      let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any], event["version"] as? Int == 1,
                      let kind = event["event"] as? String else { closeChild(); deliver(["event": "disconnected"]); return }
                lastFrame = ProcessInfo.processInfo.systemUptime
                if ["snapshot", "delta", "heartbeat", "unavailable"].contains(kind) {
                    guard let key = event["subscription"] as? String, let subscription = subscriptions[key],
                          event["mountID"] as? String == subscription.0.uuidString else { continue }
                    var filtered = event
                    filtered["badges"] = (event["badges"] as? [String: String] ?? [:]).filter { subscription.1.contains($0.key) && ["online", "ready", "downloading", "pending", "conflict", "error"].contains($0.value) }
                    filtered["removed"] = (event["removed"] as? [String] ?? []).filter { subscription.1.contains($0) }
                    filtered["paths"] = Array(subscription.1)
                    deliver(filtered)
                } else if kind == "mounts" { deliver(event) }
            }
            if pending.count > 2_097_152 { closeChild(); deliver(["event": "disconnected"]); return }
        }
    }
    private func deliver(_ event: [String: Any]) {
        let kind = event["event"] as? String ?? ""
        let key = event["subscription"] as? String ?? kind
        if kind == "disconnected" { pendingEvents.removeAll() }
        var merged = event
        if ["delta", "heartbeat"].contains(kind), let previous = pendingEvents[key]?.1,
           previous["generation"] as? String == event["generation"] as? String,
           ["snapshot", "delta", "heartbeat"].contains(previous["event"] as? String ?? "") {
            var badges = previous["badges"] as? [String: String] ?? [:]
            var removed = Set(previous["removed"] as? [String] ?? [])
            for path in event["removed"] as? [String] ?? [] { badges.removeValue(forKey: path); removed.insert(path) }
            for (path, state) in event["badges"] as? [String: String] ?? [:] { badges[path] = state; removed.remove(path) }
            merged["badges"] = badges; merged["removed"] = Array(removed)
            merged["event"] = previous["event"] as? String == "snapshot" ? "snapshot" : (!badges.isEmpty || !removed.isEmpty ? "delta" : kind)
        }
        deliverySerial &+= 1
        pendingEvents[key] = (deliverySerial, merged)
        // One main-queue delivery can be outstanding. While a modal UI blocks
        // it, newer deltas coalesce into at most 64 bounded subscriptions.
        flushEvents()
    }

    private func flushEvents() {
        guard !delivering, !pendingEvents.isEmpty else { return }
        delivering = true
        let events = pendingEvents.values.sorted { $0.0 < $1.0 }.map { $0.1 }
        pendingEvents.removeAll()
        DispatchQueue.main.async {
            for event in events { self.receive(event) }
            self.queue.async { self.delivering = false; self.flushEvents() }
        }
    }
}
