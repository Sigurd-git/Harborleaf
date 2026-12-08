import Foundation

public struct ImageReview: Codable, Sendable {
    public struct Side: Codable, Sendable {
        public let previewPNG: String
        public let width: Int
        public let height: Int
        public let format: String
        public let hasTransparency: Bool
        public let modifiedAt: Double
        public let capturedAt: String?
        public let generatedAt: String?
        public let sha256: String
    }
    public struct Bounds: Codable, Sendable { public let x: Int; public let y: Int; public let width: Int; public let height: Int }
    public let server: Side
    public let local: Side
    public let differencePNG: String
    public let changedPixels: Int
    public let totalPixels: Int
    public let compared: Bool
    public let changedBounds: Bounds?
}

public struct ImageAdvice: Codable, Equatable, Sendable {
    public enum Recommendation: String, Codable, Sendable { case keepLocal, keepRemote, undecided }
    public let recommendation: Recommendation
    public let summary: String
    public let reasons: [String]
}
