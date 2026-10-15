import AppKit

@main struct NativeNavigationTests {
    enum Location { case local(URL), remote(nodeId: String, path: String), unsupported }
    struct Provider { let id: String }
    struct Remote { let provider: Provider; let path: String }
    struct Local { let url: URL }
    static func main() throws {
        var count = 0
        func check(_ value: Bool, _ message: String) throws { guard value else { throw bridgeError(message) }; count += 1 }
        let old = NativeNavigationLocation.remote("cloudmount", "mount/old")
        let target = NativeNavigationLocation.remote("cloudmount", "mount/target")
        try check(NativeNavigationLocation(Location.remote(nodeId: "cloudmount", path: "mount/target")) == target, "parse real enum field names")
        try check(NativeNavigationLocation(Location.local(URL(fileURLWithPath: "/mount/a"))) == .local("/mount/a"), "local enum")
        try check(NativeNavigationLocation(Location.unsupported) == nil, "unknown enum")
        try check(NativeNavigationLocation.root(Remote(provider: Provider(id: "cloudmount"), path: "mount/old")) == old, "remote node")
        try check(NativeNavigationLocation.root(Local(url: URL(fileURLWithPath: "/mount/a"))) == .local("/mount/a"), "local node")
        try check(target.belongsToCloudMount(roots: []), "connector scoped")
        try check(!NativeNavigationLocation.remote("other", "mount/target").belongsToCloudMount(roots: []), "other provider untouched")
        try check(!NativeNavigationLocation.local("/mount/ab").belongsToCloudMount(roots: ["/mount/a"]), "path boundary")
        let intent = NativePasteIntent(location: target, loadGeneration: 12, clipboardGeneration: 7, started: 10)
        for t in [10.0,10.001,10.03,11,17.999] {
            try check(intent.decision(location: target, root: old, loadGeneration: 12, clipboardGeneration: 7, now: t, valid: true, loading: false) == .wait, "never paste into previous browser")
            try check(intent.decision(location: target, root: target, loadGeneration: 12, clipboardGeneration: 7, now: t, valid: true, loading: false) == .ready, "matching target becomes ready")
            try check(intent.decision(location: target, root: target, loadGeneration: 12, clipboardGeneration: 7, now: t, valid: true, loading: true) == .wait, "loading remains deferred")
        }
        for root in [old, target] {
            for changed in [11,13] {
                try check(intent.decision(location: target, root: root, loadGeneration: changed, clipboardGeneration: 7, now: 11, valid: true, loading: false) == .cancel, "generation change cancels even same pathname")
            }
            try check(intent.decision(location: old, root: root, loadGeneration: 12, clipboardGeneration: 7, now: 11, valid: true, loading: false) == .cancel, "new navigation cancels")
            try check(intent.decision(location: target, root: root, loadGeneration: 12, clipboardGeneration: 8, now: 11, valid: true, loading: false) == .cancel, "changed clipboard cancels")
            try check(intent.decision(location: target, root: root, loadGeneration: 12, clipboardGeneration: 7, now: 18, valid: true, loading: false) == .cancel, "timeout cancels")
            try check(intent.decision(location: target, root: root, loadGeneration: 12, clipboardGeneration: 7, now: 11, valid: false, loading: false) == .cancel, "invalid mount or editing cancels")
        }
        try check(intent.decision(location: nil, root: target, loadGeneration: nil, clipboardGeneration: 7, now: 11, valid: true, loading: false) == .cancel, "unknown host fails closed")
        let mount = NativeMount(mountID: UUID(), root: "/tmp/cloudmount-navigation-test", readOnly: false, state: "mounted")
        let state = NativeNavigation()
        state.remember([mount]); state.remember([])
        try check(state.roots == [mount.root], "disconnected local roots remain protected")
        state.remember([mount], generations: [mount.mountID: "G1"])
        try check(state.generations == [mount.root: "G1"], "event UUID binds authenticated generation to root")
        try check(!NativeNavigation.identitiesMatch(state.generations, current: [mount.root: "G2"]), "old G1 event rejects current replacement G2")
        try check(NativeNavigation.identitiesMatch(state.generations, current: [mount.root: "G1"]), "matching event and current identity accepted")
        state.remember([mount])
        try check(state.generations.isEmpty, "missing event generation clears previous identity without kernel fallback")
        state.remember([mount], generations: [mount.mountID: ""])
        try check(state.generations.isEmpty, "empty event generation rejected")
        state.remember([mount], generations: [UUID(): "G2"])
        try check(state.generations.isEmpty, "another UUID cannot authenticate this root")
        state.remember([mount], generations: [mount.mountID: "G1"])
        state.remember([])
        try check(state.generations.isEmpty, "disconnect clears authenticated identities")
        try check(NativeNavigation.mount(for: .remote("cloudmount", mount.mountID.uuidString + "/folder"), mounts: [mount]) == mount, "destination binds UUID")
        try check(NativeNavigation.mount(for: .remote("cloudmount", UUID().uuidString + "/folder"), mounts: [mount]) == nil, "unknown mount rejected")
        try check(!NativeNavigation.identitiesMatch([:], current: [:]), "empty snapshots never prove identity")
        try check(!NativeNavigation.identitiesMatch([mount.root: "1:2"], current: [:]), "unmounted destination rejected")
        try check(!NativeNavigation.identitiesMatch([mount.root: "1:2"], current: [mount.root: "3:4"]), "remount rejected")
        try check(NativeNavigation.identitiesMatch([mount.root: "1:2"], current: [mount.root: "1:2", "/unrelated": "3:4"]), "unrelated volume does not cancel")
        print("Native navigation: \(count) checks passed; no clipboard mutation or file operations")
    }
}
