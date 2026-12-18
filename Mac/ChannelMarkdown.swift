import HighlightSwift
import MFlowCore
import SwiftUI

enum PostAction {
    case react(String, add: Bool), save, pin, edit, delete
}

struct PostActions {
    let savedIDs: Set<String>
    let active: Bool
    let perform: @MainActor (PostAction, MMPost) -> Void
}

extension EnvironmentValues {
    @Entry var postActions: PostActions? = nil
}

struct ChannelMarkdown: View {
    @Environment(EmojiStore.self) private var emoji: EmojiStore?
    @Environment(\.profileStore) private var store
    let text: String
    var body: some View {
        if MessageInline.isEmojiOnly(text, resolvesShortcode: { name in
            EmojiSearch.unicode(for: name) != nil || emoji?.artwork(named: name) != nil
        }) {
            MessageText(source: text, size: MessageInline.largeEmojiSize)
                .font(.system(size: MessageInline.largeEmojiSize))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } else {
            markdown
        }
    }

    @ViewBuilder private var markdown: some View {
        let blocks = Self.blocks(text)
        if blocks.count == 1, case let .paragraph(paragraph) = blocks[0] {
            inline(paragraph)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    switch block {
                    case .code(let text, let language):
                        ScrollView(.horizontal) {
                            Group {
                                if let language {
                                    CodeText(text).highlightMode(.languageAliasIgnoreIllegal(language))
                                } else {
                                    Text(verbatim: text)
                                }
                            }
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                        }.background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 6))
                    case .heading(let level, let text):
                        inline(text).font(level == 1 ? .title2 : level == 2 ? .title3 : .headline).fontWeight(.semibold)
                    case .quote(let text):
                        HStack(spacing: 8) {
                            RoundedRectangle(cornerRadius: 2).fill(.tertiary).frame(width: 3)
                            inline(text).foregroundStyle(.secondary)
                        }.fixedSize(horizontal: false, vertical: true)
                    case .rule: Divider().padding(.vertical, 3)
                    case .paragraph(let text): inline(text)
                    }
                }
            }
        }
    }
    @ViewBuilder private func inline(_ text: String) -> some View {
        let message = MessageText(source: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        if text.contains("/pl/") || text.localizedCaseInsensitiveContains(".gif") {
            VStack(alignment: .leading, spacing: 4) {
                message
                if text.contains("/pl/"), let server = store?.client?.server {
                    ForEach(MessagePermalink.ids(in: text, server: server), id: \.self) { id in
                        LinkedMessagePreview(id: id)
                    }
                }
                if text.localizedCaseInsensitiveContains(".gif") {
                    let client = store?.client
                    ForEach(MessageInline.gifURLs(in: text, client: client).prefix(3), id: \.self) { url in
                        InlineGIF(url: url, client: client)
                    }
                }
            }
        } else { message }
    }
    enum Block: Equatable { case paragraph(String), heading(Int, String), quote(String), code(String, language: String?), rule }
    static func blocks(_ text: String) -> [Block] {
        var result: [Block] = []
        var lines: [String] = []
        var quote = false
        var fence: (marker: Character, length: Int, language: String?)?
        func flush() {
            guard !lines.isEmpty else { return }
            let body = lines.joined(separator: "\n")
            if let fence {
                result.append(.code(body, language: fence.language))
            } else {
                result.append(quote ? .quote(body) : .paragraph(body))
            }
            lines.removeAll(keepingCapacity: true)
        }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let marker = trimmed.first
            if let marker, marker == "`" || marker == "~" {
                let length = trimmed.prefix(while: { $0 == marker }).count
                let info = trimmed.dropFirst(length)
                if let open = fence {
                    if marker == open.marker, length >= open.length, info.isEmpty {
                        flush()
                        fence = nil
                        continue
                    }
                } else if length >= 3 {
                    flush()
                    let language = info.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).first?.lowercased()
                    fence = (marker, length, language)
                    quote = false
                    continue
                }
            }
            if fence != nil { lines.append(line); continue }
            if trimmed.isEmpty { flush(); quote = false; continue }
            let isQuote = trimmed.hasPrefix(">")
            if isQuote != quote { flush(); quote = isQuote }
            if isQuote {
                lines.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                continue
            }
            let level = trimmed.prefix(while: { $0 == "#" }).count
            if (1...6).contains(level), trimmed.dropFirst(level).first == " " {
                flush()
                result.append(.heading(level, String(trimmed.dropFirst(level + 1))))
            } else if trimmed.count >= 3, Set(trimmed).count == 1, marker == "-" || marker == "*" || marker == "_" {
                flush(); result.append(.rule)
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                let indent = line.prefix(while: { $0.isWhitespace })
                lines.append(indent + "•  " + trimmed.dropFirst(2))
            } else { lines.append(line) }
        }
        flush()
        return result
    }
}

struct InlineGIF: View {
    let url: URL
    let client: MattermostClient?
    @Environment(\.postActions) private var actions
    @State private var artwork: EmojiArtwork?

    var body: some View {
        let active = actions?.active != false
        Group {
            if let artwork, active {
                Link(destination: url) {
                    EmojiImage(artwork: artwork)
                        .frame(maxWidth: 320, maxHeight: 220)
                        .clipShape(.rect(cornerRadius: 8))
                }.buttonStyle(.plain).accessibilityLabel("Open GIF")
                    .contextMenu { CopyLinkButton(url: url) }
            } else { Color.clear.frame(height: 0) }
        }
        .task(id: active) {
            guard active, artwork == nil else { return }
            let image = try? await InlineGIFLoader.shared.load(url, client: client)
            if !Task.isCancelled { artwork = image }
        }
    }
}
