import Foundation

typealias Presentation = ConnectionPresentation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
    if !condition() { throw CheckFailure(description: message()) }
}

func writeJSON<T: Encodable>(_ value: T, to path: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(value)
    data.append(10)
    try data.write(to: path)
}

let languages: [HarborleafLanguage] = [.simplifiedChinese, .english]

func select(_ language: HarborleafLanguage) throws -> HarborleafLocalizer {
    // Put the language in a volatile domain so even a Mac developer's real
    // preferences stay untouched. The app's global L() reads this domain too.
    let domain = UserDefaults.argumentDomain
    UserDefaults.standard.removeVolatileDomain(forName: domain)
    UserDefaults.standard.setVolatileDomain([HarborleafLanguage.preferenceKey: language.rawValue], forName: domain)
    try require(HarborleafLanguage.selected == language, "could not select \(language.rawValue) for the test process")
    return HarborleafLocalizer(language: language)
}

func fixtureProfile(readOnly: Bool = false) -> ConnectionProfile {
    ConnectionProfile(name: "Pause Fixture", kind: .sftp, readOnly: readOnly,
                      openSSH: OpenSSHOptions(host: "pause-fixture"), mountName: "Pause Fixture")
}

func renderCard(_ step: Presentation.Step, _ snapshot: MountSnapshot?, profile: ConnectionProfile,
                _ localize: HarborleafLocalizer, busyLabel: String? = nil,
                canConnect: Bool = true, reconnection: Bool = false) -> Presentation.Card {
    Presentation.card(step, snapshot: snapshot, readOnly: profile.readOnly, mountFolderName: profile.mountFolderName,
                      busyLabel: busyLabel, canConnect: canConnect, reconnection: reconnection, localize: localize,
                      bytes: { max(0, $0).formatted(.byteCount(style: .binary, spellsOutZero: false).locale(localize.language.locale)) })
}

/// Match affirmative claims about saving to the mounted filesystem. Save As
/// advice and descriptions of a previous, failed save are different claims.
func promisesSave(_ text: String) -> Bool {
    let text = text.lowercased()
    return ["仍可打开和保存", "仍可保存", "可以保存", "本地保存可继续",
            "can still be opened and saved", "can still open and save",
            "can still save", "can save locally", "local saves can continue"].contains(where: text.contains)
}

private struct NFSReceipt: Decodable {
    struct Operation: Decodable {
        let accepted: Bool
        let bytes: Int
        let nfsCode: Int?
    }

    let before: String
    let after: String
    let inPlace: Operation
    let create: Operation
    let newWrite: Operation?
    let newFileExists: Bool
    let newFileText: String
}

private struct DisplayReceipt: Encodable {
    let language: String
    let statusTitle: String
    let step: String
    let title: String
    let detail: String
    let tone: String
    let button: String?
    let action: String?
    let connectivity: String?
    let identityNotice: String?
    let recoveryAvailability: String?
    let finderSummary: String
    let menuSummary: String
    let notificationIssues: [String]
    let promisesLocalSave: Bool
}

