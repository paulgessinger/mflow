import CGtk
import Foundation
import MFlowChat

/// Offers emoji with their pictures, or people to mention, while ":smi" or "@le" is being typed.
final class Suggestions {
    private struct Choice {
        let name: String
        /// What it puts into the message.
        let text: String
        let title: String
        var note: String?
        let picture: () -> Widget
    }
    private let shared: Shared
    private let view: Widget
    /// What the list is attached to, around the text.
    private let area: Widget
    /// Where the message is being written.
    private let place: () -> Place?
    /// Called with the text to insert and how many characters before the cursor it replaces.
    private let onPick: (String, Int) -> Void
    private var popover: Widget?
    private var rows: [Widget] = []
    private var choices: [Choice] = []
    private var selected = 0
    /// Whether the person has moved through the list, which answers from the server must not undo.
    private var isNavigated = false
    private var completion: Completion?
    private var search: Task<Void, Never>?
    /// Where a name starts that the person closed the list for.
    private var dismissed: Int?
    private var start = 0

    init(shared: Shared, view: Widget, area: Widget, place: @escaping () -> Place?, onPick: @escaping (String, Int) -> Void) {
        self.shared = shared
        self.view = view
        self.area = area
        self.place = place
        self.onPick = onPick
    }

    /// Call after every change with the text up to the cursor.
    func update(_ text: String) {
        let new = Completion(before: text)
        guard new != completion else { return }
        completion = new
        search?.cancel()
        isNavigated = false
        guard let new, !new.isClosed else { if new == nil { dismissed = nil }; close(); return }
        start = text.unicodeScalars.count - new.length
        guard dismissed != start else { return }
        switch new.kind {
        case .emoji: show(emoji(new.query))
        case .mention: suggestPeople(new)
        }
    }

    private func emoji(_ query: String) -> [Choice] {
        shared.emoji.suggestions(query, custom: Array(shared.model.customEmoji.keys), recent: SessionStore.recentEmoji).map { [shared] emoji in
            Choice(name: emoji.name, text: emoji.glyph.isEmpty ? ":\(emoji.name):" : emoji.glyph, title: ":\(emoji.name):") {
                shared.emojiView(emoji.name, size: 20).styled(["emoji"])
            }
        }
    }

    // MARK: - People

    private func suggestPeople(_ completion: Completion) {
        guard let place = place() else { return }
        let model = shared.model, query = completion.query
        show(model.mentions(matching: query, in: place.channelID, rootID: place.rootID).map(choice))
        guard !query.isEmpty else { return }
        search = Task { [weak self] in
            // Wait for a pause in typing.
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let members = await model.findPeople(query, in: place.channelID) else { return }
            var found = model.mentions(matching: query, in: place.channelID, rootID: place.rootID, members: members)
            // A full stop is more likely the end of the sentence than the beginning of somebody else's name.
            if found.isEmpty, !query.hasSuffix(".") { found = await model.findOthers(query) }
            guard !Task.isCancelled, let self, self.completion == completion, self.dismissed != self.start else { return }
            self.show(found.map(self.choice))
        }
    }

    private func choice(_ mention: Mention) -> Choice {
        Choice(name: mention.name, text: "@" + mention.name, title: "@" + mention.name, note: mention.title == mention.name ? nil : mention.title) { [shared] in
            guard let user = mention.user else { return gtk_image_new_from_icon_name("system-users-symbolic") }
            let avatar = adw_avatar_new(24, user.displayName, 1)!
            shared.files.showAvatar(of: user, in: avatar)
            return avatar
        }
    }

    // MARK: - The list

    private func show(_ new: [Choice]) {
        guard !new.isEmpty else { close(); return }
        let chosen = isNavigated && choices.indices.contains(selected) ? choices[selected].name : nil
        let list = vertical()
        choices = new
        rows = new.enumerated().map { index, choice in
            let row = gtk_button_new()!.styled(["flat", "suggestion"])
            gtk_widget_set_can_focus(row, 0)
            let picture = choice.picture().aligned(GTK_ALIGN_CENTER, GTK_ALIGN_CENTER)
            gtk_widget_set_size_request(picture, 28, 24)
            let line = horizontal(picture, label(choice.title), spacing: 8)
            if let note = choice.note {
                let note = label(note, "dimmed").ellipsized()
                gtk_label_set_max_width_chars(cast(note), 44)
                gtk_box_append(cast(line), note)
            }
            gtk_button_set_child(cast(row), line)
            connect(row, "clicked") { [weak self] in self?.pick(index) }
            gtk_box_append(cast(list), row)
            return row
        }
        select(new.firstIndex { $0.name == chosen } ?? 0)
        if let popover { gtk_popover_set_child(cast(popover), list); return }
        let popover = gtk_popover_new()!.styled(["suggestions"])
        gtk_popover_set_autohide(cast(popover), 0)
        gtk_popover_set_has_arrow(cast(popover), 0)
        gtk_popover_set_position(cast(popover), GTK_POS_TOP)
        gtk_widget_set_can_focus(popover, 0)
        gtk_widget_set_halign(popover, GTK_ALIGN_START)
        gtk_popover_set_child(cast(popover), list)
        gtk_widget_set_parent(popover, area)
        var cursor = GdkRectangle(), x: Int32 = 0, y: Int32 = 0
        gtk_text_view_get_cursor_locations(cast(view), nil, &cursor, nil)
        gtk_text_view_buffer_to_window_coords(cast(view), GTK_TEXT_WINDOW_WIDGET, cursor.x, cursor.y, &x, &y)
        let place = position(Double(x), Double(y), in: area, from: view)
        var target = GdkRectangle(x: Int32(place.x), y: Int32(place.y), width: 1, height: cursor.height)
        gtk_popover_set_pointing_to(cast(popover), &target)
        self.popover = popover
        gtk_popover_popup(cast(popover))
    }

    func close() {
        search?.cancel()
        guard let popover else { return }
        self.popover = nil
        rows = []
        choices = []
        gtk_popover_popdown(cast(popover))
        afterLayout { gtk_widget_unparent(popover) }
    }

    private func select(_ index: Int) {
        selected = (index + rows.count) % rows.count
        for (index, row) in rows.enumerated() {
            if index == selected { gtk_widget_add_css_class(row, "selected") } else { gtk_widget_remove_css_class(row, "selected") }
        }
    }

    private func pick(_ index: Int) {
        guard let completion, choices.indices.contains(index) else { return }
        let choice = choices[index]
        dismissed = start
        close()
        if completion.kind == .emoji { SessionStore.noteEmoji(choice.name) }
        onPick(choice.text, completion.length)
    }

    /// Returns whether the key was meant for the list.
    func handle(_ key: UInt32) -> Bool {
        guard popover != nil else { return false }
        switch Int32(key) {
        case GDK_KEY_Down: isNavigated = true; select(selected + 1)
        case GDK_KEY_Up: isNavigated = true; select(selected - 1)
        case GDK_KEY_Return, GDK_KEY_KP_Enter, GDK_KEY_Tab: pick(selected)
        case GDK_KEY_Escape: dismissed = start; close()
        default: return false
        }
        return true
    }
}
