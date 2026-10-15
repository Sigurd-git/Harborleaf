import AppKit
import QuickLookUI
import ObjectiveC

private final class PreviewMockResolver: NativeOpenResolving {
    var snapshot: NativeOpenStatus
    var identity: String? = "g1"
    var statusCalls = 0, fileCalls = 0, applicationCalls = 0
    var background = true
    var statusError: Error?
    var fileError: Error?
    var afterStatus: (() -> Void)?
    var afterFile: (() -> Void)?
    init(_ status: NativeOpenStatus) { snapshot = status }
    func generation(_ root: String) -> String? { background = background && !Thread.isMainThread; return identity }
    func status(_ item: NativeOpenItem) throws -> NativeOpenStatus {
        background = background && !Thread.isMainThread; statusCalls += 1
        if let statusError { throw statusError }
        afterStatus?(); return snapshot
    }
    func validateFile(_ item: NativeOpenItem) throws {
        background = background && !Thread.isMainThread; fileCalls += 1
        if let fileError { throw fileError }
        afterFile?()
    }
    func application(for url: URL) throws -> URL {
        applicationCalls += 1; throw bridgeError("Preview must never query or open an application")
    }
}
private struct PreviewLocalNode {
    let localURL: URL
    let isDirectory: Bool
}

private class PreviewHookHost: NSViewController {
    var accepted = 0, began = 0, ended = 0
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { accepted += 1; return false }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { began += 1 }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { ended += 1 }
}
private final class PreviewHookChild: PreviewHookHost {}
private class PreviewHookOverride: PreviewHookHost {
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { accepted += 10; return false }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { began += 10 }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { ended += 10 }
}
private class PreviewHookView: NSView {
    var accepted = 0
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { accepted += 1; return false }
}
private final class PreviewHookTarget: NativePreviewControlTarget {
    var accepted = 0, began = 0, ended = 0
    weak var lastOwner: NSObject?
    func acceptsControl() -> Bool { accepted += 1; return true }
    func beginControl(_ panel: QLPreviewPanel?, owner: NSObject) { began += 1; lastOwner = owner }
    func endControl(_ panel: QLPreviewPanel?, owner: NSObject) { ended += 1; lastOwner = owner }
}

