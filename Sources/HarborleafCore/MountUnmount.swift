import Foundation

/// Detaches one volume. Only an interactive disconnect may request an authorized retry.
public enum MountUnmount {
    public typealias CommandRunner = (URL, [String], TimeInterval) async throws -> ProcessOutput
    public typealias ConfirmAdministratorRetry = @Sendable (_ reason: String) async -> Bool

    private static let diskutil = URL(fileURLWithPath: "/usr/sbin/diskutil")
    private static let lsof = URL(fileURLWithPath: "/usr/sbin/lsof")
    private static let diskutilTimeout: TimeInterval = 15
    private static let diagnosticTimeout: TimeInterval = 3
    private static let maximumProcesses = 8
    private static let maximumMessageLength = 900
    private static var volumeChanged: HarborleafError { .pending(L("这个位置的挂载已经改变，请重新查看连接后再试。")) }

    /// `isMounted` is checked both before and after diskutil so retries are
    /// idempotent, including a non-zero diskutil exit after a successful detach.
    public static func unmount(
        mountPath: String,
        isMounted: () -> Bool,
        runner: CommandRunner? = nil
    ) async throws {
        try await unmount(mountPath: mountPath, isMounted: isMounted, ownedDevice: { nil },
                          confirmAdministratorRetry: nil, runner: runner)
    }

    static func unmount(
        mountPath: String, isMounted: () -> Bool, ownedDevice: () -> UInt32?,
        confirmAdministratorRetry: ConfirmAdministratorRetry?, runner: CommandRunner? = nil
    ) async throws {
        try Task.checkCancellation()
        guard isMounted() else { return }
        let originalDevice = confirmAdministratorRetry == nil ? nil : ownedDevice()
        if confirmAdministratorRetry != nil, originalDevice == nil {
            guard isMounted() else { return }
            throw volumeChanged
        }
        let run = runner ?? { executable, arguments, timeout in
            try await ProcessRunner.run(executable: executable, arguments: arguments, environment: [:],
                                        timeout: timeout, isolatedEnvironment: true, currentDirectory: URL(fileURLWithPath: "/"))
        }

        let reason: String
        do {
            let result = try await run(diskutil, ["unmount", mountPath], diskutilTimeout)
            reason = result.status == 0 ? L("系统仍显示文件夹已挂载。") : safeReason(result.error.isEmpty ? result.output : result.error)
        } catch is CancellationError { throw CancellationError() }
        catch {
            reason = safeReason(error.localizedDescription)
        }
        try Task.checkCancellation()
        guard isMounted() else { return }
        let occupants = try await diagnose(mountPath: mountPath, runner: run)
        guard isMounted() else { return }
        guard let confirmAdministratorRetry else {
            if let occupants, !occupants.isEmpty { throw occupancyError(occupants) }
            let note = occupants == nil ? L("没能查出是哪个应用在使用它。") : L("没有发现正在使用它的应用。")
            throw HarborleafError.pending(L("没有断开，已下载的文件和没上传的修改都还在。原因：\(reason)。\(note)请关闭里面打开的文件后再试。"))
        }
        guard let originalDevice, ownedDevice() == originalDevice else { throw volumeChanged }
        let approved = await confirmAdministratorRetry(confirmationReason(occupants, reason: reason))
        try Task.checkCancellation()
        guard isMounted() else { return }
        guard ownedDevice() == originalDevice else { throw volumeChanged }
        guard approved else { throw CancellationError() }
        try await authorizedUnmount(mountPath: mountPath, device: originalDevice,
                                    isMounted: isMounted, ownedDevice: ownedDevice, runner: run)
    }

    private static func confirmationReason(_ occupants: [ProcessOccupant]?, reason: String) -> String {
        guard let occupants, !occupants.isEmpty else { return L("macOS 没能卸载这个文件夹。\(reason)") }
        let groups = Dictionary(grouping: occupants.prefix(maximumProcesses), by: \.command)
        let names = groups.sorted { $0.key < $1.key }.map { command, processes in
            let pids = processes.map { String($0.pid) }.joined(separator: "、")
            return "\(command)（PID \(pids)）"
        }
        let suffix = occupants.count > maximumProcesses ? L("等应用") : ""
        let hint = occupants.contains(where: \.hasWorkingDirectory) ? L("如果终端停在里面，可以先用 cd ~ 离开。") : ""
        return names.joined(separator: "、") + suffix + L("正在使用这个文件夹。") + hint
    }

    private static func authorizedUnmount(
        mountPath: String, device: UInt32, isMounted: () -> Bool, ownedDevice: () -> UInt32?, runner: CommandRunner
    ) async throws {
        let result: ProcessOutput
        do {
            result = try await runner(URL(fileURLWithPath: "/usr/bin/osascript"),
                                      ["-e", administratorScript, mountPath, String(device), L("允许 Harborleaf 强制断开这个文件夹？")], 180)
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            guard isMounted() else { return }
            throw HarborleafError.pending(L("管理员重试没有完成。\(safeReason(error.localizedDescription))"))
        }
        guard isMounted() else { return }
        try Task.checkCancellation()
        guard ownedDevice() == device else { throw volumeChanged }
        switch (result.status, result.output.trimmingCharacters(in: .whitespacesAndNewlines)) {
        case (0, "cancelled"): throw CancellationError()
        case (0, "changed"): throw volumeChanged
        case (0, "denied"): throw HarborleafError.pending(L("macOS 没有授予管理员权限，文件夹仍然连接。"))
        case (0, _): throw HarborleafError.pending(L("管理员重试后，文件夹仍然连接。请保存并关闭里面打开的文件后再试。"))
        default: throw HarborleafError.pending(L("管理员重试没有完成。\(safeReason(result.error))"))
        }
    }

