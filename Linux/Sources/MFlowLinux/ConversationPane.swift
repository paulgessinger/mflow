import CGtk
import Foundation
import MFlowChat
import MFlowCore

/// A conversation with its message box and open thread, for the main window or a window of its own.
final class ConversationPane {
    let widget: Widget
    let conversation: Conversation
    private let shared: Shared
    private let isSeparate: Bool
    private let timeline: MessageList
    private let composer: Composer
    private let thread: ThreadPane
    private let split = adw_overlay_split_view_new()!
    private let title = adw_window_title_new("MFlow", "")!
    private let banner = adw_banner_new("")!
    private let content = gtk_stack_new()!
    private let star = gtk_button_new()!.styled(["flat"])
    private let news = label("").expanding().ellipsized()
    private let newsBar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
    private var newsShow: Widget!
    private var newsRead: Widget!
    private let search = gtk_button_new_from_icon_name("edit-find-symbolic")!.styled(["flat"])
    private let detach = gtk_button_new_from_icon_name("window-new-symbolic")!.styled(["flat"])
    private var shownID: String?
    private lazy var updates = Updates<Conversation.Change> { [weak self] in self?.apply($0) }

    init(shared: Shared, isSeparate: Bool) {
        self.shared = shared
        self.isSeparate = isSeparate
        let conversation = shared.model.makeConversation()
        self.conversation = conversation
        let composer = Composer(shared: shared, place: { conversation.channelID.map { Place(channelID: $0, rootID: nil) } },
                                lastOwnPost: { conversation.lastOwnPost(inThread: false) }) { conversation.send($0.message, files: $0.files) }
        self.composer = composer
        timeline = MessageList(shared: shared, kind: .timeline, conversation: conversation,
                               onThread: { conversation.openThread($0.rootID.isEmpty ? $0.id : $0.rootID) }, onEdit: { composer.edit($0) })
        thread = ThreadPane(shared: shared, conversation: conversation)
        widget = adw_toolbar_view_new()
        // Keeps every widget below valid for as long as this object can be asked to update them.
        g_object_ref_sink(widget)
        build()
        conversation.onChange = { [weak self] in self?.changed($0) }
        showTitle()
        showConnection()
    }

    isolated deinit { g_object_unref(widget) }

    private func build() {
        let threadHeader = horizontal(
            label("Thread", "heading").expanding(),
            button(icon: "window-new-symbolic", tooltip: "Open thread in new window") { [weak self] in self?.detachThread() },
            button(icon: "window-close-symbolic", tooltip: "Close thread") { [conversation] in conversation.closeThread() }
        ).margins(top: 8, bottom: 4, start: 18, end: 8)
        adw_overlay_split_view_set_sidebar_position(cast(split), GTK_PACK_END)
        adw_overlay_split_view_set_min_sidebar_width(cast(split), 300)
        adw_overlay_split_view_set_max_sidebar_width(cast(split), 420)
        adw_overlay_split_view_set_sidebar_width_fraction(cast(split), 0.36)
        adw_overlay_split_view_set_show_sidebar(cast(split), 0)
        adw_overlay_split_view_set_sidebar(cast(split), vertical(threadHeader, thread.widget))
        adw_overlay_split_view_set_content(cast(split), vertical(timeline.widget, newsBar, composer.widget))
        newsShow = button("Show", "chip", "flat") { [conversation, timeline] in
            if conversation.excerpt == nil { conversation.showNewReplies(); return }
            timeline.followEnd()
            conversation.showNewest()
        }
        newsRead = button("Mark as Read", "chip", "flat") { [conversation] in conversation.markRepliesRead() }
        for child in [news, newsShow!, newsRead!] { gtk_box_append(cast(newsBar), child) }
        newsBar.styled(["news-bar"]).margins(top: 4, bottom: 2, start: 18, end: 18)
        gtk_widget_set_visible(newsBar, 0)
        connect(split, "notify::show-sidebar") { [weak self] in
            guard let self, adw_overlay_split_view_get_show_sidebar(cast(self.split)) == 0 else { return }
            self.conversation.closeThread()
        }

        let empty = adw_status_page_new()!
        adw_status_page_set_icon_name(cast(empty), "chat-message-new-symbolic")
        adw_status_page_set_title(cast(empty), "Choose a conversation")
        gtk_stack_add_named(cast(content), empty, "empty")
        gtk_stack_add_named(cast(content), split, "conversation")
        let header = adw_header_bar_new()!
        adw_header_bar_set_title_widget(cast(header), title)
        connect(star, "clicked") { [weak self] in if let self, let id = self.shownID { self.shared.toggleFavorite(id, over: self.widget) } }
        adw_header_bar_pack_end(cast(header), star)
        gtk_widget_set_tooltip_text(detach, "Open in new window (Ctrl+Shift+O)")
        connect(detach, "clicked") { [weak self] in self?.openInWindow() }
        if !isSeparate { adw_header_bar_pack_end(cast(header), detach) }
        gtk_widget_set_tooltip_text(search, "Search messages here (Ctrl+F)")
        connect(search, "clicked") { [weak self] in self?.searchHere() }
        adw_header_bar_pack_end(cast(header), search)
        adw_toolbar_view_add_top_bar(cast(widget), header)
        adw_toolbar_view_add_top_bar(cast(widget), banner)
        adw_toolbar_view_set_content(cast(widget), content)
    }

