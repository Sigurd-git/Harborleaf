import Foundation
import HarborleafCore
import ImageIO
@preconcurrency import QuickLookThumbnailing
import UniformTypeIdentifiers

enum ArchiveGalleryThumbnail {
    static func accepts(_ row: ArchiveRecord) -> Bool {
        guard !row.isWeChatImage, let kind = kind(of: row.filename) else { return false }
        return kind.conforms(to: .image) || kind.conforms(to: .movie) || kind.conforms(to: .pdf)
    }

    static func render(_ url: URL) async throws -> Data? {
        try Task.checkCancellation()
        let image: CGImage?
        if let photo = imageThumbnail(url) {
            image = photo
        } else {
            image = await quickLookThumbnail(url)
        }
        try Task.checkCancellation()
        guard let image else { return nil }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? png as Data : nil
    }

    private static func quickLookThumbnail(_ url: URL) async -> CGImage? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 360, height: 200),
                                                   scale: 1, representationTypes: .thumbnail)
        let generator = QLThumbnailGenerator.shared
        let representation: QLThumbnailRepresentation? = await withTaskCancellationHandler {
            guard !Task.isCancelled else { return nil }
            return try? await generator.generateBestRepresentation(for: request)
        } onCancel: {
            generator.cancel(request)
        }
        return representation?.cgImage
    }

    private static func kind(of name: String) -> UTType? {
        UTType(filenameExtension: (name as NSString).pathExtension)
    }

    private static func imageThumbnail(_ url: URL) -> CGImage? {
        guard kind(of: url.lastPathComponent)?.conforms(to: .image) == true,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 360
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
