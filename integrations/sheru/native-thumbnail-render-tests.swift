import AppKit
import CoreGraphics
import QuickLookThumbnailing

private enum ThumbnailTestError: Error { case failed(String) }

private final class MockThumbnails: NativeThumbnailGenerating {
    enum Mode { case image(CGImage, QLThumbnailRepresentation.RepresentationType), failure, silent, delayed(CGImage), duplicate(CGImage) }
    let mode: Mode
    private let lock = NSLock()
    private var requests: [QLThumbnailGenerator.Request] = []
    private var cancellations = 0
    init(_ mode: Mode) { self.mode = mode }
    var captured: [QLThumbnailGenerator.Request] { lock.lock(); defer { lock.unlock() }; return requests }
    var cancelled: Int { lock.lock(); defer { lock.unlock() }; return cancellations }
    func generate(_ request: QLThumbnailGenerator.Request,
                  completion: @escaping (CGImage?, QLThumbnailRepresentation.RepresentationType?) -> Void) {
        lock.lock(); requests.append(request); lock.unlock()
        switch mode {
        case .image(let image, let type): completion(image, type)
        case .failure: completion(nil, nil)
        case .silent: break
        case .delayed(let image): DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { completion(image, .thumbnail) }
        case .duplicate(let image): completion(image, .thumbnail); completion(nil, .icon)
        }
    }
    func cancel(_ request: QLThumbnailGenerator.Request) { lock.lock(); cancellations += 1; lock.unlock() }
}

private final class Counter {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class ThumbnailAssertions {
    private let lock = NSLock()
    private var checks = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return checks }
    func check(_ condition: Bool, _ name: String) throws {
        guard condition else { throw ThumbnailTestError.failed(name) }
        lock.lock(); checks += 1; lock.unlock()
    }
}