    // Both arguments are data. Check the device again after the system authorization
    // dialog, from inside the target directory, before invoking the system NFS unmount.
    static let administratorScript = #"""
    on run argv
        set target to quoted form of (item 1 of argv)
        set deviceID to quoted form of (item 2 of argv)
        set operation to "cd -P " & target & " && [ \"$(/usr/bin/stat -f %Ud .)\" = " & deviceID & " ] || exit 72; exec /sbin/umount -f -t nfs \"$PWD\""
        set promptText to (item 3 of argv) & return & (item 1 of argv)
        try
            do shell script operation with prompt promptText with administrator privileges
            return "unmounted"
        on error details number code
            if code is -128 or code is -60006 then return "cancelled"
            if code is -60005 then return "denied"
            if code is 72 then return "changed"
            error details number code
        end try
    end run
    """#

    static func attach(
        mountPath: String,
        port: UInt16,
        source: String,
        isMounted: () -> Bool
    ) async throws {
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/sbin/mount"), arguments: [
            "-t", "nfs", "-o", "port=\(port),mountport=\(port),tcp,nolocks,noatime,nobrowse,vers=3", source, mountPath
        ])
        guard result.status == 0, isMounted() else {
            throw HarborleafError.engine(L("没能让文件夹出现在 Finder 里。\(safeReason(result.error.isEmpty ? result.output : result.error))"))
        }
    }

    public static func checkOccupancy(mountPath: String, runner: CommandRunner? = nil) async throws {
        let run = runner ?? { executable, arguments, timeout in
            try await ProcessRunner.run(executable: executable, arguments: arguments, timeout: timeout)
        }
        let occupants = try await diagnose(mountPath: mountPath, runner: run)
        if let occupants, !occupants.isEmpty { throw occupancyError(occupants) }
    }

    private static func diagnose(mountPath: String, runner: CommandRunner) async throws -> [ProcessOccupant]? {
        do {
            let result = try await runner(lsof, ["-nP", "-Fpcf", "+f", "--", mountPath], diagnosticTimeout)
            try Task.checkCancellation()
            return result.status == 0 ? parseOccupants(String(result.output.prefix(64 * 1024))) : nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private static func occupancyError(_ occupants: [ProcessOccupant]) -> HarborleafError {
        let descriptions = occupants.prefix(maximumProcesses).map { item in
            "\(item.command) (PID \(item.pid)\(item.hasWorkingDirectory ? L("，它的当前文件夹在这里面") : ""))"
        }.joined(separator: "、")
        let omitted = occupants.count > maximumProcesses ? L("，还有其他应用没有列出") : ""
        return .pending(truncate(
            L("还有应用正在使用这个文件夹，所以没有断开：\(descriptions)\(omitted)。请保存并关闭里面打开的文件；如果“终端”正停在这个文件夹里，先输入 cd ~ 离开，然后再试。已下载的文件和没上传的修改都还在。"),
            to: maximumMessageLength
        ))
    }

    struct ProcessOccupant: Equatable {
        let pid: Int32
        let command: String
        var hasWorkingDirectory: Bool
    }

    /// Parses only `p`, `c`, and `f` fields. In particular, lsof's `n` path
    /// records are never retained or included in errors.
    static func parseOccupants(_ output: String) -> [ProcessOccupant] {
        var entries: [Int32: ProcessOccupant] = [:]
        var currentPID: Int32?
        var currentCommand = ""

        func commit() {
            guard let pid = currentPID, !currentCommand.isEmpty else { return }
            if entries[pid] == nil, entries.count < maximumProcesses + 1 {
                entries[pid] = ProcessOccupant(pid: pid, command: safeCommand(currentCommand), hasWorkingDirectory: false)
            }
        }

        for line in output.split(whereSeparator: \.isNewline) {
            guard line.count >= 2 else { continue }
            let field = line.first!
            let rawValue = String(line.dropFirst())
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            switch field {
            case "p":
                commit()
                currentPID = strictPID(rawValue)
                currentCommand = ""
            case "c":
                if currentPID != nil, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    currentCommand = value
                }
            case "f":
                if value == "cwd", let pid = currentPID, !currentCommand.isEmpty {
                    if entries[pid] == nil, entries.count < maximumProcesses + 1 {
                        entries[pid] = ProcessOccupant(pid: pid, command: safeCommand(currentCommand), hasWorkingDirectory: true)
                    } else if entries[pid] != nil {
                        entries[pid]?.hasWorkingDirectory = true
                    }
                }
            default:
                // Deliberately ignore names, device IDs, and all other fields.
                continue
            }
        }
        commit()
        return entries.values.sorted { $0.pid < $1.pid }
    }

    private static func strictPID(_ value: String) -> Int32? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let pid = Int32(value), pid > 0 else { return nil }
        return pid
    }

    private static func safeCommand(_ value: String) -> String {
        let printable = value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let result = String(String.UnicodeScalarView(printable).prefix(48)).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? "unknown" : result
    }

    /// Keep the useful leading failure text but discard any path-bearing tail.
    private static func safeReason(_ text: String) -> String {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return L("diskutil 执行失败。") }
        let pathStart = trimmed.firstIndex(of: "/")
        let redacted = pathStart.map { String(trimmed[..<$0]) + L("<路径已隐藏>") } ?? trimmed
        return truncate(redacted, to: 180)
    }

    private static func truncate(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(max(0, limit - 1))) + "…"
    }
}
