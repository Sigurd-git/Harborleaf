import AppKit
import ObjectiveC

private class ThumbnailReuseHost: NSCollectionViewItem {
    var reuseCount = 0
    var beforeReset: (() -> Void)?
    override func prepareForReuse() {
        reuseCount += 1; beforeReset?()
        super.prepareForReuse()
    }
}
private class ThumbnailReuseChild: ThumbnailReuseHost {}
private class ThumbnailReuseOverride: ThumbnailReuseHost {
    override func prepareForReuse() { super.prepareForReuse() }
}

@main struct ThumbnailTests {
    static func main() throws {
        var checks = 0
        func check(_ condition: Bool, _ message: String) throws {
            checks += 1
            if !condition { throw NSError(domain: message, code: 1) }
        }
        for path in ["Fig1.ai","folder/a b.AI","中文/图.ai"] { try check(NativeThumbnails.eligible(path:path,directory:false),"eligible \(path)") }
        for path in ["", "../a.ai", ".cloudmount-status.json", "a.pdf", "a.ai/b"] { try check(!NativeThumbnails.eligible(path:path,directory:false),"reject \(path)") }
        try check(!NativeThumbnails.eligible(path:"a.ai",directory:true),"no directories")
        var cache = NativeThumbnailCache()
        let image = NSImage(size:NSSize(width:32,height:16))
        cache.put("image",stamp:nil,image:image,now:0)
        try check(!cache.due("image",now:4.9) && cache.due("image",now:5),"successful refresh interval")
        cache.put("failure",stamp:nil,image:nil,now:0)
        try check(!cache.due("failure",now:29) && cache.due("failure",now:30),"failure backoff")
        cache.deferChanged("changing",now:40)
        try check(!cache.due("changing",now:41.999) && cache.due("changing",now:42),"changed file has two-second debounce")
        try check(cache.entries["changing"]?.image == nil,"changed file cannot retain old content")
        cache.deferChanged("changing",now:42)
        try check(!cache.due("changing",now:43.999) && cache.due("changing",now:44),"repeated render changes restart debounce")
        cache.put("changing",stamp:nil,image:image,now:44)
        try check(!cache.due("changing",now:48.9) && cache.due("changing",now:49),"successful render clears debounce")
        for i in 0..<150 { cache.put("\(i)",stamp:nil,image:image,now:Double(i)) }
        try check(cache.entries.count == 96 && cache.entries["0"] == nil && cache.entries["149"] != nil,"bounded oldest-used eviction")
        _ = cache.touch("54",now:1000)
        cache.put("next",stamp:nil,image:image,now:1001)
        try check(cache.entries["54"] != nil && cache.entries["55"] == nil,"recently visible survives eviction")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let file = root.appendingPathComponent("fixture.ai")
        try Data("one".utf8).write(to:file)
        let first = NativeThumbnailStamp.read(file)
        try Data("two".utf8).write(to:file,options:.atomic)
        try check(first != NativeThumbnailStamp.read(file),"same-sized replacement invalidates")
        let link = root.appendingPathComponent("link.ai")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:file)
        try check(NativeThumbnailStamp.read(link) == nil,"symlink rejected")
        let cell = NSView(frame:NSRect(x:0,y:0,width:200,height:30))
        let icon = NSImageView(frame:NSRect(x:0,y:0,width:20,height:20)); icon.alphaValue = 0.7; cell.addSubview(icon)
        let overlay = NativeThumbnailView(frame:icon.frame); cell.addSubview(overlay); overlay.attach(to:icon)
        try check(icon.alphaValue == 0 && overlay.hitTest(.zero) == nil,"original hidden without intercepting mouse")
        overlay.removeFromSuperview()
        try check(icon.alphaValue == 0.7,"original icon restored on reuse")