    /// Narrow windows show the thread over the conversation.
    var threadSplit: Widget { split }

    // MARK: - Updates

    private func changed(_ change: Conversation.Change) {
        // The message boxes must switch at once, so that nothing is sent to the wrong place.
        if change == .selection { showSelection(); return }
        if change == .thread, thread.switchThread() {
            adw_overlay_split_view_set_show_sidebar(cast(split), conversation.rootID == nil ? 0 : 1)
            if conversation.rootID != nil { thread.focus() }
        }
        updates.add(change)
    }

    private func apply(_ changes: Set<Conversation.Change>) {
        if changes.contains(.timeline), conversation.channelID != nil {
            timeline.update(conversation.timelineRows(), isLoading: conversation.isLoading, failure: conversation.failure)
            showTitle()
            showNews()
        }
        if changes.contains(.target), let target = conversation.target {
            conversation.target = nil
            timeline.reveal(target)
        }
        if changes.contains(.thread) { thread.update() }
    }

    /// Points out new replies further up, or that the newest messages are somewhere else.
    private func showNews(isLater: Bool = false) {
        let replies = conversation.newReplies, isExcerpt = conversation.excerpt != nil
        guard isExcerpt || replies > 0 else { gtk_widget_set_visible(newsBar, 0); return }
        // Replies that are on screen are about to count as read.
        if !isExcerpt, !isLater, gtk_widget_get_visible(newsBar) == 0 {
            whileAlive(newsBar) { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                self?.showNews(isLater: true)
            }
            return
        }
        gtk_label_set_text(cast(news), isExcerpt ? "These are older messages" : replies == 1 ? "1 new reply in a thread" : "\(replies) new replies in threads")
        gtk_button_set_label(cast(newsShow), isExcerpt ? "Go to Latest" : "Show")
        gtk_widget_set_visible(newsRead, isExcerpt ? 0 : 1)
        gtk_widget_set_visible(newsBar, 1)
    }

    /// Mattermost names private conversations by IDs, so only channels can be filled in.
    func searchHere() {
        let isRoom = shownID.map { !shared.model.isDirect($0) } ?? false
        shared.openSearch(isRoom ? conversation.channel.map { "in:\($0.name) " } ?? "" : "")
    }

    private func showSelection() {
        releaseDraft()
        shownID = conversation.channelID
        takeDraft()
        timeline.followEnd()
        gtk_stack_set_visible_child_name(cast(content), shownID == nil ? "empty" : "conversation")
        showTitle()
        composer.focus()
    }