@main
struct NativeThumbnailRenderTests {
    static func main() throws {
        let assertions = ThumbnailAssertions()
        let check = assertions.check
        let placeholder = URL(fileURLWithPath: "/tmp/not-read-by-mock.ai")
        let mainMock = MockThumbnails(.failure)
        try check(NativeThumbnailRenderer.render(url: placeholder, pixels: 128) == nil, "production entry refuses main thread")
        try check(NativeThumbnailRenderer.render(url: placeholder, pixels: 128, generator: mainMock) == nil && mainMock.captured.isEmpty,
                  "main thread never starts provider or file I/O")
        try check(NativeThumbnailRenderer.renderPDF(url: placeholder, pixels: 128) == nil, "PDF helper also refuses main thread")

        // Blocking only our private background queue keeps AppKit's main thread
        // unblocked; no window, GUI event, installed app, or NSWorkspace call.
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        DispatchQueue(label: "com.sigurd.cloudmount.thumbnail-tests").async {
            do {
                func dimensions(_ image: NSImage?) -> (Int, Int)? {
                    guard let image, let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
                    return (bitmap.width, bitmap.height)
                }
                func colorImage(_ width: Int, _ height: Int) -> CGImage {
                    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
                    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                    return context.makeImage()!
                }
                let wide = colorImage(1200, 600)
                let nilFallback: (URL, Int) -> CGImage? = { _, _ in nil }
                for pixels in [1, 16, 128, 512, 1024, Int.max] {
                    let mock = MockThumbnails(.image(wide, .thumbnail)), fallback = Counter()
                    let output = NativeThumbnailRenderer.render(url: placeholder, pixels: pixels, generator: mock,
                        pdfFallback: { _, _ in fallback.increment(); return nil })
                    let limit = min(pixels, 512)
                    try check(dimensions(output)?.0 == limit && dimensions(output)?.1 == max(1, Int((Double(limit) / 2).rounded())), "content thumbnail preserves ratio and clamps \(pixels)")
                    try check(fallback.value == 0, "Quick Look content takes priority over PDF")
                    guard let request = mock.captured.first else { throw ThumbnailTestError.failed("request not captured") }
                    try check(request.representationTypes == .thumbnail && !request.iconMode && request.scale == 1,
                              "request explicitly asks for raw thumbnail only, at pixel scale 1")
                    try check(request.size == CGSize(width: limit, height: limit) && mock.cancelled == 0, "bounded request size and no cancellation on success")
                }
                for invalid in [0, -1, Int.min] {
                    let mock = MockThumbnails(.failure)
                    try check(NativeThumbnailRenderer.render(url: placeholder, pixels: invalid, generator: mock) == nil && mock.captured.isEmpty,
                              "reject nonpositive pixel count")
                }
                let invalidMock = MockThumbnails(.failure)
                try check(NativeThumbnailRenderer.render(url: URL(string: "https://example.invalid/a.ai")!, pixels: 64, generator: invalidMock) == nil,
                          "reject nonfile URL")
                for timeout in [Double.nan, Double.infinity, 0, -1] {
                    try check(NativeThumbnailRenderer.render(url: placeholder, pixels: 64, generator: invalidMock, timeout: timeout) == nil,
                              "reject invalid timeout")
                }
                try check(invalidMock.captured.isEmpty, "invalid inputs never reach provider")
                for type in [QLThumbnailRepresentation.RepresentationType.icon, .lowQualityThumbnail] {
                    let mock = MockThumbnails(.image(wide, type))
                    try check(NativeThumbnailRenderer.render(url: placeholder, pixels: 64, generator: mock, pdfFallback: nilFallback) == nil,
                              "never return generic icon or low-quality representation")
                }
                let duplicate = MockThumbnails(.duplicate(wide))
                try check(dimensions(NativeThumbnailRenderer.render(url: placeholder, pixels: 64, generator: duplicate, pdfFallback: nilFallback))?.0 == 64,
                          "duplicate provider callback cannot overwrite content")

                let silent = MockThumbnails(.silent)
                var started = ProcessInfo.processInfo.systemUptime
                let silentResult = NativeThumbnailRenderer.render(url: placeholder, pixels: 64, generator: silent,
                    timeout: 0.25, quickLookTimeout: 0.03, pdfFallback: nilFallback)
                try check(silentResult == nil && silent.cancelled >= 1 && ProcessInfo.processInfo.systemUptime - started < 0.4,
                          "silent provider times out and is cancelled")
                let delayed = MockThumbnails(.delayed(wide))
                let marker = colorImage(20, 40)
                let delayedResult = NativeThumbnailRenderer.render(url: placeholder, pixels: 64, generator: delayed,
                    timeout: 0.3, quickLookTimeout: 0.02, pdfFallback: { _, _ in marker })
                try check(dimensions(delayedResult)?.0 == 20 && dimensions(delayedResult)?.1 == 40 && delayed.cancelled >= 1,
                          "late Quick Look result cannot replace fallback")
                let fallbackStarted = DispatchSemaphore(value: 0), releaseFallback = DispatchSemaphore(value: 0), fallbackEnded = DispatchSemaphore(value: 0)
                started = ProcessInfo.processInfo.systemUptime
                let slow = NativeThumbnailRenderer.render(url: placeholder, pixels: 64, generator: MockThumbnails(.failure), timeout: 0.08,
                    pdfFallback: { _, _ in
                        fallbackStarted.signal(); releaseFallback.wait(); defer { fallbackEnded.signal() }; return marker
                    })
                try check(slow == nil && ProcessInfo.processInfo.systemUptime - started < 0.3, "stuck synchronous fallback cannot block caller past overall deadline")
                try check(fallbackStarted.wait(timeout: .now()) == .success, "slow fallback actually ran")
                releaseFallback.signal()
                try check(fallbackEnded.wait(timeout: .now() + 1) == .success, "release slow test fallback")

                let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("cloudmount-thumbnail-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: temporary) }
                func pdf(_ name: String, width: CGFloat, height: CGFloat, crop: CGRect? = nil, password: Bool = false) throws -> URL {
                    let url = temporary.appendingPathComponent(name)
                    var media = CGRect(x: 0, y: 0, width: width, height: height)
                    let metadata: [CFString: Any] = password ? [kCGPDFContextUserPassword: "secret", kCGPDFContextOwnerPassword: "owner"] : [:]
                    guard let context = CGContext(url as CFURL, mediaBox: &media, metadata as CFDictionary) else {
                        throw ThumbnailTestError.failed("PDF context")
                    }
                    var info: [CFString: Any] = [:]
                    if var crop {
                        info[kCGPDFContextCropBox] = Data(bytes: &crop, count: MemoryLayout<CGRect>.size)
                    }
                    context.beginPDFPage(info as CFDictionary)
                    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); context.fill(media)
                    // An asymmetric blue upper-left corner catches flipped pages.
                    context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
                    context.fill(CGRect(x: 0, y: height * 0.75, width: width * 0.25, height: height * 0.25))
                    context.endPDFPage()
                    context.beginPDFPage(nil)
                    context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1)); context.fill(media)
                    context.endPDFPage(); context.closePDF()
                    return url
                }
                func bitmap(_ image: NSImage?) -> NSBitmapImageRep? {
                    guard let image, let data = image.tiffRepresentation else { return nil }
                    return NSBitmapImageRep(data: data)
                }
                let twoPages = try pdf("two-pages.ai", width: 400, height: 200)
                let fallbackMock = MockThumbnails(.failure)
                let pdfResult = NativeThumbnailRenderer.render(url: twoPages, pixels: 128, generator: fallbackMock)
                try check(dimensions(pdfResult)?.0 == 128 && dimensions(pdfResult)?.1 == 64, "PDF-compatible AI uses first-page aspect ratio")
                guard let raster = bitmap(pdfResult), let center = raster.colorAt(x: 64, y: 32)?.usingColorSpace(.deviceRGB),
                      let corner = raster.colorAt(x: 5, y: 5)?.usingColorSpace(.deviceRGB) else { throw ThumbnailTestError.failed("raster samples") }
                try check(center.redComponent > 0.8 && center.redComponent > center.greenComponent * 2 && center.blueComponent < 0.2, "actual page-one red content, not green second page or file icon")
                try check(corner.blueComponent > 0.8 && corner.blueComponent > corner.greenComponent * 2 && corner.redComponent < 0.2, "first page orientation is upright")
                let portrait = try pdf("portrait.ai", width: 100, height: 400)
                let portraitResult = NativeThumbnailRenderer.render(url: portrait, pixels: 1024, generator: MockThumbnails(.failure))
                try check(dimensions(portraitResult)?.0 == 128 && dimensions(portraitResult)?.1 == 512, "portrait fallback stays within 512 pixels")
                let crop = try pdf("crop.ai", width: 400, height: 200, crop: CGRect(x: 50, y: 30, width: 100, height: 150))
                let cropResult = NativeThumbnailRenderer.render(url: crop, pixels: 150, generator: MockThumbnails(.failure))
                try check(dimensions(cropResult)?.0 == 100 && dimensions(cropResult)?.1 == 150, "use nonzero crop/artboard box, not media bounds")
                let encrypted = try pdf("locked.ai", width: 100, height: 100, password: true)
                try check(NativeThumbnailRenderer.render(url: encrypted, pixels: 64, generator: MockThumbnails(.failure)) == nil, "locked PDF returns nil")
                let empty = temporary.appendingPathComponent("empty.ai"), broken = temporary.appendingPathComponent("broken.ai")
                try Data().write(to: empty); try Data("%PDF-1.7\nnot a valid document".utf8).write(to: broken)
                for url in [empty, broken, temporary.appendingPathComponent("absent.ai")] {
                    try check(NativeThumbnailRenderer.render(url: url, pixels: 64, generator: MockThumbnails(.failure)) == nil,
                              "empty corrupt and missing PDF return nil")
                }
                for pair in [(Double.nan, 1.0), (1.0, Double.infinity), (0.0, 1.0), (-1.0, 1.0)] {
                    try check(NativeThumbnailRenderer.fittedSize(width: pair.0, height: pair.1, pixels: 512) == nil, "reject malformed page dimensions")
                }
                let huge = NativeThumbnailRenderer.fittedSize(width: .greatestFiniteMagnitude, height: 1, pixels: Int.max)
                try check(huge?.width == 512 && huge?.height == 1, "extreme aspect cannot overflow or allocate excessive bitmap")

                // A minimal valid PDF lets the fixture explicitly set /Rotate;
                // CGContext's PDF writer does not expose this page dictionary.
                let rotated = temporary.appendingPathComponent("rotated.ai")
                let stream = "1 0 0 rg 0 0 400 200 re f\n"
                let objects = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 200] /Rotate 90 /Resources << >> /Contents 4 0 R >>",
                    "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)endstream"]
                var pdfBytes = Data("%PDF-1.4\n".utf8), offsets = [0]
                for (index, object) in objects.enumerated() {
                    offsets.append(pdfBytes.count)
                    pdfBytes.append(Data("\(index + 1) 0 obj\n\(object)\nendobj\n".utf8))
                }
                let xref = pdfBytes.count
                pdfBytes.append(Data("xref\n0 5\n0000000000 65535 f \n".utf8))
                for offset in offsets.dropFirst() { pdfBytes.append(Data(String(format: "%010d 00000 n \n", offset).utf8)) }
                pdfBytes.append(Data("trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))
                try pdfBytes.write(to: rotated)
                let rotatedImage = NativeThumbnailRenderer.render(url: rotated, pixels: 128, generator: MockThumbnails(.failure))
                try check(dimensions(rotatedImage)?.0 == 64 && dimensions(rotatedImage)?.1 == 128, "90-degree page rotation swaps output dimensions")
                let rotatedColor = bitmap(rotatedImage)?.colorAt(x: 32, y: 64)?.usingColorSpace(.deviceRGB)
                try check((rotatedColor?.redComponent ?? 0) > 0.8, "rotated page renders content inside transformed bounds")

                // Occupy both fallback workers after their callers time out;
                // admission of a third request must fail without starting work.
                let stuckStarted = DispatchSemaphore(value: 0), releaseStuck = DispatchSemaphore(value: 0)
                let stuckEnded = DispatchSemaphore(value: 0)
                for _ in 0..<2 {
                    let image = NativeThumbnailRenderer.render(url: placeholder, pixels: 64, generator: MockThumbnails(.failure), timeout: 0.04,
                        pdfFallback: { _, _ in
                            stuckStarted.signal(); releaseStuck.wait(); defer { stuckEnded.signal() }; return marker
                        })
                    try check(image == nil && stuckStarted.wait(timeout: .now()) == .success, "occupy bounded fallback slot without holding caller")
                }
                let busyMock = MockThumbnails(.failure)
                started = ProcessInfo.processInfo.systemUptime
                let busy = NativeThumbnailRenderer.render(url: placeholder, pixels: 64, generator: busyMock)
                try check(busy == nil && busyMock.captured.isEmpty && ProcessInfo.processInfo.systemUptime - started < 0.1,
                          "third stuck render is rejected immediately; no unbounded background queue")
                releaseStuck.signal(); releaseStuck.signal()
                try check(stuckEnded.wait(timeout: .now() + 1) == .success && stuckEnded.wait(timeout: .now() + 1) == .success,
                          "release both bounded test workers")

                // Optional real renderer exercise uses an already-authorized,
                // local copy supplied by the caller, never a private cache blob.
                if CommandLine.arguments.count > 1 {
                    let source = URL(fileURLWithPath: CommandLine.arguments[1])
                    let start = ProcessInfo.processInfo.systemUptime
                    let actual = NativeThumbnailRenderer.render(url: source, pixels: 256)
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    try check(actual != nil, "real Quick Look/PDF-compatible AI produces content")
                    try check((dimensions(actual)?.0 ?? 999) <= 256 && (dimensions(actual)?.1 ?? 999) <= 256,
                              "real AI respects pixel bound")
                    if let output = actual, let cg = output.cgImage(forProposedRect: nil, context: nil, hints: nil),
                       let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                        try png.write(to: source.deletingLastPathComponent().appendingPathComponent("Fig1-thumbnail.png"))
                    }
                    print("Real AI rendered: \(dimensions(actual)!) in \(String(format: "%.3f", elapsed))s")
                }
            } catch { failure = error }
            done.signal()
        }
        // Pump main to let system Quick Look callbacks run if an optional real
        // file is supplied. The renderer itself never blocks the main thread.
        while done.wait(timeout: .now()) != .success { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01)) }
        if let failure { throw failure }
        print("Native thumbnail renderer: \(assertions.count) checks passed; no GUI or application launched")
    }
}
