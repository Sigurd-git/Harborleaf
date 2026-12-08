import Foundation
import HarborleafCore
import SwiftUI

struct ArchiveTranscript: Identifiable, Sendable {
    struct Message: Identifiable, Sendable {
        let id: Int
        let user: Bool
        let text: String
    }

    let id: UUID
    let title: String
    let source: ArchiveSource
    let messages: [Message]
    let partial: Bool

    static func read(_ url: URL, row: ArchiveRecord) throws -> ArchiveTranscript {
        let maximum = 2 * 1_048_576
        let data = try ArchiveSessions.previewPrefix(url, bytes: maximum + 1)
        let cropped = data.count > maximum
        var lines = data.prefix(maximum).split(separator: 0x0A)
        if cropped, data[maximum - 1] != 0x0A, !lines.isEmpty { lines.removeLast() }
        var messages: [Message] = []
        var partial = cropped
        for (index, line) in lines.enumerated() {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let body = messageBody(object, source: row.source),
                  let role = body["role"] as? String, role == "user" || role == "assistant" else { continue }
            let content = body["content"]
            let text = (content as? String) ?? (content as? [[String: Any]])?.compactMap { block -> String? in
                guard let type = block["type"] as? String, ["text", "input_text", "output_text"].contains(type) else { return nil }
                return block["text"] as? String
            }.joined(separator: "\n\n") ?? ""
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("<environment_context>") else { continue }
            let excerpt = String(trimmed.prefix(24_000))
            if excerpt != trimmed { partial = true }
            messages.append(Message(id: index, user: role == "user", text: excerpt))
        }
        return ArchiveTranscript(id: row.id, title: row.session?.title ?? row.filename, source: row.source, messages: messages, partial: partial)
    }

    private static func messageBody(_ object: [String: Any], source: ArchiveSource) -> [String: Any]? {
        if source == .codex, object["type"] as? String == "response_item",
           let payload = object["payload"] as? [String: Any], [nil, "message"].contains(payload["type"] as? String) {
            return payload
        }
        if source == .codex, object["type"] as? String == "message" { return object }
        if source == .claudeCode, let type = object["type"] as? String, type == "user" || type == "assistant" {
            return object["message"] as? [String: Any]
        }
        return nil
    }
}

struct ArchiveTranscriptPreview: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.harborleafLocalizer) private var L
    @FocusState private var focused: Bool
    let transcript: ArchiveTranscript

    private func text(_ zh: String, _ en: String) -> String { L.language == .english ? en : zh }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(transcript.title).font(.title3.weight(.semibold)).lineLimit(2)
                    Text(transcript.source.title).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(text("关闭预览", "Close Preview")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if transcript.messages.isEmpty {
                ContentUnavailableView(text("这段会话暂无可预览的消息", "No messages to preview"),
                                       systemImage: "bubble.left.and.bubble.right",
                                       description: Text(text("可通过「临时打开」查看完整原件。", "Use Open Temporary Copy to see the full original.")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(transcript.messages) { message in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(message.user ? text("用户", "User") : transcript.source.title)
                                    .font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                                Text(message.text).font(.callout).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(12)
                            .background(message.user ? Theme.field : Theme.surface, in: RoundedRectangle(cornerRadius: Theme.rowRadius))
                        }
                    }
                }
            }
            if transcript.partial {
                Text(text("此处显示会话开头的消息。可通过「临时打开」查看完整原件。",
                          "This preview shows messages from the beginning. Open a temporary copy to see the full original."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(22)
        .frame(minWidth: 500, idealWidth: 650, minHeight: 360, idealHeight: 500)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.space) { dismiss(); return .handled }
    }
}
