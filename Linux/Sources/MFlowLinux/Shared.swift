import CGtk
import Foundation
import MFlowChat
import MFlowCore

/// What all windows of the signed-in workspace use together.
final class Shared {
    let model: ChatModel
    let files: Files
    let gifs: any GIFSource
    /// Whether the server lets people look for GIFs.
    private(set) var hasGIFs = false
    let emoji: EmojiTable
    let text: MessageText
    let drafts = Drafts()
    /// Opens a conversation, or only one of its threads, in a window of its own.
    var openWindow: (_ channelID: String, _ rootID: String?) -> Void = { _, _ in }
    /// Looks for messages in the main window, starting with these words.
    var openSearch: (_ terms: String) -> Void = { _ in }

    init(service: any ChatService, gifs: any GIFSource, emoji: EmojiTable) {
        model = ChatModel(service: service)
        files = Files(service: service, gifs: gifs)
        self.gifs = gifs
        self.emoji = emoji
        text = MessageText(emoji: emoji)
        Task { [weak self] in
            // Without an answer, perhaps the network is not ready yet.
            for pause in [0, 10, 60] {
                try? await Task.sleep(for: .seconds(pause))
                if await gifs.isAvailable() { self?.hasGIFs = true; return }
            }
        }
    }

    func toggleFavorite(_ channelID: String, over widget: Widget) {
        whileAlive(widget) { [model] in
            guard let change = await model.favoriteChange(channelID) else { return }
            guard let note = change.note else { await change.apply(); return }
            let dialog = adw_alert_dialog_new(model.isFavorite(channelID) ? "Remove from favorites?" : "Add to favorites?", note)!
            adw_alert_dialog_add_response(cast(dialog), "cancel", "Cancel")
            adw_alert_dialog_add_response(cast(dialog), "change", model.isFavorite(channelID) ? "Remove" : "Add")
            adw_alert_dialog_set_response_appearance(cast(dialog), "change", ADW_RESPONSE_SUGGESTED)
            connect(dialog, "response") { arguments in if arguments.string(1) == "change" { Task { await change.apply() } } }
            adw_dialog_present(cast(dialog), widget)
        }
    }

    /// A message without formatting, for notifications.
    func plainText(_ post: MMPost) -> String {
        let blocks = text.blocks(for: post, custom: Set(model.customEmoji.keys)).map { block -> String in
            switch block {
            case .code(let code): return code
            case .gif(_, let title): return title
            case .text(let text), .quote(let text):
                var plain: UnsafeMutablePointer<CChar>?
                guard pango_parse_markup(text.markup, -1, 0, nil, &plain, nil, nil) != 0, let plain else { return "" }
                defer { g_free(plain) }
                var names = text.emoji[...]
                return String(cString: plain).unicodeScalars.reduce(into: "") { result, scalar in
                    if scalar == RichText.placeholder { result += names.popFirst().map { ":\($0):" } ?? "" } else { result.unicodeScalars.append(scalar) }
                }
            }
        }
        let text = blocks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty, let file = post.files.first { return post.files.count == 1 ? file.name : "\(post.files.count) files" }
        return text.count > 300 ? text.prefix(300) + "…" : text
    }

    /// An emoji as a widget, from the font or the server.
    func emojiView(_ name: String, size: Int32, isInList: Bool = false) -> Widget {
        if emoji[name] == nil, let id = model.customEmoji[name] { return files.emoji(id, name: name, size: size, isInList: isInList) }
        return label(text.plainEmoji(name))
    }
}

/// Text and files that have not been sent yet.
struct Draft {
    var text = ""
    var files: [URL] = []
    var gifs: [GIF] = []
    var isEmpty: Bool { files.isEmpty && gifs.isEmpty && !text.contains { !$0.isWhitespace } }
    /// The text to send, with the GIFs below.
    var message: String { ([text].filter { $0.contains { !$0.isWhitespace } } + gifs.map(\.markdown)).joined(separator: "\n") }
}

/// Unsent messages of conversations and threads that no message box shows at the moment.
final class Drafts {
    private var drafts: [String: Draft] = [:]

    func take(_ place: String) -> Draft { drafts.removeValue(forKey: place) ?? Draft() }

    /// Two windows can hold a draft for the same place. Keep both.
    func keep(_ draft: Draft, for place: String) {
        guard !draft.isEmpty else { return }
        guard let other = drafts[place] else { drafts[place] = draft; return }
        drafts[place] = Draft(text: [other.text, draft.text].filter { !$0.isEmpty }.joined(separator: "\n"), files: other.files + draft.files, gifs: other.gifs + draft.gifs)
    }
}