    func showTitle() {
        gtk_widget_set_visible(star, shownID == nil ? 0 : 1)
        gtk_widget_set_visible(detach, shownID == nil ? 0 : 1)
        gtk_widget_set_visible(search, shownID == nil ? 0 : 1)
        guard let channel = conversation.channel else { return }
        let isRoom = channel.type != "D" && channel.type != "G"
        let name = isRoom ? "# " + channel.displayName : channel.displayName
        adw_window_title_set_title(cast(title), name)
        let team = isRoom && shared.model.teams.count > 1 ? channel.teamDisplayName : nil
        let topic = channel.header.split(separator: "\n").first.map(String.init)
        adw_window_title_set_subtitle(cast(title), [team, topic].compactMap { $0 }.joined(separator: " · "))
        composer.placeholder = "Message " + channel.displayName
        let isFavorite = shared.model.isFavorite(channel.id)
        gtk_button_set_icon_name(cast(star), isFavorite ? "starred-symbolic" : "non-starred-symbolic")
        gtk_widget_set_tooltip_text(star, isFavorite ? "Remove from favorites" : "Add to favorites")
        if isSeparate, let window = window(of: widget) { gtk_window_set_title(window, name) }
    }

    func showConnection() {
        if case .offline(let reason) = shared.model.connection {
            adw_banner_set_title(cast(banner), "Offline. " + MessageText.escape(reason))
            adw_banner_set_revealed(cast(banner), 1)
        } else { adw_banner_set_revealed(cast(banner), 0) }
    }

    // MARK: - Windows and drafts

    func openInWindow() {
        guard let shownID else { return }
        releaseDraft()
        shared.openWindow(shownID, nil)
    }

    private func detachThread() {
        guard let shownID, let root = conversation.rootID else { return }
        conversation.closeThread()
        shared.openWindow(shownID, root)
    }

    /// Hands unsent text over, so that another window can continue it.
    private func releaseDraft() {
        if let shownID { shared.drafts.keep(composer.draft, for: shownID) }
        composer.draft = Draft()
    }

    /// Picks up unsent text that another window left behind.
    func takeDraft() {
        if let shownID, composer.draft.isEmpty { composer.draft = shared.drafts.take(shownID) }
        thread.takeDraft()
    }

    func close() {
        releaseDraft()
        shownID = nil
        conversation.closeThread()
        conversation.close()
    }
}

/// The replies to one message, with their own message box.
final class ThreadPane {
    let widget: Widget
    private let shared: Shared
    private let conversation: Conversation
    private let list: MessageList
    private let composer: Composer
    private var shownID: String?

    init(shared: Shared, conversation: Conversation) {
        self.shared = shared
        self.conversation = conversation
        let composer = Composer(shared: shared, place: { conversation.channelID.map { Place(channelID: $0, rootID: conversation.rootID) } },
                                lastOwnPost: { conversation.lastOwnPost(inThread: true) }) { conversation.reply($0.message, files: $0.files) }
        self.composer = composer
        list = MessageList(shared: shared, kind: .thread, conversation: conversation, onEdit: { composer.edit($0) })
        composer.placeholder = "Reply in thread"
        widget = vertical(list.widget, composer.widget)
    }

    /// Returns whether another thread is shown now.
    func switchThread() -> Bool {
        guard conversation.rootID != shownID else { return false }
        if let shownID { shared.drafts.keep(composer.draft, for: shownID) }
        composer.draft = Draft()
        shownID = conversation.rootID
        takeDraft()
        list.followEnd()
        return true
    }

    func takeDraft() { if let shownID, composer.draft.isEmpty { composer.draft = shared.drafts.take(shownID) } }

    func update() {
        guard shownID != nil else { return }
        let rows = conversation.threadRows()
        list.update(rows, isLoading: rows.isEmpty, failure: nil)
    }

    func focus() { composer.focus() }
}

