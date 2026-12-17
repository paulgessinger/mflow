import CGtk
import Foundation
import MFlowChat
import MFlowCore

/// Messages of a conversation or thread, newest at the bottom, or a collection from many conversations.
final class MessageList {
    enum Kind {
        case timeline, thread, saved, inbox, search
        /// Conversations and threads open at their end and follow it.
        var isConversation: Bool { self == .timeline || self == .thread }
    }
    let widget: Widget
    private let scroller = gtk_scrolled_window_new()!
    private let status = gtk_stack_new()!
    private let failure = adw_status_page_new()!
    private let shared: Shared
    private var model: ChatModel { shared.model }
    private var files: Files { shared.files }
    private let kind: Kind
    private let conversation: Conversation?
    private let onThread: (MMPost) -> Void
    private let onShow: (MessageSource) -> Void
    private let onEdit: ((MMPost) -> Void)?
    fileprivate lazy var list = KeyedList<TimelineRow>(selects: false) { [weak self] in self?.make($0) ?? label("") }
    fileprivate var adjustment: UnsafeMutablePointer<GtkAdjustment> { gtk_scrolled_window_get_vadjustment(cast(scroller)) }
    /// Whether new messages should scroll into view.
    private var followsEnd: Bool
    private var isSettling = false
    /// Set while showing or hiding replies.
    private var keepsPlace = false
    private var isLookingForReplies = false
    private var revealing: Task<Void, Never>?
    private var settling: Task<Void, Never>?

