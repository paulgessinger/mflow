import CGtk
import Foundation
import MFlowChat
import MFlowCore

/// The conversation, and perhaps the thread in it, that a message is written for.
struct Place: Equatable {
    let channelID: String
    let rootID: String?
}

/// The message box. Return sends and Shift-Return starts a new line.
final class Composer {
    let widget: Widget
    private let view = gtk_text_view_new()!
    private let hint = label("", "dimmed")
    private let sendButton = gtk_button_new_from_icon_name("go-up-symbolic")!
    private let strip = adw_wrap_box_new()!
    private let shared: Shared
    private var files: [URL] = [] { didSet { showFiles() } }
    private var gifs: [GIF] = [] { didSet { showFiles() } }
    private var suggestions: Suggestions!
    /// How a message with the server's own emoji will look, because the box itself can only show their names.
    private let preview = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4)!
    private var previewed: [RichText] = []
    /// Set while text is put in by the app instead of the person.
    private var isFilling = false
    private var isComposingInput = false
    /// The sent message being changed, and what was being written before.
    private var editing: (post: MMPost, draft: Draft)?
    private let editBar: Widget
    private let attach = gtk_button_new_from_icon_name("mail-attachment-symbolic")!
    private let place: () -> Place?
    private let onSend: (Draft) -> Void
    /// Mattermost accepts this many files in one message.
    private let limit = 10

    /// `lastOwnPost` is what the Up key in an empty message box changes.
    init(shared: Shared, place: @escaping () -> Place?, lastOwnPost: @escaping () -> MMPost?, onSend: @escaping (Draft) -> Void) {
        self.shared = shared
        self.place = place
        self.onSend = onSend
        sendButton.styled(["suggested-action", "circular"]).aligned(nil, GTK_ALIGN_END)
        gtk_widget_set_tooltip_text(sendButton, "Send (Return)")
        gtk_widget_set_sensitive(sendButton, 0)
        gtk_text_view_set_wrap_mode(cast(view), GTK_WRAP_WORD_CHAR)
        gtk_text_view_set_accepts_tab(cast(view), 0)
        gtk_text_view_set_top_margin(cast(view), 6)
        gtk_text_view_set_bottom_margin(cast(view), 6)
        let scroller = gtk_scrolled_window_new()!.expanding()
        // A visible scroll bar would make an empty box two lines tall.
        gtk_scrolled_window_set_policy(cast(scroller), GTK_POLICY_NEVER, GTK_POLICY_EXTERNAL)
        gtk_scrolled_window_set_propagate_natural_height(cast(scroller), 1)
        gtk_scrolled_window_set_max_content_height(cast(scroller), 180)
        gtk_scrolled_window_set_child(cast(scroller), view)
        let overlay = gtk_overlay_new()!.expanding()
        gtk_overlay_set_child(cast(overlay), scroller)
        gtk_overlay_add_overlay(cast(overlay), hint.ellipsized().aligned(GTK_ALIGN_START, GTK_ALIGN_START).margins(top: 6))
        gtk_overlay_set_measure_overlay(cast(overlay), hint, 0)
        gtk_widget_set_can_target(hint, 0)
        adw_wrap_box_set_child_spacing(cast(strip), 6)
        adw_wrap_box_set_line_spacing(cast(strip), 6)
        gtk_widget_set_visible(strip, 0)
        attach.styled(["flat", "circular"]).aligned(nil, GTK_ALIGN_END)
        gtk_widget_set_tooltip_text(attach, "Attach files")
        let buffer = gtk_text_view_get_buffer(cast(view))
        let cancel = gtk_button_new_from_icon_name("window-close-symbolic")!.styled(["flat", "circular"])
        gtk_widget_set_tooltip_text(cancel, "Keep the message as it is (Escape)")
        editBar = horizontal(gtk_image_new_from_icon_name("document-edit-symbolic"), label("Editing message", "heading", "caption").expanding(), cancel, spacing: 8)
        gtk_widget_set_visible(editBar, 0)
        gtk_widget_set_visible(preview, 0)
        let line = horizontal(overlay, attach, sendButton, spacing: 6)
        widget = vertical(editBar, preview, strip, line, spacing: 6).styled(["composer"]).margins(top: 4, bottom: 14, start: 18, end: 18)
        let emoji = EmojiPicker.button(icon: "face-smile-symbolic", tooltip: "Insert an emoji or GIF", shared: shared, onGIF: { [weak self] in self?.add($0) }) { [weak self] in
            self?.insert($0)
        }.styled(["circular"]).aligned(nil, GTK_ALIGN_END)
        gtk_box_insert_child_after(cast(line), emoji, overlay)
        suggestions = Suggestions(shared: shared, view: view, area: widget, place: place) { [weak self] in self?.complete($0, replacing: $1) }

        connect(cancel, "clicked") { [weak self] in self?.stopEditing() }
        connect(attach, "clicked") { [weak self] in self?.chooseFiles() }
        connect(buffer!, "changed") { [weak self] in self?.changed() }
        connect(buffer!, "notify::cursor-position") { [weak self] in self?.suggest() }
        let focus = gtk_event_controller_focus_new()!
        connect(focus, "leave") { [weak self] in self?.suggestions.close() }
        gtk_widget_add_controller(view, focus)
        connect(view, "paste-clipboard") { [weak self] in self?.paste() }
        // While an input method is composing a character, Return belongs to it.
        connect(view, "preedit-changed") { [weak self] arguments in self?.isComposingInput = !arguments.string(1).isEmpty }
        connect(sendButton, "clicked") { [weak self] in self?.submit() }
        let keys = gtk_event_controller_key_new()!
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        connect(keys, "key-pressed") { [weak self] arguments in
            let key = arguments.uint(1)
            let modifiers = g_value_get_flags(arguments.values + 3)
            guard let self, !self.isComposingInput, modifiers & GDK_SHIFT_MASK.rawValue == 0 else { arguments.reply(false); return }
            if self.suggestions.handle(key) { arguments.reply(true); return }
            switch Int32(key) {
            case GDK_KEY_Return, GDK_KEY_KP_Enter: self.submit()
            case GDK_KEY_Escape where self.editing != nil: self.stopEditing()
            case GDK_KEY_Up where self.editing == nil && self.text.isEmpty && self.files.isEmpty && self.gifs.isEmpty:
                guard let post = lastOwnPost() else { arguments.reply(false); return }
                self.edit(post)
            default: arguments.reply(false); return
            }
            arguments.reply(true)
        }
        gtk_widget_add_controller(view, keys)
    }

    /// The unsent message. Changing a sent one puts it aside.
    var draft: Draft {
        get { editing?.draft ?? Draft(text: text, files: files, gifs: gifs) }
        set {
            editing = nil
            isFilling = true
            gtk_text_buffer_set_text(gtk_text_view_get_buffer(cast(view)), newValue.text, -1)
            isFilling = false
            suggestions.update("")
            (files, gifs) = (newValue.files, newValue.gifs)
            showMode()
        }
    }

    private func submit() {
        guard let editing else {
            let draft = draft
            guard !draft.isEmpty else { return }
            if let place = place(), let name = shared.model.announcement(among: shared.text.mentions(in: draft.text), in: place.channelID) {
                confirm(name, in: place, draft)
            } else { send(draft) }
            return
        }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !editing.post.files.isEmpty else { return }
        guard text != editing.post.message else { stopEditing(); return }
        gtk_widget_set_sensitive(widget, 0)
        whileAlive(widget) { [weak self, shared] in
            let isSaved = await shared.model.edit(editing.post, to: text)
            guard let self else { return }
            gtk_widget_set_sensitive(self.widget, 1)
            // Another conversation may have been opened in the meantime.
            guard self.editing?.post.id == editing.post.id else { return }
            if isSaved { self.stopEditing() } else { self.focus() }
        }
    }

    private func send(_ draft: Draft) {
        self.draft = Draft()
        onSend(draft)
    }

    /// Asks before a message notifies more than a handful of people, as on the Mac.
    private func confirm(_ name: String, in place: Place, _ draft: Draft) {
        gtk_widget_set_sensitive(widget, 0)
        whileAlive(widget) { [weak self, shared] in
            let members = await shared.model.memberCount(in: place.channelID)
            guard let self else { return }
            gtk_widget_set_sensitive(self.widget, 1)
            self.focus()
            // Another conversation may have been opened in the meantime.
            guard self.place() == place else { return }
            if let members, members <= 5 { self.send(draft); return }
            let dialog = adw_alert_dialog_new("Send @\(name) to \(shared.model.channel(place.channelID)?.displayName ?? "this channel")?",
                                              "It may notify \(name == "here" ? "everyone who is online" : "everyone") in this channel, which has \(members.map(String.init) ?? "an unknown number of") members.")!
            adw_alert_dialog_add_response(cast(dialog), "cancel", "Cancel")
            adw_alert_dialog_add_response(cast(dialog), "send", "Send")
            connect(dialog, "response") { [weak self] arguments in
                guard arguments.string(1) == "send", let self, self.place() == place else { return }
                self.send(draft)
            }
            adw_dialog_present(cast(dialog), self.widget)
        }
    }

    // MARK: - Changing a sent message

    func edit(_ post: MMPost) {
        let draft = draft
        self.draft = Draft(text: post.message)
        editing = (post, draft)
        showMode()
        focus()
    }

    private func stopEditing() {
        draft = draft
        focus()
    }

    private func showMode() {
        gtk_widget_set_visible(editBar, editing == nil ? 0 : 1)
        gtk_widget_set_visible(attach, editing == nil ? 1 : 0)
        gtk_button_set_icon_name(cast(sendButton), editing == nil ? "go-up-symbolic" : "object-select-symbolic")
        gtk_widget_set_tooltip_text(sendButton, editing == nil ? "Send (Return)" : "Save (Return)")
        if editing == nil { gtk_widget_remove_css_class(widget, "editing") } else { gtk_widget_add_css_class(widget, "editing") }
        changed()
    }

    private var text: String { text(beforeCursor: false) }

    private func text(beforeCursor: Bool) -> String {
        let buffer = gtk_text_view_get_buffer(cast(view))
        var start = GtkTextIter(), end = GtkTextIter()
        gtk_text_buffer_get_bounds(buffer, &start, &end)
        if beforeCursor { gtk_text_buffer_get_iter_at_mark(buffer, &end, gtk_text_buffer_get_insert(buffer)) }
        guard let text = gtk_text_buffer_get_text(buffer, &start, &end, 0) else { return "" }
        defer { g_free(text) }
        return String(cString: text)
    }

    var placeholder: String = "" { didSet { gtk_label_set_text(cast(hint), placeholder) } }

    func focus() { gtk_widget_grab_focus(view) }

    private func changed() {
        let text = text, hasFiles = !files.isEmpty || !gifs.isEmpty || editing?.post.files.isEmpty == false
        gtk_widget_set_visible(hint, text.isEmpty ? 1 : 0)
        gtk_widget_set_sensitive(sendButton, Draft(text: text).isEmpty && !hasFiles ? 0 : 1)
        showPreview(text)
    }

    // MARK: - Emoji, mentions and GIFs

    /// Puts an emoji at the cursor.
    private func insert(_ emoji: Emoji) {
        replace(0, with: emoji.glyph.isEmpty ? ":\(emoji.name): " : emoji.glyph)
        gtk_widget_grab_focus(view)
    }

    /// Finishes the name the cursor is in, of which `length` characters are before it.
    private func complete(_ name: String, replacing length: Int) {
        let after = text.unicodeScalars.dropFirst(text(beforeCursor: true).unicodeScalars.count)
        let rest = String(String.UnicodeScalarView(after)), tail = rest.prefix(while: Completion.isName)
        let next = rest.dropFirst(tail.count).first
        replace(length, after: tail.unicodeScalars.count + (next == " " ? 1 : 0), with: next == nil || next!.isWhitespace ? name + " " : name)
        gtk_widget_grab_focus(view)
    }

    /// Puts text in place of the characters around the cursor.
    private func replace(_ length: Int, after: Int = 0, with text: String) {
        let buffer = gtk_text_view_get_buffer(cast(view))
        var start = GtkTextIter(), end = GtkTextIter()
        gtk_text_buffer_get_iter_at_mark(buffer, &end, gtk_text_buffer_get_insert(buffer))
        start = end
        gtk_text_iter_backward_chars(&start, Int32(length))
        gtk_text_iter_forward_chars(&end, Int32(after))
        gtk_text_buffer_begin_user_action(buffer)
        if length + after > 0 { gtk_text_buffer_delete(buffer, &start, &end) }
        gtk_text_buffer_insert(buffer, &start, text, -1)
        gtk_text_buffer_end_user_action(buffer)
    }

    private func suggest() {
        guard !isFilling else { return }
        let text = text(beforeCursor: true)
        suggestions.update(text)
        // A complete name turns into its emoji.
        guard let typed = Completion(before: text), typed.isClosed, let glyph = shared.emoji[typed.query] else { return }
        afterLayout { [weak self] in
            if let self, self.text(beforeCursor: true) == text { self.replace(typed.length, with: glyph) }
        }
    }

    private func showPreview(_ text: String) {
        let custom = shared.model.customEmoji
        let found = !text.contains(":") ? [] : shared.text.blocks(text, custom: Set(custom.keys)).compactMap { block -> RichText? in
            switch block {
            case .text(let text), .quote(let text): text.emoji.isEmpty ? nil : text
            case .code, .gif: nil
            }
        }
        guard found != previewed else { return }
        previewed = found
        while let child = gtk_widget_get_first_child(preview) { gtk_box_remove(cast(preview), child) }
        for text in found.prefix(2) { gtk_box_append(cast(preview), shared.body(text, emoji: custom)) }
        gtk_box_append(cast(preview), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL))
        gtk_widget_set_visible(preview, found.isEmpty ? 0 : 1)
    }

    private func add(_ gif: GIF) {
        // A sent message has no place for it but its text.
        if editing != nil { replace(0, with: gif.markdown) } else if !gifs.contains(gif) { gifs.append(gif) }
        focus()
    }

    private func chip(_ gif: GIF) -> Widget {
        let picture = gtk_picture_new()!
        let width = Int32(96 * gif.ratio), holder = adw_clamp_new()!
        gtk_widget_set_size_request(picture, width, 96)
        adw_clamp_set_maximum_size(cast(holder), width)
        adw_clamp_set_tightening_threshold(cast(holder), width)
        adw_clamp_set_child(cast(holder), picture)
        gtk_widget_set_tooltip_text(picture, gif.title)
        whileAlive(picture) { [shared] in await shared.files.gif(gif.address)?.play(in: picture) }
        let remove = button(icon: "window-close-symbolic", tooltip: "Remove") { [weak self] in self?.gifs.removeAll { $0 == gif } }
        return horizontal(holder, remove.styled(["circular"]).aligned(nil, GTK_ALIGN_START), spacing: 6).styled(["attachment"])
    }

    // MARK: - Files

    private func add(_ added: [URL]) {
        guard editing == nil else { App.shared.toast("Files can only be added to a new message"); return }
        // The desktop only opens files to MFlow that were chosen in its file dialog.
        let readable = added.filter { FileManager.default.isReadableFile(atPath: $0.path) && !$0.hasDirectoryPath }
        if readable.count < added.count { App.shared.toast("MFlow has no access to this file. Use the attach button instead.") }
        let new = readable.filter { !files.contains($0) }
        if files.count + new.count > limit { App.shared.toast("A message can have up to \(limit) files") }
        files = Array((files + new).prefix(limit))
        focus()
    }

    private func showFiles() {
        while let child = gtk_widget_get_first_child(strip) { adw_wrap_box_remove(cast(strip), child) }
        for file in files { adw_wrap_box_append(cast(strip), chip(file)) }
        for gif in gifs { adw_wrap_box_append(cast(strip), chip(gif)) }
        gtk_widget_set_visible(strip, files.isEmpty && gifs.isEmpty ? 0 : 1)
        changed()
    }

    private func chip(_ file: URL) -> Widget {
        let icon = adw_bin_new()!.aligned(nil, GTK_ALIGN_CENTER)
        adw_bin_set_child(cast(icon), gtk_image_new_from_icon_name("text-x-generic-symbolic"))
        whileAlive(icon) { [shared] in
            guard let texture = await shared.files.loadLocal(file) else { return }
            let image = gtk_image_new_from_paintable(texture.pointer)!
            gtk_image_set_pixel_size(cast(image), 44)
            adw_bin_set_child(cast(icon), image)
        }
        let name = label(file.lastPathComponent).ellipsized()
        gtk_label_set_max_width_chars(cast(name), 24)
        let remove = button(icon: "window-close-symbolic", tooltip: "Remove") { [weak self] in self?.files.removeAll { $0 == file } }
        return horizontal(icon, name, remove.styled(["circular"]).aligned(nil, GTK_ALIGN_CENTER), spacing: 8).styled(["attachment"])
    }

    private func chooseFiles() {
        let dialog = gtk_file_dialog_new()!
        gtk_file_dialog_set_title(dialog, "Attach files")
        gtk_file_dialog_open_multiple(dialog, window(of: view), nil, whenReady, then { [weak self] result in
            defer { g_object_unref(cast(dialog).address) }
            guard let chosen = gtk_file_dialog_open_multiple_finish(dialog, result, nil) else { return }
            defer { g_object_unref(cast(chosen).address) }
            let files = (0..<g_list_model_get_n_items(chosen)).compactMap { index -> URL? in
                guard let file = g_list_model_get_item(chosen, index) else { return nil }
                defer { g_object_unref(file) }
                return Self.location(OpaquePointer(file))
            }
            self?.add(files)
        })
    }

    private static func location(_ file: OpaquePointer) -> URL? {
        guard let path = g_file_get_path(file) else { return nil }
        defer { g_free(path) }
        return URL(filePath: String(cString: path))
    }

    // MARK: - Pasting

    /// Takes pictures and files from the clipboard. Text is left to the text view.
    private func paste() {
        let clipboard = gtk_widget_get_clipboard(view)!
        let formats = gdk_clipboard_get_formats(clipboard)
        let text = GType(16 << 2) // G_TYPE_STRING, a macro Swift cannot import
        if gdk_content_formats_contain_gtype(formats, gdk_file_list_get_type()) != 0 {
            g_signal_stop_emission_by_name(view, "paste-clipboard")
            gdk_clipboard_read_value_async(clipboard, gdk_file_list_get_type(), G_PRIORITY_DEFAULT, nil, whenReady, then { [weak self] result in
                var found: [URL] = []
                if let value = gdk_clipboard_read_value_finish(clipboard, result, nil), let list = g_value_get_boxed(value) {
                    var item = gdk_file_list_get_files(OpaquePointer(list))
                    let first = item
                    while let current = item { found += [Self.location(OpaquePointer(current.pointee.data!))].compactMap { $0 }; item = current.pointee.next }
                    g_slist_free(first)
                }
                guard let self else { return }
                // A copied web address also looks like a list of files.
                if found.isEmpty { gtk_text_buffer_paste_clipboard(gtk_text_view_get_buffer(cast(self.view)), clipboard, nil, 1) }
                else { self.add(found) }
            })
        } else if gdk_content_formats_contain_gtype(formats, text) == 0, gdk_content_formats_contain_gtype(formats, gdk_texture_get_type()) != 0 {
            g_signal_stop_emission_by_name(view, "paste-clipboard")
            gdk_clipboard_read_texture_async(clipboard, nil, whenReady, then { [weak self] result in
                guard let texture = Texture(gdk_clipboard_read_texture_finish(clipboard, result, nil)) else {
                    App.shared.toast("The picture could not be pasted")
                    return
                }
                Task {
                    if let file = await Files.save(texture) { self?.add([file]) } else { App.shared.toast("The picture could not be pasted") }
                }
            })
        }
    }
}