/// A window with a single conversation or thread.
final class ChatWindow {
    let window: Widget
    private let conversation: Conversation
    private let pane: ConversationPane?
    private let thread: ThreadPane?
    private let threadTitle = adw_window_title_new("Thread", "")!
    private lazy var updates = Updates<Conversation.Change> { [weak self] _ in self?.thread?.update() }
    private let shared: Shared
    private var isClosing = false

    init(shared: Shared, channelID: String, rootID: String?, onClose: @escaping () -> Void) {
        self.shared = shared
        if let rootID {
            let conversation = shared.model.makeConversation(), thread = ThreadPane(shared: shared, conversation: conversation)
            let header = adw_header_bar_new()!, view = adw_toolbar_view_new()!
            adw_header_bar_set_title_widget(cast(header), threadTitle)
            adw_toolbar_view_add_top_bar(cast(view), header)
            adw_toolbar_view_set_content(cast(view), thread.widget)
            window = App.shared.makeWindow(view, width: 520, height: 640)
            (self.conversation, self.thread, pane) = (conversation, thread, nil)
            conversation.onChange = { [weak self] change in
                guard change == .thread, let self, !self.isClosing else { return }
                if self.thread?.switchThread() == true, self.conversation.rootID == nil {
                    // The message was deleted.
                    gtk_window_close(cast(self.window))
                    return
                }
                self.updates.add(change)
            }
            conversation.showOnly(thread: rootID, in: channelID)
            thread.focus()
        } else {
            let pane = ConversationPane(shared: shared, isSeparate: true)
            window = App.shared.makeWindow(pane.widget, width: 780, height: 700)
            (conversation, self.pane, thread) = (pane.conversation, pane, nil)
            Workspace.collapse([pane.threadSplit], below: 760, in: window)
            conversation.select(channelID)
        }
        // Closes over this object, which the workspace releases in `onClose`.
        g_object_ref(window)
        connect(window, "notify::is-active") { [weak self] in
            guard let self else { return }
            self.conversation.isActive = gtk_window_is_active(cast(self.window)) != 0
        }
        connect(window, "close-request") { [weak self] arguments in
            arguments.reply(false)
            self?.finish()
            onClose()
        }
        showTitle()
        gtk_window_present(cast(window))
    }

    isolated deinit { g_object_unref(window) }

    /// Brings the window to the front with a message in view.
    func show(_ postID: String, in root: String) {
        mflow_window_present(cast(window))
        if pane != nil { conversation.show(postID, in: root) }
    }

    private func finish() {
        isClosing = true
        pane?.close()
        conversation.closeThread()
        _ = thread?.switchThread()
        conversation.close()
    }

    /// Closes the window without asking it first.
    func destroy() {
        finish()
        gtk_window_destroy(cast(window))
    }

    func showTitle() {
        pane?.showTitle()
        guard thread != nil, let channel = conversation.channel else { return }
        let name = channel.type == "D" || channel.type == "G" ? channel.displayName : "# " + channel.displayName
        adw_window_title_set_subtitle(cast(threadTitle), name)
        gtk_window_set_title(cast(window), "Thread in " + name)
    }

    func showConnection() { pane?.showConnection() }
}

#if DEBUG
extension ConversationPane {
    func previewType(_ text: String) { if conversation.rootID == nil { composer.draft = Draft(text: text) } else { thread.previewDraft = Draft(text: text) } }
    var previewDrafts: String { [composer.draft, thread.previewDraft].map { "[\($0.text) \($0.files.count)]" }.joined(separator: " ") }
    func previewScroll(_ fraction: Double) { timeline.previewScroll(fraction) }
}
extension ChatWindow {
    func previewType(_ text: String) { if let thread { thread.previewDraft = Draft(text: text) } else { pane?.previewType(text) } }
    var previewDrafts: String { pane?.previewDrafts ?? thread.map { "[\($0.previewDraft.text) \($0.previewDraft.files.count)]" } ?? "" }
}
extension ThreadPane {
    var previewDraft: Draft { get { composer.draft } set { composer.draft = newValue } }
}
#endif
