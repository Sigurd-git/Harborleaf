import Foundation

private enum Flag: Int, CaseIterable {
    case online, paused, identityBlocked, readOnly, busy, outOfSpace, saveFailed
    case queued, uploading, conflicts, errors, retrying, verifying

    var bit: Int { 1 << rawValue }
}

private enum Category: String {
    case connect, working, failed, identity, saveFailed, attention, paused, offline, syncing, ready

    init(_ step: Presentation.Step) {
        switch step {
        case .reading, .connect: self = .connect
        case .working: self = .working
        case .failed: self = .failed
        case .paused: self = .identity
        case .saveFailed: self = .saveFailed
        case .conflicts, .space, .stuck: self = .attention
        case .syncPaused: self = .paused
        case .offline: self = .offline
        case .uploading: self = .syncing
        case .ready: self = .ready
        }
    }
}

private let phases: [MountPhase] = [.disconnected, .connecting, .mounted, .draining, .recovering, .failed]

private func titleCategories(_ localize: HarborleafLocalizer) -> [String: Category] {
    [localize("未连接"): .connect, localize("连接中"): .working, localize("正在上传剩下的修改"): .working,
     localize("恢复中"): .working, localize("已连接"): .ready, localize("同步已暂停"): .identity,
     localize("最近保存未完成"): .saveFailed, localize("需要处理"): .attention, localize("已暂停上传"): .paused,
     localize("离线使用"): .offline, localize("正在确认服务器结果"): .syncing, localize("等待自动重试"): .syncing,
     localize("正在同步"): .syncing]
}

private struct MatrixReport: Encodable {
    struct Finding: Encodable {
        var count = 0
        let example: String
    }

    var combinations = 0
    var perLanguage: [String: Int] = [:]
    var focusedChecksPerLanguage: [String: Int] = [:]
    var busyCardOverrides = 0
    var findings: [String: Finding] = [:]

    mutating func record(_ name: String, _ example: @autoclosure () -> String) {
        if findings[name] == nil { findings[name] = Finding(example: example()) }
        findings[name]?.count += 1
    }
}

