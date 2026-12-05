import AppKit
import Darwin
import OSLog

// Loaded through Marta's documented Lua/Swift plugin API. The application
// bundle, signatures, view controllers, and drawing implementation stay intact.
struct MartaMount: Codable, Equatable {
    let mountID: UUID
    let root: String
    let readOnly: Bool
    let state: String
}

struct MartaSelection: Equatable {
    let mount: MartaMount
    let paths: [String]
    let generation: String
    var identity: String { mount.mountID.uuidString + "|" + generation }

    static func resolve(_ paths: [String], mounts: [MartaMount], generations: [UUID: String]) -> Self? {
        guard !paths.isEmpty, paths.count <= 256 else { return nil }
        var targets: [(MartaMount, String)] = []
        for path in paths {
            guard path.hasPrefix("/"), path.utf8.count <= 4096,
                  !path.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" || $0 == "\\" }),
                  URL(fileURLWithPath: path).standardizedFileURL.path == path else { return nil }
            let matches = mounts.filter { path == $0.root || path.hasPrefix($0.root + "/") }
            guard matches.count == 1, let mount = matches.first, mount.state == "mounted" else { return nil }
            let relative = path == mount.root ? "" : String(path.dropFirst(mount.root.count + 1))
            guard !relative.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
                  !relative.hasPrefix(".harborleaf-") else { return nil }
            targets.append((mount, relative))
        }
        guard let mount = targets.first?.0, targets.allSatisfy({ $0.0 == mount }),
              let generation = generations[mount.mountID] else { return nil }
        return Self(mount: mount, paths: Array(Set(targets.map(\.1))).sorted(), generation: generation)
    }

    var deletionPaths: [String] {
        paths.filter { child in !paths.contains { parent in child != parent && (parent.isEmpty || child.hasPrefix(parent + "/")) } }
    }
}