        func reuse(_ item: NSCollectionViewItem) {
            // Use the public ObjC selector, exactly as NSCollectionView does.
            let selector = NSSelectorFromString("prepareForReuse")
            typealias Callback = @convention(c) (AnyObject, Selector) -> Void
            let callback = unsafeBitCast(item.method(for: selector),to:Callback.self)
            callback(item,selector)
        }
        func addOverlays(_ item: NSCollectionViewItem) -> (NSImageView,NativeThumbnailView,NativeBadgeView) {
            let root = NSView(frame:NSRect(x:0,y:0,width:100,height:100))
            item.view = root
            let nested = NSView(frame:root.bounds); root.addSubview(nested)
            let icon = NSImageView(frame:NSRect(x:0,y:0,width:32,height:32)); icon.alphaValue = 0.65
            nested.addSubview(icon)
            let thumbnail = NativeThumbnailView(frame:icon.frame)
            thumbnail.identity = "previous.ai"; thumbnail.thumbnail = image
            thumbnail.toolTip = "previous.ai：内容预览"; thumbnail.setAccessibilityLabel(thumbnail.toolTip)
            thumbnail.setAccessibilityHelp("old preview help"); thumbnail.setAccessibilityElement(true)
            nested.addSubview(thumbnail); thumbnail.attach(to:icon)
            let badge = NativeBadgeView(frame:icon.frame); badge.update(state:"ready",name:"previous.ai")
            nested.addSubview(badge)
            root.setAccessibilityLabel("host item label")
            return (icon,thumbnail,badge)
        }
        let reused = ThumbnailReuseChild(), unrelated = ThumbnailReuseChild(), parent = ThumbnailReuseHost()
        let (reusedIcon,staleThumbnail,staleBadge) = addOverlays(reused)
        let (_,unrelatedThumbnail,_) = addOverlays(unrelated)
        let (_,parentThumbnail,_) = addOverlays(parent)
        try check(NativeThumbnailReuse.register(reused),"concrete inherited reuse method hooks safely")
        try check(NativeThumbnailReuse.register(reused),"repeat registration is idempotent")
        var cleanedBeforeHost = false
        reused.beforeReset = {
            cleanedBeforeHost = staleThumbnail.superview == nil && staleBadge.superview == nil && reusedIcon.alphaValue == 0.65
            reusedIcon.alphaValue = 0.9
        }
        reuse(reused)
        try check(cleanedBeforeHost && reused.reuseCount == 1,"both overlays removed and alpha restored before original callback once")
        try check(reusedIcon.alphaValue == 0.9,"host reset alpha is not overwritten after original callback")
        try check(staleThumbnail.thumbnail == nil && staleThumbnail.identity.isEmpty,"reuse releases thumbnail image and identity immediately")
        try check(staleThumbnail.toolTip == nil && staleThumbnail.accessibilityLabel() == nil && staleThumbnail.accessibilityHelp() == nil && !staleThumbnail.isAccessibilityElement(),"thumbnail stale tooltip and accessibility cleared")
        try check(staleBadge.toolTip == nil && staleBadge.accessibilityLabel() == nil && !staleBadge.isAccessibilityElement(),"badge stale tooltip and accessibility cleared")
        try check(reused.view.accessibilityLabel() == "host item label","host accessibility metadata preserved")
        reuse(unrelated); reuse(parent)
        try check(unrelated.reuseCount == 1 && unrelatedThumbnail.superview != nil,"unregistered same-class item keeps native method")
        try check(parent.reuseCount == 1 && parentThumbnail.superview != nil,"inherited hook never changes superclass")
        reuse(reused)
        try check(reused.reuseCount == 2,"reuse remains idempotent without overlays")

        let concrete = ThumbnailReuseOverride()
        let (_,concreteThumbnail,_) = addOverlays(concrete)
        try check(NativeThumbnailReuse.register(concrete),"concrete reuse override hooks safely")
        reuse(concrete)
        try check(concrete.reuseCount == 1 && concreteThumbnail.superview == nil,"concrete original callback preserved")

        let discovered = ThumbnailReuseChild()
        let (_,discoveredThumbnail,_) = addOverlays(discovered)
        // Construct the documented view -> owning controller responder route.
        discovered.view.nextResponder = discovered
        let child = NSView(); discovered.view.addSubview(child)
        NativeThumbnailReuse.register(containing:child)
        reuse(discovered)
        try check(discovered.reuseCount == 1 && discoveredThumbnail.superview == nil,"ancestor responder route discovers owning collection item")
        let nativeResponder = NSResponder(), cyclicView = NSView()
        cyclicView.nextResponder = nativeResponder; nativeResponder.nextResponder = cyclicView
        NativeThumbnailReuse.register(containing:cyclicView)
        try check(true,"cyclic unrelated responder chain terminates")
        cyclicView.nextResponder = nil; nativeResponder.nextResponder = nil
        print("Thumbnail policy: \(checks) checks passed")
    }
}