func checkMatrix(in root: URL) throws {
    var report = MatrixReport()
    for language in languages {
        let localize = try select(language)
        let categories = titleCategories(localize)
        let profiles = [fixtureProfile(), fixtureProfile(readOnly: true)]
        var saveClaims: [String: Bool] = [:]
        func claimsSave(_ text: String) -> Bool {
            if let result = saveClaims[text] { return result }
            let result = promisesSave(text)
            saveClaims[text] = result
            return result
        }
        var cases = 0
        for phase in phases {
            for version in [1, 2] {
                for attention: Int? in [nil, 0, 1] {
                    for mask in 0..<(1 << Flag.allCases.count) {
                        func has(_ flag: Flag) -> Bool { mask & flag.bit != 0 }
                        let busy = has(.busy)
                        let profile = profiles[has(.readOnly) ? 1 : 0]
                        var snapshot = MountSnapshot(phase: phase, queued: has(.queued) ? 2 : 0,
                            uploading: has(.uploading) ? 3 : 0, errors: has(.errors) ? 1 : 0,
                            outOfSpace: has(.outOfSpace), online: has(.online), paused: has(.paused),
                            identityBlocked: has(.identityBlocked), conflicts: has(.conflicts) ? 1 : 0, engineVersion: version)
                        snapshot.needsAttention = attention
                        snapshot.lastSaveFailedAt = has(.saveFailed) ? 1_800_000_000 : nil
                        snapshot.retrying = has(.retrying) ? 1 : nil
                        snapshot.verifying = has(.verifying) ? 1 : nil

                        let step = Presentation.step(snapshot, busy: busy)
                        let title = snapshot.statusTitle
                        let context = {
                            let flags = Flag.allCases.filter(has).map { String(describing: $0) }.joined(separator: ",")
                            return "\(language.rawValue) phase=\(phase.rawValue) version=\(version) needsAttention=\(String(describing: attention))"
                                + " trueFlags=[\(flags)] title=\(title) step=\(step.rawValue)"
                        }
                        func check(_ condition: @autoclosure () -> Bool, _ rule: @autoclosure () -> String) throws {
                            try require(condition(), "\(rule()) — \(context())")
                        }

                        guard let titleCategory = categories[title] else {
                            throw CheckFailure(description: "Unclassified status title — \(context())")
                        }
                        // "Needs Attention" is also the immutable label for .failed.
                        let sidebar: Category = phase == .failed && titleCategory == .attention ? .failed : titleCategory
                        let detail = Category(step)
                        if sidebar != detail {
                            if busy && detail == .working {
                                report.busyCardOverrides += 1
                            } else {
                                throw CheckFailure(description: "Status title and card disagree — \(context())")
                            }
                        }

                        let card = renderCard(step, snapshot, profile: profile, localize)
                        let notice = Presentation.connectivity(snapshot, step: step, readOnly: profile.readOnly, localize: localize)
                        let identity = Presentation.identityNotice(snapshot, step: step, localize: localize)
                        let issues = Presentation.notificationIssues(snapshot)
                        let finder = Presentation.finderSummary(snapshot)
                        let menu = Presentation.menuSummary(snapshot, busyLabel: nil, localize: localize)
                        let menuRecovery = Presentation.menuRecoveryLabel(snapshot, localize: localize)
                        let toggle = Presentation.pauseToggle(snapshot, localize: localize)
                        let recovery = Presentation.recoveryTitle(snapshot, name: profile.name, localize: localize)
                        let statuses = [title, card.title, card.detail, card.button?.label ?? "", notice?.text ?? "",
                                        identity ?? "", finder, menu, menuRecovery ?? "", toggle?.label ?? "", recovery] + issues
                        let shouldPromise = phase == .mounted && version >= 2 && snapshot.paused &&
                                            !snapshot.identityBlocked && !profile.readOnly
                        try check(statuses.contains(where: claimsSave) == shouldPromise, "Save promise outside the writable user pause")
                        try check(claimsSave(card.detail) == (step == .syncPaused && shouldPromise), "Card has the wrong save promise")
                        try check(claimsSave(notice?.text ?? "") == (shouldPromise && step != .syncPaused), "Notice has the wrong save promise")
                        try check((card.button?.action == .resume) == (step == .syncPaused && !snapshot.identityBlocked),
                                  "Only the user-pause card can resume directly")
                        if snapshot.identityBlocked {
                            try check((identity != nil) == (step != .paused) && notice == nil, "Identity must replace ordinary pause and offline notices")
                            try check(toggle == nil && menuRecovery == localize("查看怎么恢复"), "Identity must offer recovery instead of resume")
                            if phase == .mounted {
                                try check(sidebar == .identity && (busy || detail == .identity), "Identity must outrank other mounted conditions")
                            }
                        } else {
                            try check(toggle?.action == (snapshot.paused ? .resume : .pause) &&
                                      menuRecovery == (snapshot.conflicts > 0 ? localize("去选择留哪个版本") : nil),
                                      "Pause toggle and conflict menu action must match the connection")
                        }

                        let actionable = attention ?? (version == 1 ? snapshot.errors : 0)
                        let hasWork = snapshot.queued > 0 || snapshot.uploading > 0 || snapshot.conflicts > 0 || snapshot.errors > 0
                        let quiet = snapshot.online && !snapshot.paused && !snapshot.identityBlocked &&
                                    !snapshot.outOfSpace && !hasWork && actionable == 0 && !has(.saveFailed)
                        try check(finder.components(separatedBy: " · ").first == title &&
                                  finder.hasSuffix(localize("全部已同步")) == quiet, "Finder gives the wrong sync summary")
                        try check(menu.components(separatedBy: " · ").first == title &&
                                  menu.contains(localize("需要你处理 \(snapshot.conflicts + actionable)")) ==
                                  (snapshot.conflicts + actionable > 0), "Menu bar gives the wrong attention count")
                        try check(issues.count == [snapshot.identityBlocked, has(.saveFailed), snapshot.conflicts > 0,
                                                   actionable > 0, snapshot.outOfSpace].filter { $0 }.count,
                                  "An ordinary retry/verification must not count as a notification issue")
                        if phase == .mounted && !busy && (has(.retrying) || has(.verifying)) && actionable == 0 &&
                            !snapshot.identityBlocked && !snapshot.outOfSpace && snapshot.conflicts == 0 && !has(.saveFailed) {
                            try check(sidebar != .attention && detail != .attention, "Automatic retry/verification alone is not Needs Attention")
                        }

                        let attentionNeeded = snapshot.identityBlocked || snapshot.conflicts > 0 || snapshot.outOfSpace || actionable > 0
                        let connectionIssue = snapshot.identityBlocked || snapshot.outOfSpace || phase == .failed || has(.saveFailed)
                        try check(Presentation.attentionCount(snapshot) == snapshot.conflicts + actionable + (connectionIssue ? 1 : 0),
                                  "Sidebar must count connection issues and actionable transfers only")
                        let offlineOrPaused = phase == .mounted && version >= 2 && (!snapshot.online || snapshot.paused)
                        let tone = has(.saveFailed) ? .red : attentionNeeded ? .orange :
                            offlineOrPaused ? .secondary : Presentation.tone(phase)
                        try check(Presentation.tone(snapshot) == tone, "Status tone does not match severity")
                        let recoveryKind = snapshot.identityBlocked ? "pause.fill" :
                            (snapshot.conflicts > 0 ? "arrow.triangle.branch" : "checkmark")
                        try check(Presentation.recoverySymbol(snapshot) == recoveryKind, "Recovery icon does not match state")
                        try check(Presentation.recoveryTone(snapshot) == (recoveryKind == "checkmark" ? .accent : .orange),
                                  "Recovery tone does not match state")
                        let admitsUpload = phase == .mounted && !profile.readOnly && !snapshot.identityBlocked &&
                            (version >= 2 || (!hasWork && !snapshot.outOfSpace))
                        let allowsRetry = phase == .mounted && !snapshot.identityBlocked && !snapshot.paused &&
                            (version == 1 || snapshot.online) && (snapshot.queued > 0 || actionable > 0)
                        try check(Presentation.canUpload(snapshot, readOnly: profile.readOnly) == admitsUpload, "Wrong upload availability")
                        try check(Presentation.canRetry(snapshot) == allowsRetry, "Wrong retry availability")
                        cases += 1
                    }
                }
            }
        }
        report.perLanguage[language.rawValue] = cases
        report.focusedChecksPerLanguage[language.rawValue] = try checkFocusedInputs(localize, report: &report)
    }

    report.combinations = phases.count * 2 * 3 * (1 << Flag.allCases.count)
    try writeJSON(report, to: root.appendingPathComponent("matrix.json"))
    print("Matrix: \(report.combinations) combinations, \(languages.count) languages, \(report.findings.count) known findings")
    for (name, finding) in report.findings.sorted(by: { $0.key < $1.key }) {
        print("FINDING \(name) (\(finding.count)): \(finding.example)")
    }
    try require(report.findings.isEmpty, "Presentation contract failed; see \(root.appendingPathComponent("matrix.json").path)")
}