func martaMountGeneration(_ root: String) -> String? {
    let count = getfsstat(nil, 0, MNT_NOWAIT)
    guard count > 0, count < 4096 else { return nil }
    typealias MountStat = statfs
    var records = [MountStat](repeating: MountStat(), count: Int(count) + 8)
    let actual = records.withUnsafeMutableBufferPointer {
        getfsstat($0.baseAddress, Int32($0.count * MemoryLayout<MountStat>.stride), MNT_NOWAIT)
    }
    guard actual > 0, actual <= records.count else { return nil }
    for index in 0..<Int(actual) {
        var record = records[index]
        let path = withUnsafePointer(to: &record.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        if path == root { return "\(record.f_fsid.val.0):\(record.f_fsid.val.1)" }
    }
    return nil
}

enum MartaCLIError: LocalizedError {
    case rejected(String), uncertain
    var errorDescription: String? {
        switch self {
        case .rejected(let text): return text
        case .uncertain: return "操作结果尚未确认，请核对项目状态，不要重复删除。"
        }
    }
}

enum MartaCLI {
    static let executable = "/Applications/Harborleaf.app/Contents/MacOS/harborleafctl"

    static func statusBatches(_ paths: [String], mountID: UUID) throws -> [[String]] {
        let base = try JSONSerialization.data(withJSONObject: ["request": "status", "mountID": mountID.uuidString, "paths": []]).count
        var result: [[String]] = [], batch: [String] = []
        var bytes = base
        for path in paths {
            let encoded = try JSONSerialization.data(withJSONObject: path, options: .fragmentsAllowed).count
            if !batch.isEmpty && (batch.count == 256 || bytes + encoded + 1 > 65_536) {
                result.append(batch); batch = []; bytes = base
            }
            guard base + encoded <= 65_536 else { throw MartaCLIError.rejected("文件路径超过请求限制。") }
            bytes += encoded + (batch.isEmpty ? 0 : 1); batch.append(path)
        }
        if !batch.isEmpty { result.append(batch) }
        return result
    }

    static func call(_ request: [String: Any], timeoutSeconds: Double = 8, launchPath: String = executable) throws -> Any {
        let input = try JSONSerialization.data(withJSONObject: request)
        guard input.count <= 65_536 else { throw MartaCLIError.rejected("选择项目过多，请分批操作。") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = []
        // Regular, unlinked files avoid inherited-pipe EOF hangs and keep the
        // deadline independent of a child's pipe behaviour.
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        func privateHandle(_ name: String) throws -> FileHandle {
            let path = temporary.appendingPathComponent(name).path
            let descriptor = Darwin.open(path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard descriptor >= 0 else { throw MartaCLIError.rejected("无法建立本机命令通道。") }
            guard unlink(path) == 0 else { close(descriptor); throw MartaCLIError.uncertain }
            return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }
        let stdin = try privateHandle("input"), stdout = try privateHandle("output")
        defer { try? stdin.close(); try? stdout.close() }
        try stdin.write(contentsOf: input + Data([10])); try stdin.seek(toOffset: 0)
        process.standardInput = stdin; process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { throw MartaCLIError.rejected("无法启动 Harborleaf，请确认已安装并挂载连接。") }
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        while process.isRunning {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                process.terminate()
                let grace = ProcessInfo.processInfo.systemUptime + 0.25
                while process.isRunning && ProcessInfo.processInfo.systemUptime < grace { Thread.sleep(forTimeInterval: 0.01) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                throw MartaCLIError.uncertain
            }
            var metadata = stat()
            guard fstat(stdout.fileDescriptor, &metadata) == 0, metadata.st_size <= 8_388_608 else {
                kill(process.processIdentifier, SIGKILL); throw MartaCLIError.uncertain
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        try stdout.seek(toOffset: 0)
        let data = try stdout.read(upToCount: 8_388_609) ?? Data()
        guard data.count <= 8_388_608 else { throw MartaCLIError.uncertain }
        guard let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw MartaCLIError.uncertain }
        guard process.terminationStatus == 0, reply["ok"] as? Bool == true else {
            let error = reply["error"] as? [String: Any]
            if let code = error?["code"] as? String,
               ["invalidRequest", "invalidPath", "invalidSession", "collision", "readOnly", "needsNetwork", "busy", "forbidden", "rejected"].contains(code) {
                throw MartaCLIError.rejected(error?["message"] as? String ?? "Harborleaf 已拒绝操作。")
            }
            throw MartaCLIError.uncertain
        }
        return reply["result"] ?? NSNull()
    }

    static func mounts() throws -> [MartaMount] {
        let data = try JSONSerialization.data(withJSONObject: call(["request": "list"]))
        let mounts = try JSONDecoder().decode([MartaMount].self, from: data)
        let parent = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Harborleaf").path
        guard mounts.allSatisfy({ URL(fileURLWithPath: $0.root).deletingLastPathComponent().path == parent &&
                  URL(fileURLWithPath: $0.root).standardizedFileURL.path == $0.root }),
              Set(mounts.map(\.mountID)).count == mounts.count else { throw MartaCLIError.uncertain }
        return mounts
    }
}

private struct MountStatus {
    var badges: [String: String]
    var online: Bool
    var paused: Bool
    var queued: Int
    var conflicts: Int
}

private final class MartaBridge {
    static let shared = MartaBridge()
    private let worker = DispatchQueue(label: "com.sigurd.harborleaf.marta", qos: .utility)
    private let logger = Logger(subsystem: "com.sigurd.harborleaf.marta", category: "Plugin")
    private var mounts: [MartaMount] = []
    private var generations: [UUID: String] = [:]
    private var statuses: [UUID: MountStatus] = [:]
    private var refreshed = Date.distantPast
    private var refreshing = false
    private var discovered = Date.distantPast
    private var interests: [UUID: [String: Date]] = [:]
    private var busy = false
    private var message = ""
    private var timer: Timer?
    private var tick = 0
    private var lua: OpaquePointer?
    private var observer = CM_LUA_NOREF
    private var lifetimeID = UUID()
    private var nativeCallActive = false
    private var callbackActive = false

    func installLifetime(_ state: OpaquePointer) {
        let id = UUID(); lifetimeID = id
        let storage = lua_newuserdatauv(state, MemoryLayout<UnsafeMutableRawPointer?>.stride, 0)!
        storage.assumingMemoryBound(to: UnsafeMutableRawPointer?.self).initialize(to: Unmanaged.passRetained(MartaLuaLifetime(id)).toOpaque())
        lua_createtable(state, 0, 1)
        lua_pushcclosure(state, collectLifetime, 0); lua_setfield(state, -2, "__gc")
        lua_setmetatable(state, -2)
        lua_setfield(state, -2, "_lifetime")
    }

    func stopObserving(_ id: UUID) {
        guard id == lifetimeID else { return }
        timer?.invalidate(); timer = nil; lua = nil; observer = CM_LUA_NOREF
    }

    func withNativeCall<T>(_ work: () -> T) -> T {
        nativeCallActive = true; defer { nativeCallActive = false }
        return work()
    }

    func watch(_ state: OpaquePointer) {
        if let old = lua, observer != CM_LUA_NOREF { luaL_unref(old, CM_LUA_REGISTRYINDEX, observer) }
        // The callback can be registered from a coroutine. Always anchor it in
        // the VM's main state, whose lifetime is guarded by our __gc token.
        lua_rawgeti(state, CM_LUA_REGISTRYINDEX, lua_Integer(LUA_RIDX_MAINTHREAD))
        let main = lua_tothread(state, -1)!
        lua_settop(state, -2); lua_pushvalue(state, 1)
        if main != state { lua_xmove(state, main, 1) }
        observer = luaL_ref(main, CM_LUA_REGISTRYINDEX)
        lua = main
        if timer == nil {
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.tick += 1
                if self.tick % 4 == 0 { self.refresh() }
                self.notify()
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                self?.timer?.invalidate(); self?.lua = nil
            }
        }
        refresh()
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        let now = Date()
        interests = interests.mapValues { $0.filter { now.timeIntervalSince($0.value) < 1.5 } }.filter { !$0.value.isEmpty }
        let discover = now.timeIntervalSince(discovered) >= (interests.isEmpty ? 15 : 10)
        let cachedMounts = mounts
        let watched = interests.mapValues { Array($0.keys).sorted() }
        worker.async {
            let mounts = discover ? ((try? MartaCLI.mounts()) ?? []) : cachedMounts
            var generations: [UUID: String] = [:]
            var statuses: [UUID: MountStatus] = [:]
            for mount in mounts {
                guard let generation = martaMountGeneration(mount.root) else { continue }
                generations[mount.mountID] = generation
                guard let paths = watched[mount.mountID], !paths.isEmpty else { continue }
                do {
                    var latest: [String: Any]?
                    var badges: [String: String] = [:]
                    for batch in try MartaCLI.statusBatches(paths, mountID: mount.mountID) {
                        guard let status = try MartaCLI.call(["request": "status", "mountID": mount.mountID.uuidString, "paths": batch]) as? [String: Any] else { throw MartaCLIError.uncertain }
                        latest = status
                        badges.merge(status["badges"] as? [String: String] ?? [:]) { _, new in new }
                    }
                    guard let status = latest else { continue }
                    statuses[mount.mountID] = MountStatus(badges: badges,
                        online: status["online"] as? Bool ?? false, paused: status["paused"] as? Bool ?? false,
                        queued: status["queued"] as? Int ?? 0, conflicts: status["conflicts"] as? Int ?? 0)
                } catch { /* Clear stale status; keep operations fail-closed. */ }
            }
            DispatchQueue.main.async {
                self.mounts = mounts; self.generations = generations; self.statuses = statuses
                if discover { self.refreshed = Date(); self.discovered = Date() }
                self.refreshing = false; self.notify()
            }
        }
    }

    private func notify() {
        guard let lua, observer != CM_LUA_NOREF, !nativeCallActive, !callbackActive else { return }
        callbackActive = true; defer { callbackActive = false }
        let top = lua_gettop(lua)
        lua_rawgeti(lua, CM_LUA_REGISTRYINDEX, lua_Integer(observer))
        if lua_pcallk(lua, 0, 0, 0, 0, nil) != LUA_OK {
            logger.error("Marta status callback failed")
        }
        lua_settop(lua, top)
    }

    private func resolve(_ paths: [String]) -> MartaSelection? {
        guard Date().timeIntervalSince(refreshed) <= 30 else { return nil }
        return MartaSelection.resolve(paths, mounts: mounts, generations: generations)
    }

    static func stateLabel(_ state: String?) -> String {
        switch state {
        case "ready": return "✓ 已离线可用"
        case "online": return "☁ 仅在线"
        case "downloading": return "↓ 正在下载"
        case "pending": return "↻ 待同步"
        case "conflict": return "⚠ 同步冲突"
        case "error": return "× 同步错误"
        default: return "? 状态未就绪"
        }
    }

    func selection(_ paths: [String]) -> [String: Any] {
        guard let selection = resolve(paths) else { return ["valid": false, "busy": busy, "summary": "", "details": "", "count": 0] }
        for path in selection.paths { interests[selection.mount.mountID, default: [:]][path] = Date() }
        let status = statuses[selection.mount.mountID]
        let states = selection.paths.map { Self.stateLabel(status?.badges[$0]) }
        let counts = Dictionary(states.map { ($0, 1) }, uniquingKeysWith: +)
        let summary = counts.keys.sorted().map { "\($0)\(counts[$0]! > 1 ? " ×\(counts[$0]!)" : "")" }.joined(separator: " · ")
        let details = selection.paths.prefix(12).enumerated().map { index, path in
            "\(path.isEmpty ? selection.mount.root : path) — \(states[index])"
        }.joined(separator: "\n")
        let suffix = selection.paths.count > 12 ? "\n另有 \(selection.paths.count - 12) 个项目未在此列出。" : ""
        let connection = status.map { "\($0.online ? "服务器在线" : "服务器离线")\($0.paused ? " · 同步已暂停" : "") · 待同步 \($0.queued) · 冲突 \($0.conflicts)" } ?? "连接状态未就绪"
        return ["valid": true, "readOnly": selection.mount.readOnly, "rootSelected": selection.paths.contains(""),
                "busy": busy, "summary": "Harborleaf · \(summary)\(message.isEmpty ? "" : " · " + message)",
                "identity": selection.identity,
                "details": connection + "\n\n" + details + suffix + "\n\n使离线可用：固定并下载内容，文件夹递归包含新增内容。\n仅在线：取消所选项目的固定规则，不保证立即删除缓存。\n释放本地空间：清理可淘汰缓存，保护独立固定子项、未同步修改、冲突及使用中文件。\n永久删除：不放入废纸篓，离线删除将在联网后同步，无法撤销。",
                "count": selection.paths.count]
    }

    func perform(_ action: String, paths: [String], identity: String) -> Bool {
        guard ["pin", "unpin", "evict", "sync", "delete"].contains(action), !busy,
              let selection = resolve(paths), selection.identity == identity, !selection.mount.readOnly,
              action != "delete" || (!selection.mount.readOnly && !selection.paths.contains("")) else { return false }
        let started = Date()
        if action == "delete" {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "永久删除 \(selection.deletionPaths.count) 个项目？"
            alert.informativeText = "这些 Harborleaf 项目不会放入废纸篓，无法撤销。离线删除会在恢复联网后同步。\n\n" + selection.deletionPaths.prefix(12).joined(separator: "\n")
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "永久删除").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return false }
        }
        guard Date().timeIntervalSince(started) <= 30, resolve(paths) == selection else { return false }
        busy = true; message = "正在提交"; notify()
        worker.async {
            let actionPaths = action == "delete" ? selection.deletionPaths : selection.paths
            var accepted = 0
            var uncertainID: UUID?
            var failure: Error?
            do {
                let current = try MartaCLI.mounts()
                guard Date().timeIntervalSince(started) <= 30, current.contains(selection.mount),
                      martaMountGeneration(selection.mount.root) == selection.generation else {
                    throw MartaCLIError.rejected("连接已改变，请重新选择文件后操作。")
                }
                for path in actionPaths {
                    guard martaMountGeneration(selection.mount.root) == selection.generation else {
                        throw MartaCLIError.rejected("挂载已改变，剩余项目未提交，请重新选择。")
                    }
                    var request: [String: Any] = ["request": "action", "mountID": selection.mount.mountID.uuidString, "path": path, "action": action]
                    if action == "delete" {
                        let operationID = UUID(); uncertainID = operationID; request["operationID"] = operationID.uuidString
                        self.logger.notice("Permanent delete dispatched: \(operationID.uuidString, privacy: .public)")
                    }
                    _ = try MartaCLI.call(request, timeoutSeconds: 30)
                    accepted += 1; uncertainID = nil
                }
            } catch { failure = error }
            DispatchQueue.main.async {
                self.busy = false
                self.message = failure == nil ? "已提交 \(accepted) 项" : "操作未全部完成"
                if let failure {
                    let alert = NSAlert(); alert.messageText = "Harborleaf 操作未全部完成"
                    alert.informativeText = "已确认提交 \(accepted)/\(actionPaths.count) 项。\n" + failure.localizedDescription +
                        (uncertainID.map { "\n操作 ID：\($0.uuidString)\n核对前不要重复删除。" } ?? "")
                    alert.addButton(withTitle: "知道了"); alert.runModal()
                }
                self.refresh(); self.notify()
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { self.message = ""; self.notify() }
            }
        }
        return true
    }
}

private final class MartaLuaLifetime {
    let id: UUID
    init(_ id: UUID) { self.id = id }
    deinit { MartaBridge.shared.stopObserving(id) }
}

private let collectLifetime: lua_CFunction = { state in
    guard let state, let storage = lua_touserdata(state, 1) else { return 0 }
    let slot = storage.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
    if let raw = slot.pointee { slot.pointee = nil; Unmanaged<MartaLuaLifetime>.fromOpaque(raw).release() }
    return 0
}

private func string(_ state: OpaquePointer, _ index: Int32) -> String? {
    guard lua_type(state, index) == LUA_TSTRING else { return nil }
    var length = 0
    guard let pointer = lua_tolstring(state, index, &length), length <= 65_536 else { return nil }
    return String(bytes: UnsafeBufferPointer(start: UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self), count: length), encoding: .utf8)
}