@main
struct NativePreviewTests {
    static func main() throws {
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ description: String) throws {
            guard condition() else { throw bridgeError("FAIL: " + description) }; checks += 1
        }
        func wait(_ done: () -> Bool) throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            while !done(), ProcessInfo.processInfo.systemUptime < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005)) }
            try check(done(), "background validation completes")
        }
        func key(_ code: UInt16 = 49, modifiers: NSEvent.ModifierFlags = [], repeatKey: Bool = false, type: NSEvent.EventType = .keyDown) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: repeatKey, keyCode: code)!
        }
        try check(NativePreviewShortcut.matches(key()), "plain space is preview shortcut")
        try check(NativePreviewShortcut.matches(key(modifiers: .capsLock)), "caps lock does not block plain space")
        for modifiers: NSEvent.ModifierFlags in [.command, .control, .option, .shift, [.command, .shift]] {
            try check(!NativePreviewShortcut.matches(key(modifiers: modifiers)), "modified space is native")
        }
        try check(!NativePreviewShortcut.matches(key(53)), "Escape is native")
        try check(!NativePreviewShortcut.matches(key(type: .keyUp)), "key up is native")
        let preview = NativePreview()
        try check(!preview.handle(event: key(53)) && !preview.handle(event: key(modifiers: .command)), "top-level unrelated-event guard does not create panel")
        for (current, delta, count, expected) in [(0, -1, 3, 0), (0, 1, 3, 1), (1, 1, 3, 2), (2, 1, 3, 2), (2, -1, 3, 1)] {
            try check(NativePreviewShortcut.nextIndex(current, delta: delta, count: count) == expected, "left/right navigate bounded multi-file index")
        }
        try check(NativePreviewShortcut.nextIndex(0, delta: 1, count: 0) == nil, "no navigation for empty datasource")
        try check(NativePreviewShortcut.nextIndex(Int.max, delta: 1, count: 3) == nil, "invalid index cannot overflow")

        let mount = NativeMount(mountID: UUID(), root: "/tmp/CloudMount Preview", readOnly: true, state: "mounted")
        let first = NativeOpenItem(mount: mount, path: "目录 空格/Figure 1.ai", generation: "g1")
        let second = NativeOpenItem(mount: mount, path: "linked.txt", generation: "g1")
        func status(online: Bool = false, badge: String = "pending", cached: [String: Bool]? = nil,
                    id: UUID? = nil, root: String? = nil, blocked: Bool = false, initialized: Bool = true) -> NativeOpenStatus {
            NativeOpenStatus(mountID: id ?? mount.mountID, root: root ?? mount.root, online: online,
                             initialized: initialized, identityBlocked: blocked, badges: [first.path: badge, second.path: badge], cached: cached)
        }
        try check(NativePreviewShortcut.valid([first, second]), "read-only and multiple extensions are previewable")
        for items in [[], [first, first], Array(repeating: first, count: 257), [NativeOpenItem(mount: mount, path: "../escape", generation: "g1")],
                      [NativeOpenItem(mount: mount, path: "", generation: "g1")], [NativeOpenItem(mount: mount, path: "x", generation: "")]] {
            try check(!NativePreviewShortcut.valid(items), "reject unsafe or excessive selection")
        }
        let fileNode = PreviewLocalNode(localURL: first.url, isDirectory: false)
        let folderNode = PreviewLocalNode(localURL: URL(fileURLWithPath: mount.root + "/folder"), isDirectory: true)
        func captured(_ nodes: [Any]) -> NativeOpenCapture.Result {
            NativeOpenCapture.capture(nodes, mounts: [mount], generation: { _ in "g1" })
        }
        if case .files(let items) = captured([fileNode]) { try check(items == [first], "reuse capture produces exact original namespace") }
        else { throw bridgeError("file capture failed") }
        if case .native = captured([folderNode]) { try check(true, "directory preview remains native") } else { throw bridgeError("folder intercepted") }
        if case .native = captured([PreviewLocalNode(localURL: URL(fileURLWithPath: "/tmp/unrelated.txt"), isDirectory: false)]) {
            try check(true, "non-CloudMount remains native")
        } else { throw bridgeError("unrelated intercepted") }
        if case .rejected = captured([fileNode, folderNode]) { try check(true, "mixed file/folder never falls back to connector export") }
        else { throw bridgeError("mixed selection accepted") }

        var kernel: String? = "g1"
        let document = NativePreviewItem(first, generation: { _ in kernel })
        try check(document.previewItemURL == first.url && document.previewItemTitle == "Figure 1.ai", "QL item exposes persistent URL and title")
        kernel = "g2"
        try check(document.previewItemURL == nil, "QL item withholds stale URL on remount")
        kernel = "g1"; document.available = false
        try check(document.previewItemURL == nil, "ended session cannot vend URL")
        let session = NativePreviewSession(items: [first, second], window: nil)
        try check(session.numberOfPreviewItems(in: nil) == 2, "multi-file datasource count")
        try check((session.previewPanel(nil, previewItemAt: 1) as? NativePreviewItem)?.item == second, "multi-file datasource preserves order")
        try check(session.previewPanel(nil, previewItemAt: -1) == nil && session.previewPanel(nil, previewItemAt: 2) == nil, "datasource bounds")
        try check(!session.present() && !session.isVisible, "absent source window cannot display panel")
        var endings = 0; session.onEnd = { endings += 1 }; session.close(); session.close()
        try check(endings == 1 && session.items.allSatisfy({ !$0.available }), "session end releases callbacks once and invalidates all items")

        let anchor = NSResponder(), original = NSResponder(), tail = NSResponder(), relay = NSResponder(), wrapper = NSResponder()
        anchor.nextResponder = original; original.nextResponder = tail
        let link = NativePreviewResponderLink()
        try check(link.attach(relay, after: anchor), "attach responder ahead of original controller")
        try check(anchor.nextResponder === relay && relay.nextResponder === original && original.nextResponder === tail, "original responder chain preserved")
        link.detach()
        try check(anchor.nextResponder === original && relay.nextResponder == nil, "detach restores exactly original successor")
        try check(link.attach(relay, after: anchor), "link can be reused")
        wrapper.nextResponder = relay; anchor.nextResponder = wrapper
        link.detach()
        try check(anchor.nextResponder === wrapper && wrapper.nextResponder === original, "detach preserves another component's inserted responder")
        try check(!link.attach(anchor, after: anchor), "self insertion rejected")
        original.nextResponder = anchor
        try check(!link.attach(relay, after: anchor), "existing responder cycle rejected")
        original.nextResponder = tail
        wrapper.nextResponder = original; anchor.nextResponder = original
        try check(!link.attach(original, after: anchor), "inserting existing successor cannot create cycle")
        weak var retainedSuccessor: NSResponder?
        do {
            let localAnchor = NSResponder(), localRelay = NSResponder()
            let localLink = NativePreviewResponderLink()
            do {
                let saved = NSResponder(); retainedSuccessor = saved; localAnchor.nextResponder = saved
                try check(localLink.attach(localRelay, after: localAnchor), "retain unsafe AppKit successor during splice")
            }
            try check(retainedSuccessor != nil, "saved successor retained until detach")
            // Keep the host's original owning reference alive across restoration.
            let owner = retainedSuccessor
            localLink.detach()
            try check(localAnchor.nextResponder === owner, "retained saved successor restored")
            localAnchor.nextResponder = nil
        }
        try check(retainedSuccessor == nil, "responder splice creates no retention cycle")

        // Exercise genuine ObjC callback dispatch with nil panel: no system
        // preview panel/window is created or any real UI interaction performed.
        NativePreviewControlHooks.install(on: PreviewHookChild.self)
        NativePreviewControlHooks.install(on: PreviewHookChild.self)
        let routed = PreviewHookChild(), unrelated = PreviewHookChild(), superclass = PreviewHookHost()
        let receiver = PreviewHookTarget()
        NativePreviewControlHooks.bind(routed, to: receiver)
        try check(routed.acceptsPreviewPanelControl(nil), "registered host accepts via its real ObjC selector")
        routed.beginPreviewPanelControl(nil); routed.endPreviewPanelControl(nil)
        try check(receiver.accepted == 1 && receiver.began == 1 && receiver.ended == 1 && receiver.lastOwner === routed,
                  "system-facing host callbacks route to session target exactly once")
        try check(routed.accepted == 0 && routed.began == 0 && routed.ended == 0, "registered CloudMount session bypasses host implementation")
        try check(!unrelated.acceptsPreviewPanelControl(nil), "unregistered same-class controller retains native acceptance")
        unrelated.beginPreviewPanelControl(nil); unrelated.endPreviewPanelControl(nil)
        try check(unrelated.accepted == 1 && unrelated.began == 1 && unrelated.ended == 1, "unregistered native callbacks preserved")
        try check(!superclass.acceptsPreviewPanelControl(nil), "inherited method hook does not mutate superclass")
        superclass.beginPreviewPanelControl(nil); superclass.endPreviewPanelControl(nil)
        try check(superclass.began == 1 && superclass.ended == 1, "superclass native control lifecycle preserved")
        NativePreviewControlHooks.unbind(routed, from: receiver)
        try check(!routed.acceptsPreviewPanelControl(nil) && routed.accepted == 1, "unbinding immediately restores original host behavior")
        weak var weakTarget: PreviewHookTarget?
        do {
            let temporary = PreviewHookTarget(); weakTarget = temporary
            NativePreviewControlHooks.bind(routed, to: temporary)
            try check(NativePreviewControlHooks.target(for: routed) === temporary, "bound control target visible")
        }
        try check(weakTarget == nil && NativePreviewControlHooks.target(for: routed) == nil, "associated control route cannot retain session or leak")
        let firstTarget = PreviewHookTarget(), replacementTarget = PreviewHookTarget()
        NativePreviewControlHooks.bind(routed, to: firstTarget)
        NativePreviewControlHooks.bind(routed, to: replacementTarget)
        NativePreviewControlHooks.unbind(routed, from: firstTarget)
        try check(NativePreviewControlHooks.target(for: routed) === replacementTarget, "old session cannot clear a replacement session's route")
        NativePreviewControlHooks.unbind(routed, from: replacementTarget)

        let sourceView = PreviewHookView(), concreteController = PreviewHookOverride()
        let routeTarget = PreviewHookTarget()
        let route = NativePreviewControlHooks.bindRoute([sourceView, concreteController, sourceView], to: routeTarget)
        try check(route.count == 2, "control route deduplicates actual responder and concrete controller")
        try check(sourceView.acceptsPreviewPanelControl(nil), "actual first responder claims before host controller")
        try check(concreteController.acceptsPreviewPanelControl(nil), "concrete subclass override cannot bypass route")
        concreteController.beginPreviewPanelControl(nil); concreteController.endPreviewPanelControl(nil)
        try check(routeTarget.began == 1 && routeTarget.ended == 1 && routeTarget.lastOwner === concreteController,
                  "concrete subclass routes genuine begin/end selector callbacks")
        try check(sourceView.accepted == 0 && concreteController.accepted == 0 && concreteController.began == 0,
                  "registered view and concrete controller never fall through to host callbacks")
        for owner in route { NativePreviewControlHooks.unbind(owner, from: routeTarget) }
        try check(!sourceView.acceptsPreviewPanelControl(nil) && sourceView.accepted == 1,
                  "source view native acceptance restored after end")
        try check(!concreteController.acceptsPreviewPanelControl(nil) && concreteController.accepted == 10,
                  "concrete override restored after end")
        concreteController.beginPreviewPanelControl(nil); concreteController.endPreviewPanelControl(nil)
        try check(concreteController.began == 10 && concreteController.ended == 10,
                  "concrete subclass native lifecycle retained")

        func validate(_ snapshot: NativeOpenStatus, items: [NativeOpenItem]? = nil,
                      setup: ((PreviewMockResolver) -> Void)? = nil, expected: String? = nil, cancel: Bool = false) throws {
            let resolver = PreviewMockResolver(snapshot); setup?(resolver)
            let validator = NativePreviewValidation(resolver: resolver)
            var finished = false, result: Error?, callbackMain = false
            let ticket = validator.check(items ?? [first]) { error in result = error; callbackMain = Thread.isMainThread; finished = true }
            if cancel { ticket.cancel() }
            try wait { finished }
            try check(resolver.background && callbackMain, "all status and file validation background; completion main")
            try check(resolver.applicationCalls == 0, "preview never resolves/launches an external app")
            if let expected { try check(result?.localizedDescription.contains(expected) == true, "specific failure \(expected)") }
            else { try check(result == nil && resolver.fileCalls == (items ?? [first]).count, "safe files all validated before panel") }
        }
        for badge in ["pending", "conflict", "error", "online", "ready", "downloading"] {
            try validate(status(badge: badge, cached: [first.path: true]))
        }
        try validate(status(badge: "ready"))
        try validate(status(online: true, cached: [first.path: false]))
        try validate(status(online: true), items: [first, second])
        try validate(status(badge: "ready", cached: [:]), expected: "完整缓存")
        try validate(status(cached: [first.path: false]), expected: "完整缓存")
        try validate(status(), expected: "完整缓存")
        try validate(status(online: true, id: UUID()), expected: "挂载身份")
        try validate(status(online: true, root: "/wrong"), expected: "挂载身份")
        try validate(status(online: true, blocked: true), expected: "挂载身份")
        try validate(status(online: true, initialized: false), expected: "挂载身份")
        try validate(status(online: true), setup: { $0.identity = nil }, expected: "重新挂载")
        try validate(status(online: true), setup: { r in r.afterStatus = { r.identity = "g2" } }, expected: "重新挂载")
        try validate(status(online: true), setup: { r in r.afterFile = { r.identity = "g2" } }, expected: "重新挂载")
        try validate(status(online: true), setup: { $0.fileError = bridgeError("文件不存在") }, expected: "文件不存在")
        try validate(status(online: true), setup: { $0.statusError = bridgeError("服务不可用") }, expected: "服务不可用")
        try validate(status(online: true), items: [], expected: "选择无效")
        try validate(status(online: true), expected: "已取消", cancel: true)
        let identityResolver = PreviewMockResolver(status(online: true))
        let identityCheck = NativePreviewValidation(resolver: identityResolver)
        identityResolver.identity = "g2"
        var verified = false, identityError: Error?
        identityCheck.identity([first]) { identityError = $0; verified = true }
        try wait { verified }
        try check(identityError?.localizedDescription.contains("重新挂载") == true && identityResolver.statusCalls == 0,
                  "preview completion rechecks identity without content or application access")
        print("Native preview: \(checks) checks passed; no Quick Look panel, GUI or application opened")
    }
}
