import Foundation
import Darwin

/// The persistent CLI is read-only. Each bounded subscription owns one HTTP
/// stream, and replacing it cancels the old stream before publishing new data.
public struct IntegrationWatchCommand: Decodable, Sendable {
    public let request: String
    public let subscription: String?
    public let mountID: UUID?
    public let paths: [String]?

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 65_536,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["request", "subscription", "mountID", "paths"]) else {
            throw FileIntegrationError.invalidRequest
        }
        let value = try JSONDecoder().decode(Self.self, from: data)
        switch value.request {
        case "watch", "unwatch":
            guard let id = value.subscription, !id.isEmpty, id.utf8.count <= 80,
                  id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 95].contains($0) }) else {
                throw FileIntegrationError.invalidRequest
            }
            if value.request == "watch" {
                guard value.mountID != nil, let paths = value.paths, !paths.isEmpty, paths.count <= 256,
                      Set(paths).count == paths.count else { throw FileIntegrationError.invalidRequest }
                for path in paths { try FilePathSafety.validate(path) }
            } else if value.mountID != nil || value.paths != nil { throw FileIntegrationError.invalidRequest }
        case "refresh", "close":
            guard value.subscription == nil, value.mountID == nil, value.paths == nil else { throw FileIntegrationError.invalidRequest }
        default: throw FileIntegrationError.invalidRequest
        }
        return value
    }
}

/// Bounded before a newline is encountered, including split UTF-8 sequences.
public struct IntegrationWatchLines: Sendable {
    private var pending = Data()
    public let limit: Int
    public init(limit: Int = 65_536) { self.limit = limit }
    public mutating func append(_ chunk: Data) throws -> [Data] {
        var lines: [Data] = []
        for byte in chunk {
            if let line = try append(byte: byte) { lines.append(line) }
        }
        return lines
    }
    public mutating func append(byte: UInt8) throws -> Data? {
        if byte == 10 {
            guard !pending.isEmpty else { throw FileIntegrationError.invalidRequest }
            let line = pending; pending = Data()
            return line
        }
        guard pending.count < limit else { throw FileIntegrationError.invalidRequest }
        pending.append(byte)
        return nil
    }
    public var hasPartialLine: Bool { !pending.isEmpty }
}

public struct IntegrationWatchMount: Codable, Equatable, Sendable {
    public let mountID: UUID
    public let root: String
    public let readOnly: Bool
    public let state: String
    public let generation: String
    public init(mountID: UUID, root: String, readOnly: Bool, generation: String) {
        self.mountID = mountID; self.root = root; self.readOnly = readOnly
        self.state = "mounted"; self.generation = generation
    }
}

public struct IntegrationWatchFlags: Codable, Equatable, Sendable {
    public let online: Bool
    public let paused: Bool
    public let initialized: Bool
    public let identityBlocked: Bool
    public let outOfSpace: Bool
    public let queued: Int
    public let uploading: Int
    public let errors: Int
    public let conflicts: Int
}

/// Only these explicit fields can cross the CLI boundary. In particular, no
/// raw service diagnostic, token, session record, server, or transfer is echoed.
public struct IntegrationWatchFrame: Sendable {
    public let mount: IntegrationWatchMount
    public let revision: UInt64
    public let reset: Bool
    public let heartbeat: Bool
    public let badges: [String: String]
    public let removed: [String]
    public let flags: IntegrationWatchFlags
}

public protocol IntegrationWatchProviding: Sendable {
    func mounts() async throws -> [IntegrationWatchMount]
    func frames(mountID: UUID, paths: [String]) async throws -> AsyncThrowingStream<IntegrationWatchFrame, Error>
}

private struct ServiceWatchFrame: Decodable {
    let version: Int
    let pid: Int32
    let volumeID: UUID
    let revision: UInt64
    let reset: Bool
    let heartbeat: Bool?
    let badges: [String: String]?
    let removed: [String]?
    let online: Bool
    let paused: Bool
    let initialized: Bool
    let identityBlocked: Bool
    let outOfSpace: Bool
    let queued: Int
    let uploading: Int
    let errors: Int
    let conflicts: Int

    func checked(mount: IntegrationWatchMount, pid expectedPID: Int32, paths: Set<String>) throws -> IntegrationWatchFrame {
        guard version == 2, pid == expectedPID, volumeID == mount.mountID,
              queued >= 0, uploading >= 0, errors >= 0, conflicts >= 0,
              (badges?.count ?? 0) <= 256, (removed?.count ?? 0) <= 256,
              (badges ?? [:]).allSatisfy({ paths.contains($0.key) && LocalIntegrationWatchProvider.states.contains($0.value) }),
              (removed ?? []).allSatisfy({ paths.contains($0) }),
              Set(removed ?? []).isDisjoint(with: Set((badges ?? [:]).keys)) else { throw FileIntegrationError.invalidResponse }
        return .init(mount: mount, revision: revision, reset: reset, heartbeat: heartbeat ?? false,
            badges: badges ?? [:], removed: removed ?? [], flags: .init(online: online, paused: paused,
                initialized: initialized, identityBlocked: identityBlocked, outOfSpace: outOfSpace,
                queued: queued, uploading: uploading, errors: errors, conflicts: conflicts))
    }
}