private func paths(_ state: OpaquePointer, _ index: Int32) -> [String]? {
    guard lua_type(state, index) == LUA_TTABLE else { return nil }
    let count = lua_rawlen(state, index)
    guard count > 0, count <= 256 else { return nil }
    var result: [String] = []
    for item in 1...count {
        lua_rawgeti(state, index, lua_Integer(item))
        let value = string(state, -1); lua_settop(state, -2)
        guard let value else { return nil }; result.append(value)
    }
    return result
}

private let getSelection: lua_CFunction = { state in
    guard let state else { return 0 }
    let result = MartaBridge.shared.selection(paths(state, 1) ?? [])
    lua_createtable(state, 0, Int32(result.count))
    for (key, value) in result {
        if let boolean = value as? Bool { lua_pushboolean(state, boolean ? 1 : 0) }
        else if let integer = value as? Int { lua_pushinteger(state, lua_Integer(integer)) }
        else { lua_pushstring(state, value as? String ?? "") }
        lua_setfield(state, -2, key)
    }
    return 1
}

private let performAction: lua_CFunction = { state in
    guard let state else { return 0 }
    guard let action = string(state, 1), let values = paths(state, 2) else { lua_pushboolean(state, 0); return 1 }
    guard let identity = string(state, 4) else { lua_pushboolean(state, 0); return 1 }
    let accepted = MartaBridge.shared.withNativeCall { MartaBridge.shared.perform(action, paths: values, identity: identity) }
    lua_pushboolean(state, accepted ? 1 : 0)
    return 1
}

