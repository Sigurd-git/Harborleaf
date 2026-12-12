import Foundation

/// Searches only the verified local catalog. No chat database, pasteboard monitoring or downloads.
package struct ArchiveSearch: Equatable, Sendable {
    package var source: ArchiveSource?
    package var media: ArchiveMedia?
    package var day: DateInterval?
    package var missingOnly: Bool
    private let terms: [String]
    private let name: String
    private let pathHint: String?
    private let calendar: Calendar

    package init(_ text: String, source: ArchiveSource? = nil, media: ArchiveMedia? = nil,
                 day: DateInterval? = nil, missingOnly: Bool = false, calendar: Calendar = .current) {
        self.source = source
        self.media = media
        self.day = day
        self.missingOnly = missingOnly
        self.calendar = calendar
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"“”‘’"))
        // A path copied from Finder or WeChat may refer to another Mac's home directory.
        let path = trimmed.hasPrefix("file://") ? (URL(string: trimmed)?.path ?? trimmed) : trimmed
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        let filename = normalized.hasPrefix("/") || normalized.contains(":/") || normalized.hasPrefix("~/")
            ? (normalized as NSString).lastPathComponent : normalized
        name = Self.fold(filename)
        pathHint = normalized.contains("/") ? Self.fold(normalized) : nil
        terms = name.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    package var isEmpty: Bool { source == nil && media == nil && day == nil && terms.isEmpty && !missingOnly }
    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    private func dates(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return "" }
        return String(format: "%04d-%02d-%02d %04d%02d%02d %04d/%02d/%02d %02d/%02d/%04d ",
                      year, month, day, year, month, day, year, month, day, month, day, year) +
            "\(year)年\(month)月\(day)日 \(year)/\(month)/\(day) \(month)/\(day)/\(year)"
    }

    func rank(_ row: ArchiveRecord) -> Int? {
        if let source, source != row.source { return nil }
        if let media, media != row.media { return nil }
        if let day, row.modified < day.start || row.modified >= day.end { return nil }
        guard !terms.isEmpty else { return 0 }
        if let pathHint, (row.paths + (row.wechatMigration?.paths ?? [])).contains(where: {
            let path = Self.fold($0)
            return pathHint == path || pathHint.hasSuffix("/" + path)
        }) { return -1 }
        let file = Self.fold(row.filename)
        if file == name { return 0 }
        if file.contains(name) { return 1 }
        let kind: String
        switch row.media {
        case .document: kind = "文件 文档 document"
        case .image: kind = "图片 照片 原图 image photo"
        case .video: kind = "视频 video"
        case .audio: kind = "音频 语音 audio"
        case .session: kind = "会话 session"
        case .resource: kind = "资源 resource"
        }
        var fields = row.paths + (row.wechatMigration?.paths ?? [])
        fields += [row.source.title, kind, row.sha256]
        if row.source == .wechat { fields.append("微信 微信附件 weixin") }
        if !row.source.isSessionSource { fields.append("附件 attachment") }
        if let session = row.session {
            fields += [session.title, session.sessionID, session.project ?? ""]
        }
        let text = Self.fold(fields.joined(separator: "\n"))
        var dateText: String?
        for term in terms where !text.contains(term) {
            guard term.contains(where: \.isNumber) else { return nil }
            if dateText == nil {
                dateText = [row.modified, row.archived, row.session?.started].compactMap { $0 }.map(dates).joined(separator: " ")
            }
            guard dateText?.contains(term) == true else { return nil }
        }
        return 2
    }

    package func results(_ rows: [ArchiveRecord]) throws -> [ArchiveRecord] {
        var matches: [(rank: Int, row: ArchiveRecord)] = []
        for row in rows {
            try Task.checkCancellation()
            if let rank = rank(row) { matches.append((rank, row)) }
        }
        return matches.sorted {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            return ($0.row.session?.started ?? $0.row.modified) > ($1.row.session?.started ?? $1.row.modified)
        }.map(\.row)
    }
}