public struct LocalIntegrationWatchProvider: IntegrationWatchProviding {
    static let states: Set<String> = ["online", "ready", "downloading", "pending", "conflict", "error"]
    let paths: AppPaths
    public init(paths: AppPaths = AppPaths()) { self.paths = paths }

    /// Kernel-only mount discovery: never stat or enumerate an NFS directory.
    static func generation(_ root: String) -> String? {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0, count < 4096 else { return nil }
        typealias MountStat = statfs
        var entries = [MountStat](repeating: MountStat(), count: Int(count) + 8)
        let actual = entries.withUnsafeMutableBufferPointer {
            getfsstat($0.baseAddress, Int32($0.count * MemoryLayout<MountStat>.stride), MNT_NOWAIT)
        }
        guard actual > 0, actual <= entries.count else { return nil }
        for index in 0..<Int(actual) {
            var entry = entries[index]
            let path = withUnsafePointer(to: &entry.f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
            let type = withUnsafePointer(to: &entry.f_fstypename) { $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) } }
            if path == root && type == "nfs" { return "\(entry.f_fsid.val.0):\(entry.f_fsid.val.1)" }
        }
        return nil
    }

    private func verified(_ id: UUID) throws -> (OfflineEngineSession, IntegrationWatchMount) {
        // FileSessionReader authorizes default or profile-approved custom roots;
        // PID ownership, NFS source and kernel generation remain mandatory here.
        let record = try FileSessionReader(paths: paths).read(id)
        var info = proc_bsdinfo()
        guard record.owned, record.everMounted,
              proc_pidinfo(record.pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size,
              info.pbi_uid == getuid(), LegacyMountEngine.mounted(record.mountPath, exportName: record.exportName),
              let generation = Self.generation(record.mountPath) else { throw FileIntegrationError.unavailable }
        return (record, .init(mountID: id, root: record.mountPath, readOnly: record.readOnly, generation: generation))
    }

    public func mounts() async throws -> [IntegrationWatchMount] {
        let ids = try FileSessionReader(paths: paths).ids()
        guard ids.count <= 256 else { throw FileIntegrationError.invalidResponse }
        return ids.compactMap { try? verified($0).1 }
    }

    public func frames(mountID: UUID, paths: [String]) async throws -> AsyncThrowingStream<IntegrationWatchFrame, Error> {
        guard !paths.isEmpty, paths.count <= 256, Set(paths).count == paths.count else { throw FileIntegrationError.invalidRequest }
        for path in paths { try FilePathSafety.validate(path) }
        let (record, mount) = try verified(mountID)
        let body = try JSONEncoder().encode(WatchBody(paths: paths))
        guard body.count <= 65_536 else { throw FileIntegrationError.invalidRequest }
        // Reuse the existing token validator without issuing a status request.
        var request = try record.control.request("status")
        request.url = URL(string: "http://127.0.0.1:\(record.controlPort)/v1/watch")!
        request.httpMethod = "POST"; request.httpBody = body
        request.timeoutInterval = 35
        let allowed = Set(paths)
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(32)) { continuation in
            let task = Task {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.connectionProxyDictionary = [:]
                configuration.httpShouldSetCookies = false; configuration.urlCache = nil
                configuration.timeoutIntervalForRequest = 35; configuration.timeoutIntervalForResource = 86_400
                let session = URLSession(configuration: configuration, delegate: WatchRedirectDelegate(), delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                          http.url?.host == "127.0.0.1", http.url?.port == Int(record.controlPort) else { throw FileIntegrationError.unavailable }
                    var lines = IntegrationWatchLines(limit: 1_048_576)
                    var first = true, revision: UInt64 = 0
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        if let line = try lines.append(byte: byte) {
                            guard record.owned, Self.generation(mount.root) == mount.generation else { throw FileIntegrationError.invalidSession }
                            let service = try JSONDecoder().decode(ServiceWatchFrame.self, from: line)
                            guard (!first || service.reset), first || service.revision >= revision else { throw FileIntegrationError.invalidResponse }
                            let frame = try service.checked(mount: mount, pid: record.pid, paths: allowed)
                            first = false; revision = service.revision
                            // Dropping a delta would silently preserve stale badges.
                            if case .dropped = continuation.yield(frame) { throw FileIntegrationError.invalidResponse }
                        }
                    }
                    throw FileIntegrationError.unavailable
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    private struct WatchBody: Encodable { let paths: [String] }
    private final class WatchRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    /// Also used by transport contract tests, with no live sessions or network.
    static func decodeFrame(_ data: Data, mount: IntegrationWatchMount, pid: Int32, paths: Set<String>) throws -> IntegrationWatchFrame {
        try JSONDecoder().decode(ServiceWatchFrame.self, from: data).checked(mount: mount, pid: pid, paths: paths)
    }
}

/// One coordinator per CLI, across all mounts and batches. The CLI stdout is
/// versioned NDJSON. Invalid input produces a fixed error, never echoed input.
public actor IntegrationWatch {
    private struct Subscription {
        let token: UUID
        let mountID: UUID
        let paths: Set<String>
        let task: Task<Void, Never>
        var badges: [String: String] = [:]
        var generation: String?
        var revision: UInt64?
    }
    private let provider: any IntegrationWatchProviding
    private let output: @Sendable (Data) -> Void
    private var subscriptions: [String: Subscription] = [:]
    private var discovering = false
    public init(provider: any IntegrationWatchProviding = LocalIntegrationWatchProvider(), output: @escaping @Sendable (Data) -> Void) {
        self.provider = provider; self.output = output
    }

    private func emit(_ value: [String: Any]) {
        var object = value; object["version"] = 1
        if let data = try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys), data.count <= 2_097_152 { output(data + Data([10])) }
    }

    @discardableResult public func handle(_ data: Data) async -> Bool {
        do {
            let command = try IntegrationWatchCommand.decode(data)
            switch command.request {
            case "close": shutdown(); return false
            case "refresh": await refresh()
            case "unwatch": subscriptions.removeValue(forKey: command.subscription!)?.task.cancel()
            case "watch":
                let key = command.subscription!, id = command.mountID!, paths = command.paths!
                let old = subscriptions[key]
                if old?.mountID == id && old?.paths == Set(paths) { return true }
                guard subscriptions.count < 64 || old != nil,
                      subscriptions.values.reduce(0, { $0 + $1.paths.count }) - (old?.paths.count ?? 0) + paths.count <= 4096 else { throw FileIntegrationError.invalidRequest }
                old?.task.cancel()
                let token = UUID(), provider = self.provider
                let task = Task { [weak self] in
                    var failures = 0
                    while !Task.isCancelled {
                        do {
                            let frames = try await provider.frames(mountID: id, paths: paths)
                            for try await frame in frames {
                                try Task.checkCancellation()
                                guard try await self?.accept(frame, subscription: key, token: token) == true else { return }
                                failures = 0
                            }
                        } catch { }
                        guard !Task.isCancelled else { return }
                        await self?.unavailable(subscription: key, token: token)
                        failures += 1
                        try? await Task.sleep(nanoseconds: UInt64(min(15, failures * 3)) * 1_000_000_000)
                    }
                }
                subscriptions[key] = .init(token: token, mountID: id, paths: Set(paths), task: task)
            default: break
            }
        } catch { emit(["event": "error", "code": "invalidRequest"]) }
        return true
    }

    private func accept(_ frame: IntegrationWatchFrame, subscription key: String, token: UUID) throws -> Bool {
        guard var value = subscriptions[key], value.token == token else { return false }
        guard frame.mount.mountID == value.mountID,
              frame.badges.allSatisfy({ value.paths.contains($0.key) && LocalIntegrationWatchProvider.states.contains($0.value) }),
              frame.removed.allSatisfy({ value.paths.contains($0) }),
              (value.generation == frame.mount.generation && value.revision != nil) || frame.reset,
              value.revision == nil || frame.revision >= value.revision! || frame.reset else {
            throw FileIntegrationError.invalidResponse
        }
        let old = value.badges
        if frame.reset { value.badges = frame.badges }
        else {
            for path in frame.removed { value.badges.removeValue(forKey: path) }
            value.badges.merge(frame.badges) { _, new in new }
        }
        value.generation = frame.mount.generation; value.revision = frame.revision
        subscriptions[key] = value
        let changed = frame.reset ? value.badges : value.badges.filter { old[$0.key] != $0.value }
        let removed = old.keys.filter { value.badges[$0] == nil }.sorted()
        let flags = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(frame.flags))) ?? [:]
        emit(["event": frame.reset ? "snapshot" : (frame.heartbeat && changed.isEmpty && removed.isEmpty ? "heartbeat" : "delta"),
              "subscription": key, "mountID": frame.mount.mountID.uuidString, "generation": frame.mount.generation,
              "revision": frame.revision, "badges": changed, "removed": removed, "status": flags])
        return true
    }

    private func unavailable(subscription key: String, token: UUID) {
        guard var value = subscriptions[key], value.token == token else { return }
        value.badges = [:]; value.generation = nil; value.revision = nil; subscriptions[key] = value
        emit(["event": "unavailable", "subscription": key, "mountID": value.mountID.uuidString])
    }

    public func refresh() async {
        guard !discovering else { return }
        discovering = true
        defer { discovering = false }
        do {
            let mounts = try await provider.mounts()
            let data = try JSONEncoder().encode(mounts)
            emit(["event": "mounts", "mounts": try JSONSerialization.jsonObject(with: data)])
        } catch { emit(["event": "mounts", "mounts": []]) }
    }

    public func shutdown() {
        for value in subscriptions.values { value.task.cancel() }
        subscriptions.removeAll()
    }
}