private let watch: lua_CFunction = { state in
    guard let state, lua_type(state, 1) == LUA_TFUNCTION else { return 0 }
    MartaBridge.shared.watch(state); return 0
}

private let refresh: lua_CFunction = { _ in MartaBridge.shared.refresh(); return 0 }

private let showAlert: lua_CFunction = { state in
    guard let state, let title = string(state, 1), let details = string(state, 2) else { return 0 }
    let warning = string(state, 3) == "warning"
    MartaBridge.shared.withNativeCall {
        let alert = NSAlert()
        alert.alertStyle = warning ? .warning : .informational
        alert.messageText = title
        alert.informativeText = details
        alert.addButton(withTitle: "关闭")
        alert.runModal()
    }
    return 0
}

@_cdecl("luaopen_libharborleaf")
public func luaopen_libharborleaf(_ state: OpaquePointer) -> CInt {
    let functions: [(String, lua_CFunction)] = [("selection", getSelection), ("perform", performAction), ("watch", watch), ("refresh", refresh), ("alert", showAlert)]
    lua_createtable(state, 0, Int32(functions.count))
    for (name, function) in functions { lua_pushcclosure(state, function, 0); lua_setfield(state, -2, name) }
    MartaBridge.shared.installLifetime(state)
    return 1
}
