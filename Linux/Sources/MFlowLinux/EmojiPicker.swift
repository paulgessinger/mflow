import CGtk
import Foundation
import MFlowChat

/// Chooses an emoji: one used lately, any standard one, or one of the server's own. In a message also a GIF.
final class EmojiPicker {
    private enum Tab: String { case standard, custom, gifs }

    private let popover = gtk_popover_new()!
    private let search = gtk_search_entry_new()!
    private let list = gtk_string_list_new(nil)!
    private let tabs = adw_toggle_group_new()!
    private let status = gtk_stack_new()!
    private let recent = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 2)!
    /// The emoji under the pointer, large and moving.
    private let preview = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12)!
    private let shared: Shared
    private let onPick: (Emoji) -> Void
    private let onGIF: ((GIF) -> Void)?
    private var shown: [Emoji] = []

    private let columns = [vertical(spacing: 6), vertical(spacing: 6)]
    private var heights = [0.0, 0.0]
    private let gifScroller = gtk_scrolled_window_new()!
    private var gifCount = 0
    private var gifWords: String?
    private var gifLoad: Task<Void, Never>?
    private var isLoadingGIFs = false

    /// A button that opens the picker.
    static func button(icon: String, tooltip: String, shared: Shared, onGIF: ((GIF) -> Void)? = nil, onPick: @escaping (Emoji) -> Void) -> Widget {
        let button = gtk_menu_button_new()!.styled(["flat"])
        gtk_menu_button_set_icon_name(cast(button), icon)
        gtk_widget_set_tooltip_text(button, tooltip)
        createPopover(of: button) { EmojiPicker(shared: shared, onGIF: onGIF, onPick: onPick).popover }
        return button
    }

    private init(shared: Shared, onGIF: ((GIF) -> Void)?, onPick: @escaping (Emoji) -> Void) {
        self.shared = shared
        self.onGIF = onGIF
        self.onPick = onPick
        // The popover owns this object.
        connect(popover, "closed") { self.gifLoad?.cancel() }

        let factory = gtk_signal_list_item_factory_new()!
        connect(factory, "bind") { [weak self] arguments in
            let item = arguments.object(1)
            let index = Int(gtk_list_item_get_position(item))
            guard let self, self.shown.indices.contains(index) else { return }
            gtk_list_item_set_child(item, self.cell(self.shown[index]))
        }
        connect(factory, "unbind") { arguments in gtk_list_item_set_child(arguments.object(1), nil) }
        let grid = gtk_grid_view_new(cast(gtk_no_selection_new(list)), factory)!.styled(["emoji-grid"])
        gtk_grid_view_set_min_columns(cast(grid), 8)
        gtk_grid_view_set_max_columns(cast(grid), 8)
        gtk_grid_view_set_single_click_activate(cast(grid), 1)
        connect(grid, "activate") { [weak self] arguments in self?.pick(Int(arguments.uint(1))) }
        let scroller = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_policy(cast(scroller), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_child(cast(scroller), grid)
        gtk_stack_add_named(cast(status), scroller, "grid")
        gtk_stack_add_named(cast(status), label("No emoji found", "dimmed").aligned(GTK_ALIGN_CENTER, GTK_ALIGN_CENTER), "nothing")
        gtk_scrolled_window_set_policy(cast(gifScroller), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_child(cast(gifScroller), horizontal(columns[0], columns[1], spacing: 6).margins(end: 4))
        connect(gifScroller, "edge-reached") { [weak self] arguments in
            if g_value_get_enum(arguments.values + 1) == Int32(GTK_POS_BOTTOM.rawValue) { self?.loadGIFs() }
        }
        gtk_stack_add_named(cast(status), gifScroller, "gifs")
        gtk_stack_add_named(cast(status), adw_spinner_new().aligned(GTK_ALIGN_CENTER, GTK_ALIGN_CENTER), "loading")
        gtk_stack_add_named(cast(status), label("No GIFs found", "dimmed").aligned(GTK_ALIGN_CENTER, GTK_ALIGN_CENTER), "no-gifs")
        gtk_widget_set_size_request(status, 336, 260)

        let content = vertical(search, spacing: 8)
        gtk_box_set_homogeneous(cast(recent), 1)
        for emoji in recentEmoji() {
            let button = gtk_button_new()!.styled(["flat", "emoji-button"])
            gtk_button_set_child(cast(button), cell(emoji))
            connect(button, "clicked") { [weak self] in self?.pick(emoji) }
            gtk_box_append(cast(recent), button)
        }
        gtk_box_append(cast(content), recent)
        var offered: [(Tab, String)] = [(.standard, "Standard")]
        if !shared.model.customEmoji.isEmpty { offered.append((.custom, "This server")) }
        if onGIF != nil, shared.hasGIFs { offered.append((.gifs, "GIFs")) }
        if offered.count > 1 {
            for (tab, title) in offered {
                let toggle = adw_toggle_new()
                adw_toggle_set_name(toggle, tab.rawValue)
                adw_toggle_set_label(toggle, title)
                adw_toggle_group_add(cast(tabs), toggle)
            }
            connect(tabs, "notify::active-name") { [weak self] in
                guard let self else { return }
                self.fill()
                // Go on typing what to look for.
                gtk_widget_grab_focus(self.search)
            }
            gtk_box_append(cast(content), tabs)
        }
        gtk_box_append(cast(content), status)
        gtk_widget_set_size_request(preview, -1, 48)
        gtk_box_append(cast(content), preview)
        gtk_popover_set_child(cast(popover), content)
        connect(search, "search-changed") { [weak self] in self?.fill() }
        connect(search, "activate") { [weak self] in if self?.tab != .gifs { self?.pick(0) } }
        fill()
    }

    private var tab: Tab { adw_toggle_group_get_active_name(cast(tabs)).flatMap { Tab(rawValue: String(cString: $0)) } ?? .standard }
    private var searchText: String { String(cString: gtk_editable_get_text(cast(search))).trimmingCharacters(in: .whitespaces) }

    private func recentEmoji() -> [Emoji] {
        let recent = SessionStore.recentEmoji.filter { shared.emoji[$0] != nil || shared.model.customEmoji[$0] != nil }
        return (recent + EmojiTable.usual.filter { !recent.contains($0) }).prefix(8).map { name in
            shared.emoji.all.first { $0.names.contains(name) } ?? Emoji(glyph: "", names: [name])
        }
    }

    private func fill() {
        gtk_search_entry_set_placeholder_text(cast(search), tab == .gifs ? "Search GIPHY" : "Find an emoji")
        gtk_widget_set_visible(recent, tab == .gifs ? 0 : 1)
        // The space of the emoji used lately.
        gtk_widget_set_size_request(status, 336, tab == .gifs ? 302 : 260)
        if tab == .gifs { findGIFs(); return }
        gifLoad?.cancel()
        gifWords = nil
        let custom = Array(shared.model.customEmoji.keys)
        let text = searchText
        if !text.isEmpty { shown = shared.emoji.matching(text, custom: custom) }
        else if tab == .custom { shown = custom.sorted().map { Emoji(glyph: "", names: [$0]) } }
        else { shown = shared.emoji.all }
        let names = shown.map { UnsafePointer(g_strdup($0.name)) } + [nil]
        var items = names
        gtk_string_list_splice(list, 0, g_list_model_get_n_items(cast(list)), &items)
        for name in names { g_free(UnsafeMutableRawPointer(mutating: name)) }
        gtk_stack_set_visible_child_name(cast(status), shown.isEmpty ? "nothing" : "grid")
        // The one that Return picks.
        showPreview(text.isEmpty ? nil : shown.first)
    }

    private func cell(_ emoji: Emoji) -> Widget {
        let view = shared.emojiView(emoji.name, size: 24, isInList: true).styled(["emoji"]).aligned(GTK_ALIGN_CENTER, GTK_ALIGN_CENTER)
        gtk_widget_set_size_request(view, 30, 30)
        // The name appears below.
        gtk_widget_set_tooltip_text(view, nil)
        let pointer = gtk_event_controller_motion_new()!
        connect(pointer, "enter") { [weak self] in self?.showPreview(emoji) }
        gtk_widget_add_controller(view, pointer)
        return view
    }

    private func clearPreview() { while let child = gtk_widget_get_first_child(preview) { gtk_box_remove(cast(preview), child) } }

    private func showPreview(_ emoji: Emoji?) {
        clearPreview()
        guard let emoji else {
            gtk_box_append(cast(preview), label("Point at an emoji to see it larger", "dimmed", "caption").expanding().aligned(nil, GTK_ALIGN_CENTER))
            return
        }
        let picture = shared.emojiView(emoji.name, size: 44).styled(["emoji-preview"]).aligned(GTK_ALIGN_CENTER, GTK_ALIGN_CENTER)
        gtk_widget_set_size_request(picture, 48, 48)
        let names = vertical(label(":\(emoji.name):", "heading").ellipsized()).aligned(nil, GTK_ALIGN_CENTER)
        let others = emoji.names.dropFirst().map { ":\($0):" }.joined(separator: " ")
        if !others.isEmpty || emoji.glyph.isEmpty { gtk_box_append(cast(names), label(emoji.glyph.isEmpty ? "From this server" : others, "dimmed", "caption").ellipsized()) }
        gtk_box_append(cast(preview), picture)
        gtk_box_append(cast(preview), names)
    }

    private func pick(_ index: Int) { if shown.indices.contains(index) { pick(shown[index]) } }

    private func pick(_ emoji: Emoji) {
        SessionStore.noteEmoji(emoji.name)
        gtk_popover_popdown(cast(popover))
        onPick(emoji)
    }

    // MARK: - GIFs

    private func findGIFs() {
        let words = searchText
        guard words != gifWords else { return }
        let isFirst = gifWords == nil
        gifWords = words
        gifLoad?.cancel()
        isLoadingGIFs = false
        clearPreview()
        gtk_box_append(cast(preview), label("Powered by GIPHY, which receives what you search for", "dimmed", "caption").expanding().aligned(nil, GTK_ALIGN_CENTER))
        for column in columns { while let child = gtk_widget_get_first_child(column) { gtk_box_remove(cast(column), child) } }
        (heights, gifCount) = ([0, 0], 0)
        gtk_stack_set_visible_child_name(cast(status), "loading")
        // Wait for the rest of the word.
        loadGIFs(after: isFirst ? .zero : .milliseconds(350))
    }

    private func loadGIFs(after pause: Duration = .zero) {
        guard let words = gifWords, !isLoadingGIFs else { return }
        isLoadingGIFs = true
        let offset = gifCount
        gifLoad = Task { [weak self, shared] in
            if pause > .zero { try? await Task.sleep(for: pause) }
            guard !Task.isCancelled else { return }
            let found = try? await shared.gifs.find(words, from: offset)
            guard !Task.isCancelled, let self else { return }
            self.isLoadingGIFs = false
            for gif in found ?? [] { self.add(gif) }
            self.gifCount += found?.count ?? 0
            if found == nil { App.shared.toast("GIFs could not be loaded") }
            gtk_stack_set_visible_child_name(cast(self.status), self.gifCount == 0 ? "no-gifs" : "gifs")
        }
    }

    private func add(_ gif: GIF) {
        let width = 162.0, column = heights[0] <= heights[1] ? 0 : 1
        let button = gtk_button_new()!.styled(["flat", "picture"])
        gtk_widget_set_overflow(button, GTK_OVERFLOW_HIDDEN)
        gtk_widget_set_tooltip_text(button, gif.title)
        let picture = gtk_picture_new()!
        gtk_picture_set_content_fit(cast(picture), GTK_CONTENT_FIT_COVER)
        gtk_widget_set_size_request(picture, Int32(width), Int32(width / gif.ratio))
        gtk_button_set_child(cast(button), picture)
        connect(button, "clicked") { [weak self] in
            guard let self else { return }
            gtk_popover_popdown(cast(self.popover))
            self.onGIF?(gif)
        }
        heights[column] += width / gif.ratio + 6
        gtk_box_append(cast(columns[column]), button)
        whileAlive(picture) { [shared] in await shared.files.gif(gif.preview)?.play(in: picture) }
    }
}