private func checkLiveStatus(in run: URL) throws {
    var failures: [String] = []
    for blocked in [false, true] {
        let name = blocked ? "identity-blocked" : "user-paused"
        let root = run.appendingPathComponent(name)
        let decoder = JSONDecoder()
        let before = try decoder.decode(OfflineStatus.self, from: Data(contentsOf: root.appendingPathComponent("status-before.json")))
        let status = try decoder.decode(OfflineStatus.self, from: Data(contentsOf: root.appendingPathComponent("status.json")))
        let nfs = try decoder.decode(NFSReceipt.self, from: Data(contentsOf: root.appendingPathComponent("nfs.json")))
        // The app owns the mount phase. When the volume is mounted, its poller
        // projects the wire status with .mounted.
        let snapshot = status.snapshot(mountPath: root.appendingPathComponent("mount").path, phase: .mounted)
        let profile = fixtureProfile()
        var displays: [DisplayReceipt] = []

        func check(_ condition: Bool, _ message: String) {
            if !condition { failures.append("\(name): \(message)") }
        }

        check(before.pid == status.pid && before.volumeID == status.volumeID, "status came from different service instances")
        for (wire, file) in [(before, "status-before.json"), (status, "status.json")] {
            check(wire.version == 2 && wire.initialized && wire.paused
                  && wire.identityBlocked == blocked && wire.online == !blocked,
                  "\(file) does not describe the intended pause")
            check(wire.cached?["cached.txt"] == true && wire.pinReady == 1 && wire.pinTotal == 1,
                  "\(file) did not report a complete pinned file")
        }
        check(nfs.before == "seed-v1\n", "could not read the original complete file")
        if blocked {
            let accessDenied = 13 // NFS3ERR_ACCES
            check(!nfs.inPlace.accepted && nfs.inPlace.nfsCode == accessDenied && nfs.after == nfs.before,
                  "identity block must deny in-place WRITE and preserve the old bytes (accepted=\(nfs.inPlace.accepted))")
            check(!nfs.create.accepted && nfs.create.nfsCode == accessDenied && !nfs.newFileExists && nfs.newWrite == nil,
                  "identity block must deny CREATE and preserve the namespace (accepted=\(nfs.create.accepted))")
            check(status.queued == before.queued, "identity block changed the pending upload count")
        } else {
            check(nfs.inPlace.accepted && nfs.inPlace.bytes == 8 && nfs.after == "edit-v2\n",
                  "user pause must accept in-place WRITE and return the new bytes")
            check(nfs.create.accepted && nfs.newWrite?.accepted == true && nfs.newWrite?.bytes == 7 &&
                  nfs.newFileExists && nfs.newFileText == "new-v1\n",
                  "user pause must accept CREATE and persist the new file's bytes")
            check(status.queued == before.queued + 2 && status.uploading == 0, "the two writes must be queued while paused")
        }

        for language in languages {
            let localize = try select(language)
            let expectedStep: Presentation.Step = blocked ? .paused : .syncPaused
            let expectedAction: Presentation.Action = blocked ? .recover : .resume
            let step = Presentation.step(snapshot, busy: false)
            let card = renderCard(step, snapshot, profile: profile, localize)
            let connectivity = Presentation.connectivity(snapshot, step: step, readOnly: profile.readOnly, localize: localize)
            let identityNotice = Presentation.identityNotice(snapshot, step: step, localize: localize)
            let recovery = blocked ? Presentation.recoveryExplanation(usesOpenSSH: profile.usesOpenSSH, localize: localize).availability : nil
            if blocked {
                let denial = language == .english ? "cannot save in place" : "暂时无法保存到原位置"
                check(card.detail.contains(denial) && recovery?.contains(denial) == true,
                      "the protected card and recovery page must explicitly explain the write refusal")
            }
            let finderSummary = Presentation.finderSummary(snapshot)
            let menuSummary = Presentation.menuSummary(snapshot, busyLabel: nil, localize: localize)
            let issues = Presentation.notificationIssues(snapshot)
            let texts = [snapshot.statusTitle, card.title, card.detail, card.button?.label, connectivity?.text,
                         identityNotice, recovery, finderSummary, menuSummary].compactMap { $0 } + issues
            let promise = texts.contains(where: promisesSave)
            displays.append(DisplayReceipt(language: language.rawValue, statusTitle: snapshot.statusTitle,
                                           step: step.rawValue, title: card.title, detail: card.detail, tone: card.tone.rawValue,
                                           button: card.button?.label, action: card.button?.action.rawValue,
                                           connectivity: connectivity?.text, identityNotice: identityNotice,
                                           recoveryAvailability: recovery, finderSummary: finderSummary, menuSummary: menuSummary,
                                           notificationIssues: issues, promisesLocalSave: promise))
            check(step == expectedStep && card.button?.action == expectedAction,
                  "\(language.rawValue): expected \(expectedStep.rawValue)/\(expectedAction.rawValue), got \(step.rawValue)/\(card.button?.action.rawValue ?? "none")")
            check(promise == !blocked && promise == nfs.inPlace.accepted && promise == nfs.create.accepted,
                  "\(language.rawValue): save promise=\(promise), NFS WRITE=\(nfs.inPlace.accepted), CREATE=\(nfs.create.accepted)")
        }
        try writeJSON(displays, to: root.appendingPathComponent("presentation.json"))
        print("\(name): NFS WRITE=\(nfs.inPlace.accepted), CREATE=\(nfs.create.accepted), \(root.path)")
    }
    try require(failures.isEmpty, failures.joined(separator: "\n"))
}

do {
    let arguments = CommandLine.arguments
    try require(arguments.count == 3, "usage: presentation-check e2e|matrix|matrix-strict EVIDENCE_DIRECTORY")
    let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
    switch arguments[1] {
    case "e2e": try checkLiveStatus(in: root)
    case "matrix": try checkMatrix(in: root)
    case "matrix-strict": try checkMatrix(in: root, strict: true)
    default: throw CheckFailure(description: "unknown mode: \(arguments[1])")
    }
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
