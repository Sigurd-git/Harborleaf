import Foundation

/// Performs an ordinary macOS volume unmount and reports bounded, privacy-safe
/// process diagnostics if the mount remains attached.
public enum MountUnmount {
    public typealias CommandRunner = (URL, [String], TimeInterval) async throws -> ProcessOutput

    private static let diskutil = URL(fileURLWithPath: "/usr/sbin/diskutil")
    private static let lsof = URL(fileURLWithPath: "/usr/sbin/lsof")
    private static let diskutilTimeout: TimeInterval = 15
    private static let diagnosticTimeout: TimeInterval = 3
    private static let maximumProcesses = 8
    private static let maximumMessageLength = 900

    /// `isMounted` is checked both before and after diskutil so retries are
    /// idempotent, including a non-zero diskutil exit after a successful detach.
    public static func unmount(
        mountPath: String,
        isMounted: () -> Bool,
        runner: CommandRunner? = nil
    ) async throws {
        guard !Task.isCancelled else { throw CancellationError() }
        guard isMounted() else { return }

        let run = runner ?? { executable, arguments, timeout in
            try await ProcessRunner.run(executable: executable, arguments: arguments, timeout: timeout)
        }

        let unmountResult: ProcessOutput
        do {
            unmountResult = try await run(diskutil, ["unmount", mountPath], diskutilTimeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            guard isMounted() else { return }
            try await reportUnmountFailure(
                reason: safeReason(error.localizedDescription), mountPath: mountPath,
                isMounted: isMounted, runner: run
            )
            return
        }
        try Task.checkCancellation()

        guard unmountResult.status == 0, !isMounted() else {
            if !isMounted() { return }
            let reason = safeReason(unmountResult.error.isEmpty ? unmountResult.output : unmountResult.error)
            try await reportUnmountFailure(
                reason: reason.isEmpty ? "系统没能断开这个文件夹。" : reason,
                mountPath: mountPath, isMounted: isMounted, runner: run
            )
            return
        }
    }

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
            throw CloudMountError.engine("没能让文件夹出现在 Finder 里。\(safeReason(result.error.isEmpty ? result.output : result.error))")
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

    private static func occupancyError(_ occupants: [ProcessOccupant]) -> CloudMountError {
        let descriptions = occupants.prefix(maximumProcesses).map { item in
            "\(item.command) (PID \(item.pid)\(item.hasWorkingDirectory ? "，它的当前文件夹在这里面" : ""))"
        }.joined(separator: "、")
        let omitted = occupants.count > maximumProcesses ? "，还有其他应用没有列出" : ""
        return .pending(truncate(
            "还有应用正在使用这个文件夹，所以没有断开：\(descriptions)\(omitted)。请保存并关闭里面打开的文件；如果“终端”正停在这个文件夹里，先输入 cd ~ 离开，然后再试。已下载的文件和没上传的修改都还在。",
            to: maximumMessageLength
        ))
    }

    private static func reportUnmountFailure(
        reason: String,
        mountPath: String,
        isMounted: () -> Bool,
        runner: CommandRunner
    ) async throws {
        try Task.checkCancellation()
        let diagnostic = try await diagnose(mountPath: mountPath, runner: runner)
        guard isMounted() else { return }
        if let diagnostic, !diagnostic.isEmpty { throw occupancyError(diagnostic) }

        let diagnosticNote = diagnostic == nil ? "没能查出是哪个应用在使用它。" : "没有发现正在使用它的应用。"
        throw CloudMountError.pending(truncate(
            "没有断开，已下载的文件和没上传的修改都还在。原因：\(reason)。\(diagnosticNote)请关闭里面打开的文件后再试。",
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
        guard !trimmed.isEmpty else { return "diskutil 执行失败。" }
        let pathStart = trimmed.firstIndex(of: "/")
        let redacted = pathStart.map { String(trimmed[..<$0]) + "<路径已隐藏>" } ?? trimmed
        return truncate(redacted, to: 180)
    }

    private static func truncate(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(max(0, limit - 1))) + "…"
    }
}
