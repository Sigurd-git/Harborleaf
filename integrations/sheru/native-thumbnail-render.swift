import AppKit
import CoreGraphics
import QuickLookThumbnailing

/// Small injectable boundary: tests can supply content, icons, errors and a
/// provider that never calls back, without launching applications or a window.
protocol NativeThumbnailGenerating {
    func generate(_ request: QLThumbnailGenerator.Request,
                  completion: @escaping (CGImage?, QLThumbnailRepresentation.RepresentationType?) -> Void)
    func cancel(_ request: QLThumbnailGenerator.Request)
}

private struct NativeQuickLookThumbnailGenerator: NativeThumbnailGenerating {
    func generate(_ request: QLThumbnailGenerator.Request,
                  completion: @escaping (CGImage?, QLThumbnailRepresentation.RepresentationType?) -> Void) {
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, error in
            guard error == nil, let representation else { completion(nil, nil); return }
            completion(representation.cgImage, representation.type)
        }
    }
    func cancel(_ request: QLThumbnailGenerator.Request) { QLThumbnailGenerator.shared.cancel(request) }
}

/// A result gate closes on success, failure or timeout. Late/duplicate provider
/// callbacks cannot publish an image after cancellation or overwrite a result.
private final class NativeThumbnailResult {
    let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var finished = false
    private var value: CGImage?

    var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    var image: CGImage? { lock.lock(); defer { lock.unlock() }; return value }
    @discardableResult
    func finish(_ image: CGImage?) -> Bool {
        lock.lock()
        guard !finished else { lock.unlock(); return false }
        finished = true; value = image
        lock.unlock(); ready.signal()
        return true
    }
}

enum NativeThumbnailRenderer {
    static let maximumPixels = 512
    static let timeoutSeconds: TimeInterval = 7
    // CGPDF drawing is synchronous and has no cancellation API. Keep even
    // pathological fallback work bounded to two in-flight jobs; a caller still
    // returns at its deadline and late results are discarded. Busy callers get
    // nil, so the owning cache scheduler can retry when a worker becomes free.
    private static let permits = DispatchSemaphore(value: 2)
    private static let workers = DispatchQueue(label: "com.sigurd.cloudmount.thumbnail-render", qos: .utility, attributes: .concurrent)

    /// The caller has already verified a safe, ordinary, completely cached file
    /// URL. This renderer reads that namespace only; it never locates cache blobs.
    /// Returns nil immediately on main, invalid input, saturation or failure.
    static func render(url: URL, pixels: Int) -> NSImage? {
        render(url: url, pixels: pixels, generator: NativeQuickLookThumbnailGenerator())
    }

    /// Dependency overload is internal for tests; production always uses the
    /// real Quick Look generator, a <=7s deadline and Core Graphics fallback.
    static func render(url: URL, pixels: Int, generator: NativeThumbnailGenerating,
                       timeout: TimeInterval = timeoutSeconds, quickLookTimeout: TimeInterval = 5.5,
                       pdfFallback: @escaping (URL, Int) -> CGImage? = renderPDF) -> NSImage? {
        guard !Thread.isMainThread, url.isFileURL, pixels > 0, timeout.isFinite, timeout > 0,
              quickLookTimeout.isFinite, quickLookTimeout >= 0 else { return nil }
        let limit = min(pixels, maximumPixels)
        let duration = min(timeout, timeoutSeconds)
        let deadline = DispatchTime.now() + duration
        guard permits.wait(timeout: .now()) == .success else { return nil }
        let result = NativeThumbnailResult()
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: limit, height: limit),
                                                    scale: 1, representationTypes: .thumbnail)
        request.iconMode = false
        workers.async {
            defer { permits.signal() }
            guard !result.isFinished, DispatchTime.now() < deadline else { result.finish(nil); return }
            let quickLook = NativeThumbnailResult()
            generator.generate(request) { image, type in
                // Never substitute a type icon (or low-quality representation)
                // for file contents, even if a provider ignores request options.
                quickLook.finish(type == .thumbnail ? image : nil)
            }
            // Cover cancellation racing request submission as well as a slow
            // generate() call; cancel is safe even if completion already ran.
            guard !result.isFinished else { generator.cancel(request); return }
            let quickLookDeadline = min(deadline, DispatchTime.now() + min(quickLookTimeout, duration))
            if quickLook.ready.wait(timeout: quickLookDeadline) == .timedOut {
                quickLook.finish(nil)
                generator.cancel(request)
            }
            guard !result.isFinished, DispatchTime.now() < deadline else { result.finish(nil); return }
            if let image = quickLook.image, let fitted = fit(image, pixels: limit) {
                result.finish(fitted); return
            }
            guard let image = pdfFallback(url, limit), !result.isFinished, DispatchTime.now() < deadline else {
                result.finish(nil); return
            }
            result.finish(fit(image, pixels: limit))
        }
        if result.ready.wait(timeout: deadline) == .timedOut {
            result.finish(nil)
            // Avoid waiting for an arbitrary provider on the caller's deadline.
            DispatchQueue.global(qos: .utility).async { generator.cancel(request) }
            return nil
        }
        guard let image = result.image else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    /// Crop box is the PDF-compatible Illustrator first artboard/page boundary.
    /// getDrawingTransform handles nonzero origins and the page's own rotation.
    static func renderPDF(url: URL, pixels: Int) -> CGImage? {
        guard !Thread.isMainThread, url.isFileURL, pixels > 0,
              let document = CGPDFDocument(url as CFURL), !document.isEncrypted || document.isUnlocked,
              document.numberOfPages > 0, let page = document.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        guard box.origin.x.isFinite, box.origin.y.isFinite, box.width.isFinite, box.height.isFinite,
              box.width > 0, box.height > 0 else { return nil }
        let rotation = ((page.rotationAngle % 360) + 360) % 360
        let swapped = rotation == 90 || rotation == 270
        guard let size = fittedSize(width: swapped ? box.height : box.width,
                                    height: swapped ? box.width : box.height, pixels: pixels),
              let context = bitmap(width: size.width, height: size.height) else { return nil }
        let destination = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(destination)
        context.setAllowsAntialiasing(true)
        context.interpolationQuality = .high
        context.clip(to: destination)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: destination, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }

    static func fittedSize(width: CGFloat, height: CGFloat, pixels: Int) -> (width: Int, height: Int)? {
        guard pixels > 0, width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let limit = min(pixels, maximumPixels)
        // Divide before multiplying to avoid overflow for unusual PDF boxes.
        let longest = max(width, height)
        return (max(1, min(limit, Int((width / longest * CGFloat(limit)).rounded()))),
                max(1, min(limit, Int((height / longest * CGFloat(limit)).rounded()))))
    }

    private static func bitmap(width: Int, height: Int) -> CGContext? {
        guard (1...maximumPixels).contains(width), (1...maximumPixels).contains(height) else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private static func fit(_ image: CGImage, pixels: Int) -> CGImage? {
        let limit = min(pixels, maximumPixels)
        if image.width <= limit && image.height <= limit { return image }
        guard let size = fittedSize(width: CGFloat(image.width), height: CGFloat(image.height), pixels: limit),
              let context = bitmap(width: size.width, height: size.height) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return context.makeImage()
    }
}
