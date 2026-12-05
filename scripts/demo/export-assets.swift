// Exports the bitmaps the demo stage needs: Finder badges drawn by the real
// extension code, and macOS file icons. Compiled together with
// Sources/HarborleafFinder/BadgeImages.swift and FinderSnapshot.swift.
import AppKit
import UniformTypeIdentifiers

func writePNG(_ image: NSImage, pixels: Int, to url: URL) throws {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSGraphicsContext.current?.imageInterpolation = .high
    image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .copy, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    try bitmap.representation(using: .png, properties: [:])!.write(to: url)
}

@main
enum ExportAssets {
    static func main() throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for badge in FinderBadge.allCases {
            try writePNG(BadgeImages.image(for: badge), pixels: 64, to: output.appendingPathComponent("badge-\(badge.rawValue).png"))
        }
        let icons: [(String, UTType)] = [
            ("folder", .folder), ("md", UTType(filenameExtension: "md") ?? .plainText), ("pdf", .pdf),
            ("ai", UTType(filenameExtension: "ai") ?? .pdf), ("h5", UTType(filenameExtension: "h5") ?? .data),
            ("png", .png), ("csv", .commaSeparatedText), ("txt", .plainText), ("volume", .volume)
        ]
        for (name, type) in icons {
            try writePNG(NSWorkspace.shared.icon(for: type), pixels: 256, to: output.appendingPathComponent("icon-\(name).png"))
        }
        print("Exported demo assets to \(output.path)")
    }
}
