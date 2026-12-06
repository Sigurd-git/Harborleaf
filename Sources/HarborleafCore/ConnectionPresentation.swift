import Foundation

/// The inputs to the status card and related notices, independent of SwiftUI.
package enum ConnectionPresentation {
    package enum Step: String {
        case reading, working, failed, connect, paused, saveFailed, conflicts, space, stuck, syncPaused, offline, uploading, ready
    }

    package enum Tone: String { case secondary, accent, orange, red }
    package enum Action: String { case open, connect, pause, resume, recover, help, makeRoom }

    package struct Button {
        package let label: String
        package let action: Action
    }

    package struct Card {
        package let symbol: String
        package let tone: Tone
        package let title: String
        package let detail: String
        package let button: Button?
    }

    package struct ConnectivityNotice {
        package let text: String
        package let symbol: String
        package let tone: Tone
    }

    package static func step(_ snapshot: MountSnapshot?, busy: Bool) -> Step {
        guard let snapshot else { return .reading }
        if busy || [.connecting, .recovering, .draining].contains(snapshot.phase) { return .working }
        if snapshot.phase == .failed { return .failed }
        if snapshot.phase != .mounted { return .connect }
        if snapshot.identityBlocked { return .paused }
        if snapshot.lastSaveFailedAt != nil { return .saveFailed }
        if snapshot.conflicts > 0 { return .conflicts }
        if snapshot.outOfSpace { return .space }
        if snapshot.actionableTransfers > 0 { return .stuck }
        guard snapshot.engineVersion >= 2 else { return .ready }
        if snapshot.paused { return .syncPaused }
        if !snapshot.online { return .offline }
        if snapshot.queued + snapshot.uploading + (snapshot.retrying ?? 0) + (snapshot.verifying ?? 0) > 0 { return .uploading }
        return .ready
    }

    package static func card(_ step: Step, snapshot: MountSnapshot?, readOnly: Bool, mountFolderName: String,
                             busyLabel: String?, canConnect: Bool, reconnection: Bool,
                             localize L: HarborleafLocalizer, bytes: (Int64) -> String) -> Card {
        switch step {
        case .reading:
            return Card(symbol: "hourglass", tone: .secondary, title: L("正在读取状态…"), detail: "", button: nil)
        case .working:
            return Card(symbol: "hourglass", tone: .orange, title: busyLabel ?? L("正在处理…"), detail: L("请稍等。"), button: nil)
        case .failed:
            let message = snapshot?.message ?? ""
            return Card(symbol: "exclamationmark.triangle.fill", tone: .red, title: L("没有连上"),
                              detail: message.isEmpty ? L("请点“重新连接”再试一次；还是不行的话，点下面的“查看帮助”。") : message,
                              button: canConnect ? Button(label: L("重新连接"), action: .connect) : nil)
        case .connect:
            let again = reconnection
            return Card(symbol: "link", tone: .secondary, title: L("还没有连接"),
                              detail: again ? L("点“重新连接”，继续使用已下载的文件，并上传还没传完的修改。") : L("点“连接”后，服务器上的文件会出现在 Finder 里。"),
                              button: canConnect ? Button(label: again ? L("重新连接") : L("连接"), action: .connect) : nil)
        case .paused:
            return Card(symbol: "pause.fill", tone: .orange, title: L("同步暂停了"),
                              detail: identityDescription(localize: L),
                              button: Button(label: L("查看怎么恢复"), action: .recover))
        case .saveFailed:
            let name = snapshot?.lastSaveFailurePath.map { "「\($0)」" } ?? L("有个文件")
            let reason = snapshot?.lastSaveFailureCode == "local_space"
                ? L("没有存上，因为这台 Mac 的空间不够。请先腾出空间，或在编辑它的应用里另存到别处。")
                : L("没有存上。如果它还开着，请先在编辑它的应用里另存到这台 Mac 的普通文件夹。")
            return Card(symbol: "exclamationmark.octagon.fill", tone: .red, title: L("最近一次保存没有完成"),
                              detail: name + reason, button: Button(label: L("查看帮助"), action: .help))
        case .conflicts:
            return Card(symbol: "arrow.triangle.branch", tone: .orange, title: L("\(snapshot?.conflicts ?? 0) 个文件等你选择"),
                              detail: L("它们在服务器上和这台 Mac 上都被改过。两个版本都还在，选一下留哪个就行。"), button: Button(label: L("去选择"), action: .recover))
        case .space:
            let shortfall = snapshot?.spaceShortfallBytes.flatMap { $0 > 0 ? L("请再腾出至少 \(bytes($0))。") : nil } ?? ""
            return Card(symbol: "internaldrive.fill", tone: .orange, title: L("这台 Mac 的空间不够了"),
                              detail: L("新的下载已暂停。") + shortfall, button: Button(label: L("腾出空间…"), action: .makeRoom))
        case .stuck:
            return Card(symbol: "exclamationmark.triangle.fill", tone: .orange, title: L("\(snapshot?.actionableTransfers ?? 0) 个文件没有传完"),
                              detail: L("原因写在下面“正在传输的文件”里。"), button: Button(label: L("查看帮助"), action: .help))
        case .syncPaused:
            return Card(symbol: "pause.fill", tone: .secondary, title: L("同步已暂停"),
                              detail: readOnly ? L("这个连接是只读的。") : L("已下载的文件仍可打开和保存，修改会在继续同步后上传。"),
                              button: Button(label: L("继续同步"), action: .resume))
        case .offline:
            return Card(symbol: "wifi.slash", tone: .secondary, title: L("现在连不上服务器"),
                              detail: L("已下载的文件照常可用，联网后会自动同步。"), button: Button(label: L("在 Finder 中打开"), action: .open))
        case .uploading:
            let title: String
            if let uploading = snapshot?.uploading, uploading > 0 {
                title = L("正在上传 \(uploading) 个文件")
            } else if (snapshot?.verifying ?? 0) > 0 || (snapshot?.retrying ?? 0) > 0 {
                title = L("正在同步")
            } else {
                title = L("等待上传")
            }
            let detail = (snapshot?.verifying ?? 0) > 0 ? L("正在确认服务器是否已收到文件，稍等即可。")
                : ((snapshot?.retrying ?? 0) > 0 ? L("有修改上次没传成功，稍后会自动再试。") : L("修改已保存在这台 Mac，会自动上传，不用等。"))
            return Card(symbol: "arrow.up", tone: .accent, title: title,
                              detail: detail, button: Button(label: L("在 Finder 中打开"), action: .open))
        case .ready:
            return Card(symbol: "checkmark", tone: .accent, title: L("已连接，一切正常"),
                              detail: L("文件在 Finder 里的“\(mountFolderName)”。你的修改会自动上传。"), button: Button(label: L("在 Finder 中打开"), action: .open))
        }
    }

    package static func connectivity(_ snapshot: MountSnapshot, step: Step, readOnly: Bool,
                                     localize L: HarborleafLocalizer) -> ConnectivityNotice? {
        if snapshot.identityBlocked {
            // A sync paused by a changed server address is already explained above;
            // "paused" and "offline" would only repeat it in other words.
            return nil
        } else if snapshot.phase == .mounted, snapshot.engineVersion >= 2 {
            if snapshot.paused, step != .syncPaused {
                return ConnectivityNotice(text: readOnly ? L("同步已暂停。这个连接是只读的。") : L("同步已暂停。已下载的文件仍可打开和保存，修改会在继续同步后上传。"),
                       symbol: "pause.circle.fill", tone: .secondary)
            } else if !snapshot.online, step != .offline {
                return ConnectivityNotice(text: L("现在连不上服务器。已下载的文件照常可用，联网后会自动同步。"), symbol: "wifi.slash", tone: .secondary)
            }
        } else if snapshot.engineVersion < 2 && !snapshot.lastError.isEmpty {
            return ConnectivityNotice(text: snapshot.lastError, symbol: "exclamationmark.triangle.fill", tone: .orange)
        }
        return nil
    }

    private static func identityAvailability(localize L: HarborleafLocalizer) -> String {
        L("已完整下载的文件仍可打开。暂时无法保存到原位置，也无法在此连接中新建文件。要保留修改，请另存到此连接以外的本机文件夹。")
    }

    private static func identityDescription(localize L: HarborleafLocalizer) -> String {
        L("服务器目标已改变，同步已暂停。") + "\n" + identityAvailability(localize: L)
    }

    package static func identityNotice(_ snapshot: MountSnapshot, step: Step, localize L: HarborleafLocalizer) -> String? {
        guard snapshot.identityBlocked, step != .paused else { return nil }
        return identityDescription(localize: L)
    }

    package static func pauseToggle(_ snapshot: MountSnapshot, localize L: HarborleafLocalizer) -> Button? {
        guard !snapshot.identityBlocked else { return nil }
        return snapshot.paused ? Button(label: L("继续同步"), action: .resume) : Button(label: L("暂停同步"), action: .pause)
    }

    package static func pinLabel(_ snapshot: MountSnapshot, missing: Int, localize L: HarborleafLocalizer) -> String {
        let remaining = snapshot.identityBlocked ? L("要等同步恢复") :
            (snapshot.outOfSpace ? L("要等腾出空间") :
                (snapshot.paused ? L("要等继续同步") : (snapshot.online ? L("正在下载") : L("要等联网"))))
        return missing == 0 ? L("\(snapshot.pinReady) 个文件和文件夹已下载，断网也能用") :
            L("已下载 \(snapshot.pinReady) / \(snapshot.pinTotal)，还有 \(missing) 项\(remaining)")
    }

    package static func transferLabel(_ item: OfflineTransfer, localize L: HarborleafLocalizer, date: (Date) -> String) -> String {
        switch item.state {
        case "conflict": return L("等你选择")
        case "verify": return L("正在确认服务器是否已收到文件")
        case "retry":
            if let next = item.nextAttemptAt {
                return L("等待自动重试 · ") + date(Date(timeIntervalSince1970: Double(next)))
            }
            return L("等待自动重试")
        case "uploading": return item.total > 0 && item.bytes >= item.total ? L("正在确认服务器结果") : L("正在同步")
        case "downloading": return L("正在下载")
        default: return L("等待同步")
        }
    }

    package static func tone(_ phase: MountPhase) -> Tone {
        switch phase {
        case .mounted: return .accent
        case .failed: return .red
        case .connecting, .recovering, .draining: return .orange
        case .disconnected: return .secondary
        }
    }
    package static func tone(_ snapshot: MountSnapshot?) -> Tone {
        guard let snapshot else { return .secondary }
        if snapshot.lastSaveFailedAt != nil { return .red }
        if snapshot.identityBlocked || snapshot.actionableTransfers > 0 || snapshot.conflicts > 0 || snapshot.outOfSpace {
            return .orange
        }
        if snapshot.phase == .mounted && snapshot.engineVersion >= 2 && (!snapshot.online || snapshot.paused) {
            return .secondary
        }
        return tone(snapshot.phase)
    }
    package static func finderSummary(_ snapshot: MountSnapshot) -> String {
        var parts = [snapshot.statusTitle]
        let waiting = snapshot.queued + snapshot.uploading
        if waiting > 0 { parts.append(L("\(waiting) 项等待上传")) }
        if snapshot.conflicts > 0 { parts.append(L("\(snapshot.conflicts) 个冲突")) }
        if !snapshot.hasPendingWrites && snapshot.actionableTransfers == 0 && snapshot.online && !snapshot.paused &&
            snapshot.lastSaveFailedAt == nil && !snapshot.identityBlocked {
            parts.append(L("全部已同步"))
        }
        return parts.joined(separator: " · ")
    }

    package static func menuSummary(_ snapshot: MountSnapshot?, busyLabel: String?, localize L: HarborleafLocalizer) -> String {
        if let label = busyLabel { return label }
        guard let snapshot else { return L("等待读取状态") }
        var parts = [snapshot.statusTitle]
        if snapshot.queued > 0 { parts.append(L("等待上传 \(snapshot.queued)")) }
        if snapshot.uploading > 0 { parts.append(L("正在上传 \(snapshot.uploading)")) }
        let attention = snapshot.conflicts + snapshot.actionableTransfers
        if attention > 0 { parts.append(L("需要你处理 \(attention)")) }
        return parts.joined(separator: " · ")
    }

    package static func menuRecoveryLabel(_ snapshot: MountSnapshot?, localize L: HarborleafLocalizer) -> String? {
        guard let snapshot else { return nil }
        if snapshot.identityBlocked { return L("查看怎么恢复") }
        if snapshot.conflicts > 0 { return L("去选择留哪个版本") }
        return nil
    }

    package static func attentionCount(_ snapshot: MountSnapshot) -> Int {
        snapshot.conflicts + snapshot.actionableTransfers +
            (snapshot.identityBlocked || snapshot.outOfSpace || snapshot.phase == .failed || snapshot.lastSaveFailedAt != nil ? 1 : 0)
    }

    package static func notificationIssues(_ current: MountSnapshot) -> [String] {
        return [
            current.lastSaveFailedAt != nil ? L("最近一次保存没有完成。请打开 Harborleaf 查看。") : nil,
            current.identityBlocked ? L("服务器目标已改变，暂时无法保存到原位置。打开 Harborleaf 查看怎么恢复。") : nil,
            current.conflicts > 0 ? L("\(current.conflicts) 个文件两边都改过，等你选择留哪个。") : nil,
            current.actionableTransfers > 0 ? L("\(current.actionableTransfers) 个文件没有传完，需要你看一下。") : nil,
            current.outOfSpace ? L("这台 Mac 的空间不够了，新的下载已暂停。") : nil
        ].compactMap { $0 }
    }

    package static func recoveryTitle(_ snapshot: MountSnapshot?, name: String, localize L: HarborleafLocalizer) -> String {
        guard let snapshot else { return name }
        if snapshot.identityBlocked { return L("“\(name)”的同步暂停了") }
        if snapshot.conflicts > 0 { return L("“\(name)”有 \(snapshot.conflicts) 个文件等你选择") }
        return L("“\(name)”一切正常")
    }

    package static func recoverySymbol(_ snapshot: MountSnapshot?) -> String {
        guard let snapshot else { return "hourglass" }
        if snapshot.identityBlocked { return "pause.fill" }
        return snapshot.conflicts > 0 ? "arrow.triangle.branch" : "checkmark"
    }

    package static func recoveryTone(_ snapshot: MountSnapshot?) -> Tone {
        guard let snapshot else { return .secondary }
        return snapshot.identityBlocked || snapshot.conflicts > 0 ? .orange : .accent
    }

    package static func recoveryExplanation(usesOpenSSH: Bool, localize L: HarborleafLocalizer) -> (reason: String, availability: String) {
        let reason = usesOpenSSH
            ? L("Harborleaf 发现这次连到的服务器地址和上次不一样，比如换了一个计算节点。为了不把文件存到错误的地方，它先暂停了同步。")
            : L("Harborleaf 发现这个连接的服务器设置和上次不一样。为了不把文件存到错误的地方，它先暂停了同步。")
        return (reason, identityAvailability(localize: L))
    }

    package static func canUpload(_ snapshot: MountSnapshot, readOnly: Bool) -> Bool {
        guard !readOnly, snapshot.phase == .mounted, !snapshot.identityBlocked else { return false }
        return snapshot.engineVersion >= 2 || (!snapshot.hasPendingWrites && snapshot.queue.isEmpty)
    }

    package static func canRetry(_ snapshot: MountSnapshot) -> Bool {
        guard snapshot.phase == .mounted, !snapshot.identityBlocked, !snapshot.paused,
              snapshot.engineVersion < 2 || snapshot.online else { return false }
        return snapshot.queued > 0 || snapshot.actionableTransfers > 0
    }

    static func disconnectedMessage(_ snapshot: MountSnapshot) -> String {
        snapshot.hasPendingWrites ? L("已断开；待同步数据保存在离线存储，下次连接继续同步") : L("已断开；离线存储已保留")
    }
}