private func checkFocusedInputs(_ L: HarborleafLocalizer, report: inout MatrixReport) throws -> Int {
    let profile = fixtureProfile()
    var count = 0
    func check(_ condition: @autoclosure () -> Bool, _ rule: String) throws {
        count += 1
        try require(condition(), "\(L.language.rawValue): \(rule)")
    }

    let phaseTitles: [(MountPhase, String, Presentation.Tone)] = [
        (.disconnected, L("未连接"), .secondary), (.connecting, L("连接中"), .orange),
        (.mounted, L("已连接"), .accent), (.draining, L("正在上传剩下的修改"), .orange),
        (.recovering, L("恢复中"), .orange), (.failed, L("需要处理"), .red)
    ]
    for (phase, title, tone) in phaseTitles {
        try check(phase.title == title && Presentation.tone(phase) == tone, "Phase title and tone for \(phase.rawValue)")
    }
    try check(Presentation.step(nil, busy: true) == .reading &&
              Presentation.tone(nil) == .secondary &&
              Presentation.recoveryTitle(nil, name: profile.name, localize: L) == profile.name &&
              Presentation.recoverySymbol(nil) == "hourglass" && Presentation.recoveryTone(nil) == .secondary &&
              Presentation.menuSummary(nil, busyLabel: nil, localize: L) == L("等待读取状态"),
              "Missing snapshot placeholders")
    let active = MountSnapshot(phase: .mounted, online: true, engineVersion: 2)
    try check(Presentation.menuSummary(active, busyLabel: "fixture-busy", localize: L) == "fixture-busy" &&
              renderCard(.working, active, profile: profile, L, busyLabel: "fixture-busy").title == "fixture-busy",
              "Busy label takes over the menu and card")
    for canConnect in [false, true] {
        for reconnecting in [false, true] {
            let card = renderCard(.connect, MountSnapshot(), profile: profile, L, canConnect: canConnect, reconnection: reconnecting)
            let button = reconnecting ? L("重新连接") : L("连接")
            try check(card.button?.label == (canConnect ? button : nil), "Connect availability and reconnect label")
            for message in ["", "fixture-connect-error"] {
                let failed = MountSnapshot(phase: .failed, message: message)
                let card = renderCard(.failed, failed, profile: profile, L, canConnect: canConnect, reconnection: reconnecting)
                try check(card.button?.action == (canConnect ? .connect : nil) &&
                          (message.isEmpty ? !card.detail.isEmpty : card.detail == message), "Failed connection help and retry")
            }
        }
    }
    for version in [1, 2] {
        for error in ["", "fixture-diagnostic"] {
            let snapshot = MountSnapshot(phase: .mounted, lastError: error, online: true, engineVersion: version)
            let notice = Presentation.connectivity(snapshot, step: .ready, readOnly: false, localize: L)
            try check(notice?.text == (version == 1 && !error.isEmpty ? error : nil), "Legacy error notice")
        }
    }

    // ROADMAP §1, row 1: progress for queue, retry and a missing upload receipt.
    for retry: Int? in [nil, 0, 1] {
        for verify: Int? in [nil, 0, 1] {
            var snapshot = MountSnapshot(phase: .mounted, queued: 2, online: true, engineVersion: 2)
            snapshot.retrying = retry
            snapshot.verifying = verify
            let card = renderCard(Presentation.step(snapshot, busy: false), snapshot, profile: profile, L)
            let detail = verify == 1 ? L("正在确认服务器是否已收到文件，稍等即可。") :
                (retry == 1 ? L("有修改上次没传成功，稍后会自动再试。") : L("修改已保存在这台 Mac，会自动上传，不用等。"))
            try check(card.detail == detail && card.tone == .accent && card.button?.action == .open,
                      "Transfer card progress with retry=\(String(describing: retry)), verify=\(String(describing: verify))")
        }
    }
    for (queued, uploading) in [(2, 0), (0, 3), (2, 3), (0, 0)] {
        var snapshot = MountSnapshot(phase: .mounted, queued: queued, uploading: uploading, online: true, engineVersion: 2)
        snapshot.retrying = 0
        snapshot.verifying = 0
        let card = renderCard(Presentation.step(snapshot, busy: false), snapshot, profile: profile, L)
        let title = uploading > 0 ? L("正在上传 \(uploading) 个文件") : queued > 0 ? L("等待上传") : L("已连接，一切正常")
        try check(card.title == title && snapshot.statusTitle == (queued + uploading > 0 ? L("正在同步") : L("已连接")),
                  "Ordinary queue, active uploads and completion have distinct display states")
    }
    let legacyQueue = MountSnapshot(phase: .mounted, queued: 2, uploading: 1)
    try check(legacyQueue.statusTitle == L("已连接") && Presentation.step(legacyQueue, busy: false) == .ready,
              "Legacy RC counters preserve the legacy connection title")
    let transferLabels: [(String, Int64, Int64, Int64?, String)] = [
        ("conflict", 0, 0, nil, L("等你选择")),
        ("verify", 0, 0, nil, L("正在确认服务器是否已收到文件")),
        ("retry", 0, 0, nil, L("等待自动重试")),
        ("retry", 0, 0, 1_800_000_000, L("等待自动重试 · ") + "fixture-time"),
        ("uploading", 0, 0, nil, L("正在同步")),
        ("uploading", 3, 8, nil, L("正在同步")),
        ("uploading", 8, 8, nil, L("正在确认服务器结果")),
        ("downloading", 3, 8, nil, L("正在下载")),
        ("queued", 0, 8, nil, L("等待同步")),
        ("unknown", 0, 0, nil, L("等待同步"))
    ]
    for (state, bytes, total, next, label) in transferLabels {
        var item = OfflineTransfer(id: "file", path: "fixture.txt", kind: "write", state: state, bytes: bytes, total: total)
        item.nextAttemptAt = next
        let text = Presentation.transferLabel(item, localize: L, date: {
            $0.timeIntervalSince1970 == Double(next ?? 0) ? "fixture-time" : "wrong-time"
        })
        try check(text == label && !promisesSave(text), "Transfer row for \(state) at \(bytes)/\(total)")
    }

    // ROADMAP §1, row 2: distinguish completed pins from waiting for network,
    // manual resume, identity recovery or storage space.
    for online in [false, true] {
        for paused in [false, true] {
            for blocked in [false, true] {
                for space in [false, true] {
                    for ready in [0, 8, 10] {
                        let snapshot = MountSnapshot(outOfSpace: space, online: online, paused: paused,
                            identityBlocked: blocked, pinTotal: 10, pinReady: ready)
                        let tail = blocked ? L("要等同步恢复") : space ? L("要等腾出空间") :
                            paused ? L("要等继续同步") : online ? L("正在下载") : L("要等联网")
                        let missing = 10 - ready
                        let expected = missing == 0 ? L("\(ready) 个文件和文件夹已下载，断网也能用") :
                            L("已下载 \(ready) / \(10)，还有 \(missing) 项\(tail)")
                        let text = Presentation.pinLabel(snapshot, missing: missing, localize: L)
                        try check(text == expected && !promisesSave(text), "Pin completion and wait reason")
                    }
                }
            }
        }
    }

    // ROADMAP §1, rows 3–5: primary actions for both pauses and conflicts.
    let manual = MountSnapshot(phase: .mounted, online: true, paused: true, engineVersion: 2)
    let manualReadOnly = renderCard(.syncPaused, manual, profile: fixtureProfile(readOnly: true), L)
    try check(manualReadOnly.detail == L("这个连接是只读的。") && manualReadOnly.button?.label == L("继续同步"),
              "Read-only pause describes access and offers resume")
    let identity = MountSnapshot(phase: .mounted, paused: true, identityBlocked: true, engineVersion: 2)
    let paused = renderCard(.paused, identity, profile: profile, L)
    try check(paused.title == L("同步暂停了") && paused.button?.label == L("查看怎么恢复"), "Recovery entry for identity block")
    let denySave = L.language == .english ? "cannot save in place" : "暂时无法保存到原位置"
    let denyCreate = L.language == .english ? "or create files" : "无法在此连接中新建文件"
    let canRead = L.language == .english ? "open fully downloaded files" : "已完整下载的文件仍可打开"
    let notice = Presentation.identityNotice(identity, step: .working, localize: L) ?? ""
    for usesOpenSSH in [false, true] {
        let explanation = Presentation.recoveryExplanation(usesOpenSSH: usesOpenSSH, localize: L)
        for text in [paused.detail, notice, explanation.availability] {
            try check(text.contains(denySave) && text.contains(denyCreate) && text.contains(canRead) && !promisesSave(text),
                      "Identity protection must explain read, write and create permissions")
        }
    }
    try check(Presentation.notificationIssues(identity).contains { $0.lowercased().contains(denySave) },
              "Identity notification must identify the save restriction")
    let conflicts = MountSnapshot(phase: .mounted, online: true, conflicts: 2, engineVersion: 2)
    let conflict = renderCard(.conflicts, conflicts, profile: profile, L)
    try check(conflict.title == L("\(conflicts.conflicts) 个文件等你选择") && conflict.button?.action == .recover &&
              conflict.detail == L("它们在服务器上和这台 Mac 上都被改过。两个版本都还在，选一下留哪个就行。") &&
              Presentation.recoveryTitle(conflicts, name: profile.name, localize: L) == L("“\(profile.name)”有 \(conflicts.conflicts) 个文件等你选择"),
              "Conflict asks for a choice and says both versions remain")

    // ROADMAP §1, row 6: low space and an incomplete save have different
    // severity, remedies and data-loss implications.
    var space = MountSnapshot(phase: .mounted, outOfSpace: true, online: true, engineVersion: 2)
    for shortfall: Int64? in [nil, 0, 4096] {
        space.spaceShortfallBytes = shortfall
        let card = renderCard(.space, space, profile: profile, L)
        try check(card.tone == .orange && card.button?.action == .makeRoom &&
                  card.detail.hasPrefix(L("新的下载已暂停。")) && (card.detail != L("新的下载已暂停。")) == (shortfall == 4096),
                  "Out of space only reports a measured shortfall")
    }
    for path: String? in [nil, "fixture.txt"] {
        for code: String? in [nil, "local_space", "local_io"] {
            var failed = space
            failed.lastSaveFailedAt = 1_800_000_000
            failed.lastSaveFailurePath = path
            failed.lastSaveFailureCode = code
            let card = renderCard(Presentation.step(failed, busy: false), failed, profile: profile, L)
            let text = code == "local_space"
                ? L("没有存上，因为这台 Mac 的空间不够。请先腾出空间，或在编辑它的应用里另存到别处。")
                : L("没有存上。如果它还开着，请先在编辑它的应用里另存到这台 Mac 的普通文件夹。")
            try check(card.tone == .red && card.button?.action == .help &&
                      card.detail == (path.map { "「\($0)」" } ?? L("有个文件")) + text,
                      "Failed save takes priority, identifies the file, and offers an alternative")
        }
    }

    let pending = L("已断开；待同步数据保存在离线存储，下次连接继续同步")
    let kept = L("已断开；离线存储已保留")
    let empty = MountSnapshot(phase: .mounted, online: true, engineVersion: 2)
    try check(!space.hasLocalChanges && space.hasPendingWrites && !empty.hasPendingWrites &&
              Presentation.disconnectedMessage(empty) == kept, "Out-of-space can have no local edits")
    for full in [false, true] {
        for field in [\MountSnapshot.queued, \.uploading, \.errors, \.conflicts] {
            var dirty = empty
            dirty.outOfSpace = full
            dirty[keyPath: field] = 1
            try check(Presentation.disconnectedMessage(dirty) == pending, "Disconnect preserves local edits")
        }
        for hidden in [false, true] {
            var filtered = empty
            filtered.outOfSpace = full
            filtered.unfilteredLocalChanges = hidden
            let message = Presentation.disconnectedMessage(filtered)
            if message != (hidden ? pending : kept) {
                report.record("disconnect-message", "\(L.language.rawValue) space=\(full) hidden=\(hidden): \(message)")
            }
        }
    }
    for hidden: Bool? in [nil, false, true] {
        var snapshot = empty
        snapshot.unfilteredLocalChanges = hidden
        try check(Presentation.disconnectedMessage(snapshot) == (hidden == true ? pending : kept) &&
                  Presentation.finderSummary(snapshot).hasSuffix(L("全部已同步")) == (hidden != true),
                  "Filtered UI counts must preserve hidden local changes")
    }
    var legacy = MountSnapshot(phase: .mounted, online: true, engineVersion: 1)
    try check(Presentation.canUpload(legacy, readOnly: false), "Empty legacy queue permits upload")
    legacy.queue = [UploadItem(name: "old.txt", id: 1, size: 1, expiry: 0, tries: 0, delay: 0, uploading: false)]
    try check(!Presentation.canUpload(legacy, readOnly: false), "Legacy queue still blocks bulk upload")

    let root = "/pause-contract"
    let file = root + "/cached.txt"
    let summary = Presentation.finderSummary(identity)
    for badge in FinderBadge.allCases {
        let finder = FinderSnapshot(roots: [root], badges: [file: badge.rawValue], summaries: [root: summary], language: L.language.rawValue)
        let prefix = finder.english ? "Status: " : "当前状态："
        try check(finder.statusLine(for: [root], stale: false) == summary &&
                  finder.statusLine(for: [file], stale: false) == prefix + badge.label(english: finder.english) &&
                  finder.statusLine(for: [root, file], stale: false) == nil &&
                  finder.statusLine(for: [root], stale: true) != summary &&
                  !promisesSave(badge.label(english: finder.english)), "Finder menu state for \(badge.rawValue)")
    }
    return count
}