    /// Collections have no conversation of their own.
    init(shared: Shared, kind: Kind, conversation: Conversation? = nil, onThread: @escaping (MMPost) -> Void = { _ in },
         onShow: @escaping (MessageSource) -> Void = { _ in }, onEdit: ((MMPost) -> Void)? = nil) {
        self.shared = shared
        self.kind = kind
        self.conversation = conversation
        self.onThread = onThread
        self.onShow = onShow
        self.onEdit = onEdit
        followsEnd = kind.isConversation
        widget = status
        gtk_scrolled_window_set_policy(cast(scroller), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        list.widget.styled(["messages"])
        gtk_scrolled_window_set_child(cast(scroller), list.widget)
        gtk_stack_add_named(cast(status), scroller, "messages")
        let spinner = adw_spinner_new()!.aligned(GTK_ALIGN_CENTER, GTK_ALIGN_CENTER)
        gtk_widget_set_size_request(spinner, 32, 32)
        gtk_stack_add_named(cast(status), spinner, "loading")
        gtk_stack_add_named(cast(status), failure, "failure")
        widget.expanding(true, true)

        connect(adjustment, "value-changed") { [weak self] in
            guard let self, !self.isSettling else { return }
            switch self.kind {
            case .timeline:
                // A part further back grows at its end while scrolling, which must not pull the person along.
                self.followsEnd = self.distanceToEnd < 40 && self.conversation?.excerpt == nil
                if gtk_adjustment_get_value(self.adjustment) < 600 { self.conversation?.loadOlder() }
                if self.distanceToEnd < 600 { self.conversation?.loadNewer() }
                self.lookForReplies()
            case .thread: self.followsEnd = self.distanceToEnd < 40
            case .saved: if self.distanceToEnd < 600 { Task { [model = self.model] in await model.loadMoreSaved() } }
            case .search: if self.distanceToEnd < 600 { Task { [model = self.model] in await model.loadMoreFound() } }
            case .inbox: break
            }
        }
        // Row heights are only known once shown, so keep following until the list settles.
        connect(adjustment, "changed") { [weak self] in
            guard let self, self.followsEnd, self.distanceToEnd > 1, !self.isSettling else { return }
            self.isSettling = true
            afterLayout { [weak self] in self?.scrollToEnd() }
        }
    }

    private var distanceToEnd: Double {
        gtk_adjustment_get_upper(adjustment) - gtk_adjustment_get_page_size(adjustment) - gtk_adjustment_get_value(adjustment)
    }

    private func scrollToEnd() {
        settling?.cancel()
        settling = Task { [weak self] in
            var calm = 0, isFirst = true
            // GTK can go back to the old place once new rows have their real height, so look again until it stays.
            for _ in 0..<30 where calm < 3 {
                guard let self, !Task.isCancelled else { return }
                guard self.followsEnd else { break }
                if isFirst || self.distanceToEnd > 1 {
                    if !self.list.rows.isEmpty { gtk_list_view_scroll_to(cast(self.list.widget), guint(self.list.rows.count - 1), GTK_LIST_SCROLL_NONE, nil) }
                    gtk_adjustment_set_value(self.adjustment, gtk_adjustment_get_upper(self.adjustment))
                    (calm, isFirst) = (0, false)
                } else { calm += 1 }
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard let self, !Task.isCancelled else { return }
            self.isSettling = false
            self.lookForReplies()
        }
    }

    func followEnd() {
        revealing?.cancel()
        settling?.cancel()
        isSettling = false
        followsEnd = true
    }

    /// Brings a message into view and points it out.
    func reveal(_ id: String) {
        followsEnd = false
        isSettling = true
        settling?.cancel()
        revealing?.cancel()
        revealing = Task { [weak self] in
            var calm = 0
            // Rows only get their real height once they are near, so correct the place until it stays.
            for _ in 0..<60 where calm < 4 {
                guard let self, !Task.isCancelled else { return }
                if self.approach(id) { calm += 1 } else { calm = 0 }
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard let self, !Task.isCancelled else { return }
            self.isSettling = false
            self.lookForReplies()
            guard let row = self.list.shown[id] else { return }
            gtk_widget_add_css_class(row, "found")
            whileAlive(row) { try? await Task.sleep(for: .seconds(2)); gtk_widget_remove_css_class(row, "found") }
        }
    }

    /// Returns whether the message was already in place.
    private func approach(_ id: String) -> Bool {
        guard let index = list.rows.firstIndex(where: { $0.id == id }) else { return false }
        guard let row = list.shown[id], let place = place(of: row), place.height > 0 else {
            gtk_list_view_scroll_to(cast(list.widget), guint(index), GTK_LIST_SCROLL_NONE, nil)
            return false
        }
        // Start long messages at their top.
        let before = gtk_adjustment_get_value(adjustment)
        gtk_adjustment_set_value(adjustment, before + place.top - max(24, (gtk_adjustment_get_page_size(adjustment) - place.height) / 3))
        return abs(gtk_adjustment_get_value(adjustment) - before) < 1
    }

    /// Where a row is in the visible part of the list.
    private func place(of row: Widget) -> (top: Double, height: Double)? {
        var bounds = graphene_rect_t()
        guard gtk_widget_get_mapped(row) != 0, gtk_widget_compute_bounds(row, scroller, &bounds) != 0 else { return nil }
        return (Double(bounds.origin.y), Double(bounds.size.height))
    }

    /// Tells the conversation which new replies have been on screen.
    private func lookForReplies() {
        guard kind == .timeline, !isLookingForReplies, let conversation, !conversation.watchedReplies.isEmpty else { return }
        isLookingForReplies = true
        afterLayout { [weak self] in
            guard let self else { return }
            self.isLookingForReplies = false
            let height = gtk_adjustment_get_page_size(self.adjustment)
            let seen = conversation.watchedReplies.filter { _, reply in
                guard let row = self.list.shown[reply], let place = self.place(of: row) else { return false }
                return place.top + place.height > 0 && place.top + place.height <= height + 8
            }
            conversation.sees(Set(seen.keys))
        }
    }

    func update(_ rows: [TimelineRow], isLoading: Bool, failure message: String?) {
        let sentOwn = rows.count > list.rows.count && { if case .post(let row)? = rows.last { row.delivery == .sending } else { false } }()
        if sentOwn { followsEnd = true }
        if keepsPlace {
            keepsPlace = false
            followsEnd = false
            afterLayout { [weak self] in if let self { self.followsEnd = self.distanceToEnd < 40 } }
        }
        list.update(rows)
        if rows.isEmpty, let message {
            adw_status_page_set_icon_name(cast(failure), "network-error-symbolic")
            adw_status_page_set_title(cast(failure), "Could not load messages")
            adw_status_page_set_description(cast(failure), MessageText.escape(message))
            gtk_stack_set_visible_child_name(cast(status), "failure")
        } else if rows.isEmpty, !isLoading {
            let (icon, title, hint): (String, String, String?) = switch kind {
            case .timeline, .thread: ("chat-message-new-symbolic", "No messages yet", nil)
            case .saved: ("user-bookmarks-symbolic", "No saved messages", "Point at a message or picture and choose the bookmark to save it.")
            case .inbox: ("object-select-symbolic", "Nothing new for you", "New direct messages, mentions, favorites and threads you follow appear here.")
            case .search where model.searchTerms.isEmpty:
                ("edit-find-symbolic", "Search messages", "from:name and in:channel narrow the search, and \"quotes\" find exact words.")
            case .search: ("edit-find-symbolic", "No messages found", nil)
            }
            adw_status_page_set_icon_name(cast(failure), icon)
            adw_status_page_set_title(cast(failure), title)
            adw_status_page_set_description(cast(failure), hint.map { MessageText.escape($0) })
            gtk_stack_set_visible_child_name(cast(status), "failure")
        } else {
            gtk_stack_set_visible_child_name(cast(status), rows.isEmpty ? "loading" : "messages")
        }
        if followsEnd, !isSettling {
            isSettling = true
            afterLayout { [weak self] in self?.scrollToEnd() }
        }
        lookForReplies()
    }

    // MARK: - Rows

    private func make(_ row: TimelineRow) -> Widget {
        switch row {
        case .day(let title, _): return label(title, "day").aligned(GTK_ALIGN_CENTER).margins(top: 18, bottom: 8)
        case .unread:
            let left = gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!.expanding().aligned(nil, GTK_ALIGN_CENTER)
            let right = gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!.expanding().aligned(nil, GTK_ALIGN_CENTER)
            return horizontal(left, label("New messages"), right, spacing: 12).styled(["new-line"]).margins(top: 10, bottom: 4, start: 18, end: 18)
        case .source(let source):
            let line = horizontal(label(source.title, "heading", "dimmed").ellipsized().expanding(), spacing: 12).margins(top: 18, start: 18, end: 24)
            if source.canOpen { gtk_box_append(cast(line), button("Show", "chip", "flat") { [weak self] in self?.onShow(source) }) }
            return line
        case .inbox(let heading):
            let icon = switch heading.kind { case .direct: "avatar-default-symbolic"; case .favorite: "starred-symbolic"; case .mentions: "user-available-symbolic"; case .thread: "mail-reply-sender-symbolic" }
            return horizontal(gtk_image_new_from_icon_name(icon), vertical(label(heading.title, "heading").ellipsized(), label(heading.note, "dimmed", "caption").ellipsized()).expanding(),
                              button("Open", "chip", "flat") { [weak self] in self?.onShow(heading.source) }.aligned(nil, GTK_ALIGN_CENTER),
                              button("Mark as Read", "chip", "flat") { [weak self] in self?.model.markInboxRead(heading.place) }.aligned(nil, GTK_ALIGN_CENTER), spacing: 10)
                .styled(["inbox-heading"]).margins(top: 18, bottom: 2, start: 14, end: 20)
        case .post(let row): return row.isSystem ? system(row) : post(row)
        }
    }

    private func system(_ row: PostRow) -> Widget {
        shared.body(RichText(shared.text.inline(row.post.message)), "dimmed", "caption").margins(top: 6, bottom: 2, start: 66, end: 24)
    }

    private func post(_ row: PostRow) -> Widget {
        let content = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4)!.expanding()
        func add(_ child: Widget) { gtk_box_append(cast(content), child) }

        if row.startsGroup {
            let time = label([row.day, Self.time(row.post.createdAt)].compactMap { $0 }.joined(separator: ", "), "dimmed", "caption")
            let header = horizontal(label(row.author, "heading").ellipsized(), time.aligned(nil, GTK_ALIGN_BASELINE_FILL), spacing: 8)
            if row.isNew { gtk_box_append(cast(header), label("New", "new-mark", "caption")) }
            if row.isSaved, kind != .saved { gtk_box_append(cast(header), Self.savedMark()) }
            add(header)
        } else if row.isSaved, kind != .saved { add(Self.savedMark()) }
        if row.isStray { add(label("Reply in a thread", "dimmed", "caption")) }
        let isMe = { [model] name in model.mentionsMe("@" + name, in: row.post.channelID) }
        for block in shared.text.blocks(for: row.post, custom: Set(row.customEmoji.keys), isMe: isMe) {
            switch block {
            case .text(let text): add(shared.body(text, text.isOnlyEmoji ? "large-emoji" : "", emoji: row.customEmoji))
            case .quote(let text): add(shared.body(text, "quote", emoji: row.customEmoji))
            case .code(let code): add(codeBlock(code))
            case .gif(let address, let title): add(gif(address, title: title))
            }
        }
        if row.post.editedAt != nil { add(label("edited", "dimmed", "caption")) }
        for file in row.post.files { add(file.isImage ? picture(file) : file.isPDF ? document(file) : fileButton(file)) }
        for file in row.localFiles { add(localFile(file)) }
        if !row.post.reactions.isEmpty { add(reactions(row.post)) }
        if row.replies > 0, kind == .timeline { add(replies(row)) }
        switch row.delivery {
        case .sent: break
        case .sending: gtk_widget_set_opacity(content, 0.55)
        case .failed(let reason):
            let id = row.post.id
            let message = label("Not sent. \(reason)", "error", "caption")
            gtk_label_set_wrap(cast(message), 1)
            add(message)
            add(horizontal(button("Try again", "chip", "flat") { [weak self] in self?.model.retry(id) },
                           button("Discard", "chip", "flat") { [weak self] in self?.model.discard(id) }, spacing: 6).aligned(GTK_ALIGN_START))
        }

        let side: Widget, size: Int32 = row.isReply ? 28 : 36
        if row.startsGroup {
            side = adw_avatar_new(size, row.author, 1)!.aligned(nil, GTK_ALIGN_START)
            if let user = model.users[row.post.userID], user.displayName == row.author { files.showAvatar(of: user, in: side) }
        } else {
            side = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
            gtk_widget_set_size_request(side, size, -1)
        }
        var line = horizontal(side, content, spacing: 12).margins(top: row.startsGroup ? 10 : 2, bottom: 3, start: row.isReply ? 14 : 18, end: 24)
        // Replies start where the text of the message above them does.
        if row.isReply { line = horizontal(line).styled(["nested"]).margins(start: 66) }
        return row.delivery == .sent ? withActions(line, row) : line
    }

    private func replies(_ row: PostRow) -> Widget {
        let post = row.post
        let fold = button("", "flat", "chip", "replies") { [weak self] in
            if row.isMissingReplies { self?.onThread(post); return }
            // Stay at this message instead of following the end.
            self?.keepsPlace = true
            self?.model.toggleReplies(to: post)
        }
        gtk_button_set_child(cast(fold), horizontal(label(row.replies == 1 ? "1 reply" : "\(row.replies) replies"),
                                                    gtk_image_new_from_icon_name(row.isFolded || row.isMissingReplies ? "pan-end-symbolic" : "pan-down-symbolic"), spacing: 4))
        gtk_widget_set_tooltip_text(fold, row.isMissingReplies ? "Open the thread" : row.isFolded ? "Show replies" : "Hide replies")
        return horizontal(fold, button("Reply", "flat", "chip") { [weak self] in self?.onThread(post) }, spacing: 6).aligned(GTK_ALIGN_START)
    }

    private static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private static func savedMark() -> Widget {
        let icon = gtk_image_new_from_icon_name("user-bookmarks-symbolic")!
        gtk_image_set_pixel_size(cast(icon), 12)
        return horizontal(icon, label("Saved", "caption"), spacing: 4).styled(["saved-mark"])
    }

    private func codeBlock(_ code: String) -> Widget {
        let body = label(code, "code")
        gtk_label_set_selectable(cast(body), 1)
        gtk_widget_set_focusable(body, 0)
        let scroll = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_policy(cast(scroll), GTK_POLICY_AUTOMATIC, GTK_POLICY_NEVER)
        gtk_scrolled_window_set_propagate_natural_width(cast(scroll), 1)
        gtk_scrolled_window_set_child(cast(scroll), body)
        return scroll.aligned(GTK_ALIGN_START)
    }

    private func reactions(_ post: MMPost) -> Widget {
        let row = adw_wrap_box_new()!
        adw_wrap_box_set_child_spacing(cast(row), 6)
        adw_wrap_box_set_line_spacing(cast(row), 6)
        var names: [String] = []
        for reaction in post.reactions where !names.contains(reaction.emojiName) { names.append(reaction.emojiName) }
        for name in names {
            let people = post.reactions.filter { $0.emojiName == name }.map(\.userID)
            let pill = gtk_button_new()!.styled(["flat", "reaction"])
            gtk_button_set_child(cast(pill), horizontal(shared.emojiView(name, size: 16), label(String(people.count)), spacing: 5))
            if people.contains(model.me?.id ?? "") { gtk_widget_add_css_class(pill, "mine") }
            gtk_widget_set_tooltip_text(pill, people.map { model.name(of: $0) }.joined(separator: ", ") + " · :\(name):")
            connect(pill, "clicked") { [weak self] in self?.model.toggleReaction(name, on: post) }
            adw_wrap_box_append(cast(row), pill)
        }
        adw_wrap_box_append(cast(row), reactButton(post, icon: "list-add-symbolic").styled(["reaction"]))
        return row
    }

    private func reactButton(_ post: MMPost, icon: String) -> Widget {
        EmojiPicker.button(icon: icon, tooltip: "Add a reaction", shared: shared) { [weak self] emoji in
            // The same emoji can have several names, and others may have used another one.
            let mine = post.reactions.filter { $0.userID == self?.model.me?.id }.map(\.emojiName)
            if !mine.contains(emoji.name) { self?.model.toggleReaction(emoji.name, on: post) }
        }
    }

    private func fileButton(_ file: MMFile, pages: Int? = nil) -> Widget {
        let size = ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
        let icon = gtk_image_new_from_icon_name(file.isPDF ? "x-office-document-symbolic" : file.isImage ? "image-x-generic-symbolic" : "text-x-generic-symbolic")!
        let names = vertical(label(file.name, "heading").ellipsized(), label([file.fileExtension.uppercased(), pages.map { "\($0) pages" }, size].compactMap { $0 }.joined(separator: " · "), "dimmed", "caption"))
        let button = gtk_button_new()!.styled(["flat", "file"]).aligned(GTK_ALIGN_START)
        gtk_button_set_child(cast(button), horizontal(icon, names, spacing: 12))
        gtk_widget_set_tooltip_text(button, "Download and open")
        connect(button, "clicked") { [weak self] in self?.openFile(file, from: button) }
        return button
    }

    private func localFile(_ file: URL) -> Widget {
        guard let texture = files.local(file) else {
            return horizontal(gtk_image_new_from_icon_name("text-x-generic-symbolic"), label(file.lastPathComponent, "heading").ellipsized(), spacing: 12)
                .styled(["file"]).aligned(GTK_ALIGN_START)
        }
        let width = Double(gdk_texture_get_width(texture.pointer)), height = Double(gdk_texture_get_height(texture.pointer))
        return frame(gtk_picture_new_for_paintable(texture.pointer), width: Self.width(width, ratio: width / max(height, 1)))
    }

    private static func width(_ natural: Double, ratio: Double) -> Int32 { Int32(max(24, min(420, natural, 320 * ratio))) }

    /// Lets narrow windows shrink a picture.
    private func frame(_ child: Widget, width: Int32) -> Widget {
        let holder = adw_clamp_new()!.aligned(GTK_ALIGN_START)
        adw_clamp_set_maximum_size(cast(holder), width)
        adw_clamp_set_tightening_threshold(cast(holder), width)
        adw_clamp_set_child(cast(holder), child)
        return holder
    }

    private func picture(_ file: MMFile) -> Widget {
        // Reserve the final size at once, so loading never moves the conversation.
        let ratio = min(max(file.imageAspectRatio ?? 1.5, 0.2), 8)
        let width = Self.width(Double(file.width ?? 420), ratio: ratio)
        let space = gdk_paintable_new_empty(width, Int32(Double(width) / ratio))
        let picture = gtk_picture_new_for_paintable(space)!
        g_object_unref(space?.address)
        let overlay = gtk_overlay_new()!
        gtk_overlay_set_child(cast(overlay), pictureButton(picture, file, tooltip: file.name))
        // The conversation shows a reduced version, so copy the original.
        gtk_overlay_add_overlay(cast(overlay), copyButton { [weak self] in (try? await self?.files.original(file)).flatMap { Texture(contentsOf: $0) } })
        let holder = frame(overlay, width: width)
        if let animation = files.loadedAnimation(of: file) { animation.play(in: picture); return holder }
        let known = files.loaded(file)
        if let known { gtk_picture_set_paintable(cast(picture), known.pointer) }
        if known != nil, !Files.moves(file) { return holder }
        whileAlive(holder) { [files, weak self] in
            var still = known
            if still == nil { still = await files.preview(file) }
            if let still { gtk_picture_set_paintable(cast(picture), still.pointer) }
            if Files.moves(file), let animation = await files.animation(of: file) { animation.play(in: picture) }
            else if still == nil, let self { adw_clamp_set_child(cast(holder), self.fileButton(file)) }
        }
        return holder
    }

    /// A GIF from GIPHY or Tenor that the message links to.
    private func gif(_ address: URL, title: String) -> Widget {
        let picture = gtk_picture_new()!
        let button = gtk_button_new()!.styled(["flat", "picture"])
        gtk_widget_set_overflow(button, GTK_OVERFLOW_HIDDEN)
        gtk_widget_set_tooltip_text(button, title)
        gtk_button_set_child(cast(button), picture)
        connect(button, "clicked") { openInBrowser(address.absoluteString, over: button) }
        // As large as on the Mac. Most are 200 pixels tall, so the conversation rarely moves when they arrive.
        func width(_ animation: Animation) -> Int32 {
            let size = (Double(animation.width), Double(animation.height))
            return Int32(max(24, size.0 * min(1, 320 / size.0, 220 / size.1)))
        }
        let known = files.loadedGIF(address)
        let space = gdk_paintable_new_empty(260, 200)
        gtk_picture_set_paintable(cast(picture), space)
        g_object_unref(space?.address)
        let holder = frame(button, width: known.map(width) ?? 260)
        if let known { known.play(in: picture); return holder }
        whileAlive(holder) { [files] in
            if let animation = await files.gif(address) {
                adw_clamp_set_maximum_size(cast(holder), width(animation))
                adw_clamp_set_tightening_threshold(cast(holder), width(animation))
                animation.play(in: picture)
            } else {
                gtk_button_set_child(cast(button), label("GIF: " + title).ellipsized().margins(top: 6, bottom: 6, start: 12, end: 12))
            }
        }
        return holder
    }

    /// A PDF with one page is almost always a plot, so show it like a picture. Others get small pictures of their first pages.
    private func document(_ file: MMFile) -> Widget {
        let holder = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
        func show(_ document: Files.Document?) {
            while let child = gtk_widget_get_first_child(holder) { gtk_box_remove(cast(holder), child) }
            guard let document, let first = document.pages.first else { gtk_box_append(cast(holder), fileButton(file)); return }
            if document.count == 1 {
                let width = Double(gdk_texture_get_width(first.pointer)), height = Double(gdk_texture_get_height(first.pointer))
                let button = pictureButton(gtk_picture_new_for_paintable(first.pointer), file, tooltip: "Open \(file.name)")
                let overlay = gtk_overlay_new()!
                gtk_overlay_set_child(cast(overlay), button)
                gtk_overlay_add_overlay(cast(overlay), copyButton { first })
                gtk_box_append(cast(holder), frame(overlay, width: Self.width(width, ratio: width / max(height, 1))))
                gtk_box_append(cast(holder), label(file.name, "dimmed", "caption").ellipsized())
            } else {
                let pages = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
                for page in document.pages { gtk_box_append(cast(pages), gtk_picture_new_for_paintable(page.pointer)!.styled(["page"]).aligned(nil, GTK_ALIGN_START)) }
                gtk_box_append(cast(holder), fileButton(file, pages: document.count))
                gtk_box_append(cast(holder), frame(pictureButton(pages, file, tooltip: "Open \(file.name)").styled(["pages"]), width: Int32(110 * document.pages.count)))
            }
        }
        if let known = files.loadedDocument(file) { show(known); return holder }
        show(nil)
        if file.size <= Files.largestDocument { whileAlive(holder) { [weak self] in if let document = await self?.files.document(file) { show(document) } } }
        return holder
    }

    private func pictureButton(_ content: Widget?, _ file: MMFile, tooltip: String) -> Widget {
        let button = gtk_button_new()!.styled(["flat", "picture"])
        gtk_widget_set_overflow(button, GTK_OVERFLOW_HIDDEN)
        gtk_widget_set_tooltip_text(button, tooltip)
        gtk_button_set_child(cast(button), content)
        connect(button, "clicked") { [weak self] in self?.openFile(file, from: button) }
        return button
    }

    private func copyButton(_ picture: @escaping () async -> Texture?) -> Widget {
        let copy = gtk_button_new_from_icon_name("edit-copy-symbolic")!.styled(["osd", "picture-action"])
        gtk_widget_set_tooltip_text(copy, "Copy picture")
        connect(copy, "clicked") {
            whileAlive(copy) {
                guard let texture = await picture() else { App.shared.toast("Could not copy the picture"); return }
                gdk_clipboard_set_texture(gtk_widget_get_clipboard(copy), texture.pointer)
                App.shared.toast("Picture copied")
            }
        }
        return copy.aligned(GTK_ALIGN_START, GTK_ALIGN_START)
    }

    private func openFile(_ file: MMFile, from button: Widget) {
        gtk_widget_set_sensitive(button, 0)
        whileAlive(button) { [weak self] in
            defer { gtk_widget_set_sensitive(button, 1) }
            do {
                guard let location = try await self?.files.original(file) else { return }
                let source = g_file_new_for_path(location.path)
                let launcher = gtk_file_launcher_new(source)
                gtk_file_launcher_launch(launcher, window(of: button), nil, nil, nil)
                g_object_unref(launcher?.address)
                g_object_unref(source?.address)
            } catch { App.shared.toast("Could not download \(file.name)") }
        }
    }

    /// Buttons that appear while pointing at a message.
    private func withActions(_ line: Widget, _ row: PostRow) -> Widget {
        let post = row.post
        let react = reactButton(post, icon: "face-smile-symbolic")
        let save = button(icon: row.isSaved ? "user-bookmarks-symbolic" : "bookmark-new-symbolic", tooltip: row.isSaved ? "Remove from saved" : "Save message") { [weak self] in
            self?.model.toggleSaved(post)
        }
        if row.isSaved { save.styled(["saved-mark"]) }
        let actions = horizontal(react, spacing: 2).styled(["message-actions"]).aligned(GTK_ALIGN_END, GTK_ALIGN_START).margins(end: 18)
        if kind == .timeline || kind == .inbox {
            gtk_box_append(cast(actions), button(icon: "mail-reply-sender-symbolic", tooltip: "Reply in a thread") { [weak self] in self?.onThread(post) })
        }
        gtk_box_append(cast(actions), save)
        if kind.isConversation, model.isOwn(post) {
            if let onEdit { gtk_box_append(cast(actions), button(icon: "document-edit-symbolic", tooltip: "Edit message") { onEdit(post) }) }
            gtk_box_append(cast(actions), button(icon: "user-trash-symbolic", tooltip: "Delete message") { [weak self] in self?.confirmDeletion(of: row) })
        }
        // Stay visible while choosing an emoji.
        connect(react, "notify::active") {
            if gtk_menu_button_get_active(cast(react)) != 0 { gtk_widget_add_css_class(actions, "open") } else { gtk_widget_remove_css_class(actions, "open") }
        }
        let overlay = gtk_overlay_new()!
        gtk_overlay_set_child(cast(overlay), line)
        gtk_overlay_add_overlay(cast(overlay), actions)
        return overlay
    }

    private func confirmDeletion(of row: PostRow) {
        let dialog = adw_alert_dialog_new("Delete this message?", row.replies > 0 ? "Its replies are deleted as well, for everyone." : "It is deleted for everyone.")!
        adw_alert_dialog_add_response(cast(dialog), "cancel", "Cancel")
        adw_alert_dialog_add_response(cast(dialog), "delete", "Delete")
        adw_alert_dialog_set_response_appearance(cast(dialog), "delete", ADW_RESPONSE_DESTRUCTIVE)
        connect(dialog, "response") { [model] arguments in if arguments.string(1) == "delete" { Task { await model.delete(row.post) } } }
        adw_dialog_present(cast(dialog), widget)
    }
}

#if DEBUG
extension MessageList {
    func previewScroll(_ fraction: Double) {
        print("before: rows \(list.rows.count), position \(Int(gtk_adjustment_get_value(adjustment))) of \(Int(gtk_adjustment_get_upper(adjustment)))")
        if fraction < 0 { return }
        gtk_adjustment_set_value(adjustment, fraction * (gtk_adjustment_get_upper(adjustment) - gtk_adjustment_get_page_size(adjustment)))
        print("rows \(list.rows.count), position \(Int(gtk_adjustment_get_value(adjustment))) of \(Int(gtk_adjustment_get_upper(adjustment)))")
    }
}
#endif
