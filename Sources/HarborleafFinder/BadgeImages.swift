import AppKit

enum BadgeImages {
    /// The same shapes on every surface: a coloured disc with a white symbol.
    /// Shape, not colour alone, tells the states apart.
    static func appearance(for badge: FinderBadge) -> (symbol: String, fallback: String, colour: NSColor) {
        switch badge {
        case .ready: return ("checkmark", "✓", NSColor(srgbRed: 0.16, green: 0.65, blue: 0.33, alpha: 1))
        case .downloading: return ("arrow.down", "↓", NSColor(srgbRed: 0.04, green: 0.48, blue: 0.96, alpha: 1))
        case .online: return ("icloud.fill", "☁", NSColor(srgbRed: 0.36, green: 0.55, blue: 0.66, alpha: 1))
        case .pending: return ("arrow.triangle.2.circlepath", "…", NSColor(srgbRed: 0.04, green: 0.48, blue: 0.96, alpha: 1))
        case .conflict: return ("exclamationmark", "!", NSColor(srgbRed: 0.93, green: 0.55, blue: 0.05, alpha: 1))
        case .error: return ("xmark", "×", NSColor(srgbRed: 0.86, green: 0.2, blue: 0.16, alpha: 1))
        }
    }

    /// Explicit RGBA bitmap representation, suitable for Finder's image transfer.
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
        let look = Self.appearance(for: badge)
        // A white rim keeps the disc legible on dark and busy icons.
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: 32, height: 32)).fill()
        look.colour.setFill()
        NSBezierPath(ovalIn: NSRect(x: 2, y: 2, width: 28, height: 28)).fill()
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .heavy)
            .applying(.init(paletteColors: [.white]))
        if let symbol = NSImage(systemSymbolName: look.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration), symbol.size.width > 0, symbol.size.height > 0 {
            // Fit inside the disc without distorting the symbol's proportions.
            let scale = min(18 / symbol.size.width, 18 / symbol.size.height, 1.4)
            let size = NSSize(width: symbol.size.width * scale, height: symbol.size.height * scale)
            symbol.draw(in: NSRect(x: (32 - size.width) / 2, y: (32 - size.height) / 2,
                                   width: size.width, height: size.height),
                        from: .zero, operation: .sourceOver, fraction: 1)
        } else {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: 20), .foregroundColor: NSColor.white
            ]
            let text = look.fallback as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: (32 - size.width) / 2, y: (32 - size.height) / 2), withAttributes: attributes)
        }
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: 32, height: 32))
        image.addRepresentation(bitmap)
        return image
    }
}
