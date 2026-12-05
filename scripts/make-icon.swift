import AppKit
import Foundation

let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let image = NSImage(size: NSSize(width: pixels, height: pixels))
        image.lockFocus()
        let factor = CGFloat(pixels) / 1024
        let transform = NSAffineTransform(); transform.scale(by: factor); transform.concat()
        let tile = NSBezierPath(roundedRect: NSRect(x: 72, y: 72, width: 880, height: 880), xRadius: 195, yRadius: 195)
        NSGradient(starting: NSColor(red: 0.09, green: 0.69, blue: 0.68, alpha: 1), ending: NSColor(red: 0.02, green: 0.31, blue: 0.43, alpha: 1))!.draw(in: tile, angle: -70)
        let cloud = NSBezierPath()
        cloud.appendOval(in: NSRect(x: 254, y: 448, width: 260, height: 260))
        cloud.appendOval(in: NSRect(x: 402, y: 522, width: 285, height: 285))
        cloud.appendOval(in: NSRect(x: 568, y: 456, width: 228, height: 228))
        cloud.appendRoundedRect(NSRect(x: 270, y: 431, width: 515, height: 165), xRadius: 70, yRadius: 70)
        NSColor.white.withAlphaComponent(0.94).setFill(); cloud.fill()
        let drive = NSBezierPath(roundedRect: NSRect(x: 275, y: 242, width: 490, height: 178), xRadius: 44, yRadius: 44)
        NSColor.white.withAlphaComponent(0.9).setFill(); drive.fill()
        NSColor(red: 0.05, green: 0.47, blue: 0.53, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 671, y: 298, width: 35, height: 35)).fill()
        let slot = NSBezierPath(roundedRect: NSRect(x: 323, y: 303, width: 240, height: 21), xRadius: 10, yRadius: 10); slot.fill()
        image.unlockFocus()
        let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
        let filename = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(filename))
    }
}
