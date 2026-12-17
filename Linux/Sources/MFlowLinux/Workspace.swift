import CGtk
import Foundation
import MFlowChat
import MFlowCore

/// The signed-in main window: the sidebar with a conversation or a collection of messages, and the windows opened from it.
final class Workspace {
    enum Page: String { case conversation, inbox, saved, search }
    let widget: Widget
    let shared: Shared
    var model: ChatModel { shared.model }
    var conversation: Conversation { pane.conversation }
    private let pane: ConversationPane
    private let filter = gtk_search_entry_new()!
    private let split = adw_navigation_split_view_new()!
    private let content = gtk_stack_new()!
    private let teamButton = gtk_menu_button_new()!
    private lazy var teamList = TeamList(files: shared.files) { [weak self] in self?.showTeam($0) }
    private let account = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10)!
    private lazy var inbox = makeCollection(.inbox)
    private lazy var saved = makeCollection(.saved)
    private lazy var found = makeCollection(.search)
    private let searchEntry = gtk_search_entry_new()!
    private let readAll = gtk_button_new_from_icon_name("mail-read-symbolic")!
    private let desktop: Desktop
    /// Menus in the sidebar belong to this box, so they outlive the row they were opened on.
    private let sidebarArea = vertical()
    private lazy var sidebar = KeyedList<SidebarRow>(
        selects: true,
        isSelectable: { if case .header = $0 { false } else { true } },
        onSelect: { [weak self] row in
            switch row {
            case .inbox: self?.showInbox()
            case .saved: self?.showSaved()
            case .search(let terms): self?.showSearch(terms)
            case .item(let item): self?.open(item.id)
            case .header: break
            }
        },
        make: { [weak self] in self?.makeSidebarRow($0) ?? label("") })
    private lazy var updates = Updates<ChatModel.Change> { [weak self] in self?.apply($0) }
    private var windows: [String: ChatWindow] = [:]
    private var page = Page.conversation
    /// Whether the main window has the person's attention.
    var isActive = false { didSet { updateActivity() } }
    /// Called after a separate window closes.
    var onWindowClosed: () -> Void = {}

    init(service: any ChatService, gifs: any GIFSource, emoji: EmojiTable, desktop: Desktop) {
        self.desktop = desktop
        shared = Shared(service: service, gifs: gifs, emoji: emoji)
        pane = ConversationPane(shared: shared, isSeparate: false)
        widget = split
        // Keeps every widget below valid for as long as this object can be asked to update them.
        g_object_ref_sink(widget)
        shared.openWindow = { [weak self] in self?.openWindow($0, $1) }
        shared.openSearch = { [weak self] in self?.showSearch($0) }
        model.teamID = SessionStore.lastTeam
        build()
        model.onNotice = { [shared] in desktop.notify($0, text: shared.plainText($0.post)) }
        model.onNoticeSeen = { desktop.withdraw($0) }
        model.onChange = { [weak self] in self?.updates.add($0) }
        model.onProblem = { App.shared.toast($0) }
        model.start()
        showAccount()
    }

    func close() {
        for window in windows.values { window.destroy() }
        windows = [:]
        // Answers to earlier requests may still arrive.
        model.onChange = { _ in }
        model.onNotice = { _ in }
        desktop.withdrawAll()
        desktop.showCount(0, hasNews: false)
        App.shared.showCount(0)
        pane.close()
        model.stop()
        shared.files.removeAll()
    }

    isolated deinit { g_object_unref(widget) }

    // MARK: - Layout

    private func build() {
        let sidebarView = adw_toolbar_view_new()!
        let sidebarHeader = adw_header_bar_new()!
        let menu = gtk_menu_button_new()!
        gtk_menu_button_set_icon_name(cast(menu), "open-menu-symbolic")
        gtk_widget_set_tooltip_text(menu, "Main menu")
        gtk_menu_button_set_menu_model(cast(menu), App.shared.menu)
        adw_header_bar_pack_end(cast(sidebarHeader), menu)
        adw_header_bar_pack_end(cast(sidebarHeader), button(icon: "edit-find-symbolic", tooltip: "Search all messages (Ctrl+Shift+F)") { [weak self] in self?.showSearch("") })
        adw_header_bar_set_show_title(cast(sidebarHeader), 0)
        gtk_menu_button_set_popover(cast(teamButton), teamList.popover)
        connect(teamList.popover, "show") { [weak self] in if let self { self.teamList.show(self.model.teams, selected: self.model.selectedTeam?.id) } }
        gtk_widget_set_tooltip_text(teamButton, "Switch team (Ctrl+Shift+T)")
        adw_header_bar_pack_start(cast(sidebarHeader), teamButton.styled(["flat", "team-button"]))
        showTeamButton()
        gtk_search_entry_set_placeholder_text(cast(filter), "Find a conversation (Ctrl+K)")
        adw_toolbar_view_add_top_bar(cast(sidebarView), sidebarHeader)
        adw_toolbar_view_add_top_bar(cast(sidebarView), filter.margins(top: 2, bottom: 8, start: 12, end: 12))
        let scroller = gtk_scrolled_window_new()!.expanding(true, true)
        gtk_scrolled_window_set_policy(cast(scroller), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_child(cast(scroller), sidebar.widget.styled(["navigation-sidebar", "sidebar-list"]))
        gtk_box_append(cast(sidebarArea), scroller)
        adw_toolbar_view_set_content(cast(sidebarView), sidebarArea)
        adw_toolbar_view_add_bottom_bar(cast(sidebarView), account.margins(top: 8, bottom: 10, start: 14, end: 14))
        connect(filter, "search-changed") { [weak self] in self?.updates.add(.sidebar) }
        connect(filter, "activate") { [weak self] in
            guard let self, !self.filterText.isEmpty else { return }
            // The first conversation, or a search when none has that name.
            switch self.model.sidebar(matching: self.filterText).first {
            case .item(let item): self.open(item.id)
            case .search(let terms): self.showSearch(terms)
            default: break
            }
        }
        connect(filter, "stop-search") { [weak self] in self?.clearFilter() }

        gtk_stack_add_named(cast(content), pane.widget, Page.conversation.rawValue)
        connect(readAll, "clicked") { [model] in model.markInboxRead() }
        gtk_widget_set_tooltip_text(readAll, "Mark everything as read")
        addPage(.inbox, adw_window_title_new("Inbox", "Everything new that is for you"), inbox, readAll.styled(["flat"]))
        addPage(.saved, adw_window_title_new("Saved", "Only you can see these"), saved)
        gtk_search_entry_set_placeholder_text(cast(searchEntry), "Search messages and press Return")
        let searchBox = adw_clamp_new()!.expanding()
        adw_clamp_set_maximum_size(cast(searchBox), 420)
        adw_clamp_set_child(cast(searchBox), searchEntry)
        connect(searchEntry, "activate") { [weak self] in self?.search() }
        addPage(.search, searchBox, found)

        adw_navigation_split_view_set_sidebar(cast(split), cast(adw_navigation_page_new(sidebarView, "MFlow")!))
        adw_navigation_split_view_set_content(cast(split), cast(adw_navigation_page_new(content, "Conversation")!))
        adw_navigation_split_view_set_min_sidebar_width(cast(split), 240)
        adw_navigation_split_view_set_max_sidebar_width(cast(split), 320)
    }

    private func addPage(_ page: Page, _ title: Widget, _ list: MessageList, _ action: Widget? = nil) {
        let view = adw_toolbar_view_new()!, header = adw_header_bar_new()!
        adw_header_bar_set_title_widget(cast(header), title)
        if let action { adw_header_bar_pack_end(cast(header), action) }
        adw_toolbar_view_add_top_bar(cast(view), header)
        adw_toolbar_view_set_content(cast(view), list.widget)
        gtk_stack_add_named(cast(content), view, page.rawValue)
    }

    private func makeCollection(_ kind: MessageList.Kind) -> MessageList {
        MessageList(shared: shared, kind: kind, onThread: { [weak self] post in
            self?.open(post.channelID)
            self?.conversation.openThread(post.rootID.isEmpty ? post.id : post.rootID)
        }, onShow: { [weak self] in self?.showMessage($0.postID, in: $0.rootID, of: $0.channelID) })
    }

    /// Narrow windows show one pane at a time.
    func addBreakpoints(to window: Widget) {
        Self.collapse([pane.threadSplit], below: 1000, in: window)
        Self.collapse([split, pane.threadSplit], below: 680, in: window)
    }

    static func collapse(_ splits: [Widget], below width: Int, in window: Widget) {
        let breakpoint = adw_breakpoint_new(adw_breakpoint_condition_parse("max-width: \(width)sp"))
        var value = GValue()
        g_value_init(&value, GType(5 << 2)) // G_TYPE_BOOLEAN, a macro Swift cannot import
        g_value_set_boolean(&value, 1)
        for split in splits { adw_breakpoint_add_setter(breakpoint, cast(split), "collapsed", &value) }
        adw_application_window_add_breakpoint(cast(window), breakpoint)
    }

    // MARK: - Updates

    private func apply(_ changes: Set<ChatModel.Change>) {
        if changes.contains(.sidebar) {
            showSidebar()
            showTeamButton()
            pane.showTitle()
            for window in windows.values { window.showTitle() }
        }
        if changes.contains(.connection) {
            pane.showConnection()
            for window in windows.values { window.showConnection() }
        }
        if changes.contains(.sidebar) {
            desktop.showCount(model.inboxCount, hasNews: model.hasNews)
            App.shared.showCount(model.inboxCount)
            if page == .inbox { Task { [model] in await model.loadInbox() } }
        }
        // Names and pictures may have arrived, so the collection on screen follows every change.
        updatePage()
        showAccount()
    }

    private func updatePage() {
        switch page {
        case .conversation: break
        case .inbox:
            let rows = model.inboxRows()
            inbox.update(rows, isLoading: model.isLoadingInbox || rows.isEmpty && model.inboxCount > 0 && model.inboxFailure == nil, failure: model.inboxFailure)
            gtk_widget_set_visible(readAll, rows.isEmpty ? 0 : 1)
        case .saved: saved.update(model.savedRows(), isLoading: model.isLoadingSaved, failure: nil)
        case .search: found.update(model.searchRows(), isLoading: model.isSearching, failure: model.searchFailure)
        }
    }

    private func showSidebar() {
        sidebar.update(model.sidebar(matching: filterText, open: conversation), selected: page == .conversation ? conversation.channelID : page.rawValue)
    }

    private func updateActivity() { conversation.isActive = isActive && page == .conversation }

    private func showAccount() {
        while let child = gtk_widget_get_first_child(account) { gtk_box_remove(cast(account), child) }
        let state = switch model.connection { case .live: "Connected"; case .connecting: "Connecting…"; case .offline: "Offline" }
        let name = model.me?.displayName ?? "MFlow"
        let avatar = adw_avatar_new(30, name, 1)!
        if let me = model.me { shared.files.showAvatar(of: me, in: avatar) }
        gtk_box_append(cast(account), avatar)
        gtk_box_append(cast(account), vertical(label(name, "heading").ellipsized(), label(state, "dimmed", "caption")))
    }

    // MARK: - Opening

    func open(_ channelID: String) {
        show(.conversation)
        conversation.select(channelID)
        clearFilter()
    }

    /// Opens a conversation at one of its messages, in its own window if it has one.
    func showMessage(_ postID: String, in root: String, of channelID: String) {
        if let window = windows[root] ?? windows[channelID] { window.show(postID, in: root); return }
        open(channelID)
        conversation.show(postID, in: root)
    }

    func showInbox() {
        show(.inbox)
        updatePage()
        Task { [model] in await model.loadInbox() }
    }

    func showSaved() {
        show(.saved)
        updatePage()
        Task { [model] in await model.reloadSaved() }
    }

    /// Goes to the search page and starts looking unless there is only a place to look in.
    func showSearch(_ terms: String) {
        App.shared.present()
        show(.search)
        clearFilter()
        if !terms.isEmpty || model.searchTerms.isEmpty { gtk_editable_set_text(cast(searchEntry), terms) }
        updatePage()
        gtk_widget_grab_focus(searchEntry)
        if terms.isEmpty { gtk_editable_select_region(cast(searchEntry), 0, -1) } else { gtk_editable_set_position(cast(searchEntry), -1) }
        if !terms.isEmpty, !terms.hasSuffix(" ") { search() }
    }

    func searchHere() { if page == .conversation { pane.searchHere() } else { showSearch("") } }

    private func search() {
        let terms = String(cString: gtk_editable_get_text(cast(searchEntry)))
        Task { [model] in await model.search(terms) }
    }

    private func show(_ page: Page) {
        self.page = page
        if page != .conversation { conversation.moveOn() }
        gtk_stack_set_visible_child_name(cast(content), page.rawValue)
        adw_navigation_split_view_set_show_content(cast(split), 1)
        updateActivity()
        updates.add(.sidebar)
    }

    var hasWindows: Bool { !windows.isEmpty }
    func hasWindow(for root: String, of channelID: String) -> Bool { windows[root] != nil || windows[channelID] != nil }

    func openWindow(_ channelID: String, _ rootID: String?) {
        let place = rootID ?? channelID
        if let open = windows[place] { gtk_window_present(cast(open.window)); return }
        windows[place] = ChatWindow(shared: shared, channelID: channelID, rootID: rootID) { [weak self] in
            guard let self else { return }
            // Let GTK finish with the window before its Swift side goes away.
            let closed = self.windows.removeValue(forKey: place)
            afterLayout { _ = closed }
            self.pane.takeDraft()
            self.onWindowClosed()
        }
    }

    func openConversationInWindow() { if page == .conversation { pane.openInWindow() } }

    // MARK: - Teams

    func showTeam(_ id: String) {
        gtk_menu_button_popdown(cast(teamButton))
        model.teamID = id
        SessionStore.lastTeam = id
    }

    func chooseTeam() {
        adw_navigation_split_view_set_show_content(cast(split), 0)
        gtk_menu_button_popup(cast(teamButton))
    }

    private func showTeamButton() {
        let teams = model.teams
        let team = model.selectedTeam
        let name = label(team?.name ?? (teams.isEmpty ? "MFlow" : "All Teams"), "heading").ellipsized()
        let content = horizontal(team.map { shared.files.teamIcon($0, size: 24) } ?? TeamList.allTeamsIcon(), name, spacing: 8)
        if team != nil, teams.contains(where: { $0.id != team?.id && $0.hasNews }) {
            let news = label("●", "news")
            gtk_widget_set_tooltip_text(news, "Other teams have news")
            gtk_box_append(cast(content), news)
        }
        gtk_box_append(cast(content), gtk_image_new_from_icon_name("pan-down-symbolic"))
        gtk_menu_button_set_child(cast(teamButton), content)
        gtk_widget_set_sensitive(teamButton, teams.isEmpty ? 0 : 1)
    }

    // MARK: - Sidebar

    private var filterText: String { String(cString: gtk_editable_get_text(cast(filter))) }
    private func clearFilter() { if !filterText.isEmpty { gtk_editable_set_text(cast(filter), "") } }
    func focusFilter() { adw_navigation_split_view_set_show_content(cast(split), 0); gtk_widget_grab_focus(filter) }

    private func makeSidebarRow(_ row: SidebarRow) -> Widget {
        let item: SidebarItem
        switch row {
        case .header(let title): return label(title, "sidebar-header").margins(top: 10, bottom: 2)
        case .inbox(let count):
            let line = place("mail-unread-symbolic", "Inbox")
            if count > 0 { gtk_box_append(cast(line), Self.badge(count, "mention")) }
            return line
        case .saved: return place("user-bookmarks-symbolic", "Saved")
        case .search(let terms): return place("edit-find-symbolic", "Search messages for “\(terms)”").margins(top: 6)
        case .item(let shown): item = shown
        }
        let icon: Widget
        switch item.kind {
        case .direct(let partner):
            icon = adw_avatar_new(22, item.title, 1)!
            if let user = model.users[partner] { shared.files.showAvatar(of: user, in: icon) }
        case .group: icon = gtk_image_new_from_icon_name("system-users-symbolic")!
        case .privateChannel: icon = gtk_image_new_from_icon_name("channel-secure-symbolic")!
        case .publicChannel: icon = label("#", "dimmed").aligned(GTK_ALIGN_CENTER)
        }
        gtk_widget_set_size_request(icon, 22, -1)
        let name = label(item.title).expanding().ellipsized()
        let line = horizontal(icon, name, spacing: 10)
        gtk_widget_set_tooltip_text(line, [[item.title, item.teamName].compactMap { $0 }.joined(separator: " · "), item.news].compactMap { $0 }.joined(separator: "\n"))
        if item.unread > 0 { name.styled(["unread"]) }
        if item.isMuted { line.styled(["muted"]) }
        if let id = item.teamID, let name = item.teamName { gtk_box_append(cast(line), shared.files.teamIcon(Team(id: id, name: name), size: 18)) }
        let count = item.isDirect ? item.unread : item.mentions
        if count > 0 {
            gtk_box_append(cast(line), Self.badge(count, item.mentions > 0 && !item.isDirect ? "mention" : "plain"))
        }
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(cast(click), guint(GDK_BUTTON_SECONDARY))
        connect(click, "pressed") { [weak self] arguments in self?.showMenu(for: item, over: line, arguments.double(2), arguments.double(3)) }
        gtk_widget_add_controller(line, cast(click))
        return line
    }

    private func place(_ icon: String, _ title: String) -> Widget {
        let icon = gtk_image_new_from_icon_name(icon)!
        gtk_widget_set_size_request(icon, 22, -1)
        return horizontal(icon, label(title).expanding().ellipsized(), spacing: 10)
    }

    private static func badge(_ count: Int, _ style: String) -> Widget { label(count > 99 ? "99+" : String(count), "count", style).aligned(nil, GTK_ALIGN_CENTER) }

    private func showMenu(for item: SidebarItem, over line: Widget, _ x: Double, _ y: Double) {
        let menu = g_menu_new()!
        let read = item.unread > 0 ? [("Mark as Read", "app.read-conversation")] : []
        for (title, action) in read + [("Open in New Window", "app.open-window"), (model.isFavorite(item.id) ? "Remove from Favorites" : "Add to Favorites", "app.favorite")] {
            let entry = g_menu_item_new(title, nil)!
            g_menu_item_set_action_and_target_value(entry, action, g_variant_new_string(item.id))
            g_menu_append_item(menu, entry)
            g_object_unref(cast(entry).address)
        }
        let popover = gtk_popover_menu_new_from_model(cast(menu))!
        g_object_unref(cast(menu).address)
        gtk_popover_set_has_arrow(cast(popover), 0)
        gtk_widget_set_halign(popover, GTK_ALIGN_START)
        gtk_widget_set_parent(popover, sidebarArea)
        let place = position(x, y, in: sidebarArea, from: line)
        var target = GdkRectangle(x: Int32(place.x), y: Int32(place.y), width: 1, height: 1)
        gtk_popover_set_pointing_to(cast(popover), &target)
        connect(popover, "closed") { afterLayout { gtk_widget_unparent(popover) } }
        gtk_popover_popup(cast(popover))
    }
}

#if DEBUG
extension Workspace {
    /// Types into the thread's message box when one is open.
    func previewType(_ text: String) { pane.previewType(text) }
    var previewDrafts: String { pane.previewDrafts }
    var previewSidebar: String {
        let focused = gtk_widget_get_focus_child(sidebar.widget) == nil ? " (no focus)" : ""
        return sidebar.rows.map { $0.id == conversation.channelID ? "[\($0.id)]" : $0.id }.joined(separator: " ") + focused
    }
    var previewTeamMenu: Widget { gtk_popover_get_child(cast(teamList.popover)) }
    func previewScroll(_ fraction: Double) { pane.previewScroll(fraction) }
    func previewWindowDrafts(_ place: String) -> String? { windows[place]?.previewDrafts }
    /// "place text"
    func previewWindowType(_ argument: String) {
        let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
        windows[words[0]]?.previewType(words[1])
    }
    func previewWindow(_ place: String) -> Widget? { windows[place]?.window }
}
#endif
