import AppKit

enum BadgeImages {
    /// Explicit RGBA bitmap representation, suitable for Finder's image transfer.
    /// Glyphs distinguish states even when their colours cannot be distinguished.
    static func image(for badge: FinderBadge) -> NSImage {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = NSSize(width: 32, height: 32)
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        // NSGraphicsContext already scales the 32-point bitmap to 64 pixels.
        // Applying a second Retina scale clips three quarters of the badge.
        let colour: NSColor
        let glyph: String
        switch badge {
        case .ready: colour = NSColor(srgbRed: 0, green: 0.45, blue: 0.32, alpha: 1); glyph = "✓"
        case .downloading: colour = NSColor(srgbRed: 0, green: 0.35, blue: 0.7, alpha: 1); glyph = "↓"
        case .online: colour = NSColor(srgbRed: 0.35, green: 0.4, blue: 0.45, alpha: 1); glyph = "☁"
        case .pending: colour = NSColor(srgbRed: 0.55, green: 0.35, blue: 0, alpha: 1); glyph = "…"
        case .conflict: colour = NSColor(srgbRed: 0.55, green: 0.25, blue: 0.6, alpha: 1); glyph = "!"
        case .error: colour = NSColor(srgbRed: 0.75, green: 0.2, blue: 0.1, alpha: 1); glyph = "×"
        }
        colour.setFill()
        NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: 32, height: 32)).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 23), .foregroundColor: NSColor.white
        ]
        let text = glyph as NSString
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: (32 - size.width) / 2, y: (32 - size.height) / 2), withAttributes: attributes)
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: 32, height: 32))
        image.addRepresentation(bitmap)
        return image
    }
}
