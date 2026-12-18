import MFlowCore
import PhotosUI
import SwiftUI

/// The selected channel's transcript, newest message at the bottom, above a composer.
struct ChannelView: View {
    let store: ChatStore
    let channel: MMChannel
    let open: (JumpRoute) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var timeline = ChannelTimelineCache()
    @State private var expandedIDs: Set<String> = []
    @State private var showing = false
    @State private var bottomVisible = false
    @State private var readVisit = InboxReadVisit()
    @State private var readBoundary: Date?
    @State private var latestAtOpening: Date?
    @State private var openingID: String?
    @State private var positioned = false

    var body: some View {
        // Selection follows the navigation path, so the first frame can still show another channel's posts.
        let selected = store.selectedID == channel.id
        let posts = selected ? store.posts : []
        let roots = timeline.roots(in: posts)
        let threads = timeline.threads(in: posts, unread: [:])
        let firstUnreadID = firstUnread(in: roots)?.id
        let rows = timeline.rows(in: posts, firstUnreadID: firstUnreadID, expandedIDs: expandedIDs, revealing: nil)
        let reactions = store.reactions.overlay
        Transcript(store: store, channel: channel, enabled: selected, posts: posts, lastRowID: rows.last?.id,
                   openingID: openingID, bottomVisible: $bottomVisible) {
            if selected && store.canLoadOlder {
                ProgressView().frame(maxWidth: .infinity).padding()
                    .task(id: roots.first?.id) { await store.loadOlder() }
            }
            ForEach(rows) { row in
                let unread = roots[row.index].id == firstUnreadID
                VStack(alignment: .leading, spacing: 0) {
                    if unread { UnreadMessagesDivider() }
                    TimelinePostContent(row: row, expandedIDs: $expandedIDs) {
                        let post = reactions.displaying(roots[row.index])
                        MessageRow(store: store, post: post,
                                   grouped: !unread && row.index > 0 && post.groups(with: roots[row.index - 1]),
                                   replies: threads[post.id]?.count ?? 0) { open(.thread(containing: post)) }
                    }
                }
            }
        }
        .overlay {
            if posts.isEmpty {
                if store.isLoadingPosts || !selected { ProgressView() }
                else if let message = store.errorMessage {
                    ContentUnavailableView("Couldn’t Load Messages", systemImage: "exclamationmark.triangle",
                                           description: Text(verbatim: message))
                }
            }
        }
        .navigationTitle(channel.workspaceTitle)
        .navigationBarTitleDisplayMode(.inline)
        // A pushed thread covers the channel, so it must not mark the channel read.
        .onAppear { showing = true }
        .onDisappear { showing = false }
        // Keep the divider where it was on opening, after reading moves the cursor.
        .onChange(of: store.inbox.memberships[channel.id]?.lastViewedAt, initial: true) { _, date in
            if readBoundary == nil { readBoundary = date }
        }
        .onChange(of: selected && store.hasLoadedTimeline, initial: true) { _, loaded in
            // Any post, not just roots: older pages then never pass it, even when the latest page is all replies.
            if loaded { latestAtOpening = posts.last?.createdAt ?? .distantPast }
        }
        .task(id: selected && store.hasLoadedTimeline) {
            guard selected, store.hasLoadedTimeline, !positioned else { return }
            // Page back until the divider is loaded, so a long unread run opens at its start.
            // shortcut: stops after 5 pages and opens at the oldest loaded message; fetch the window at the read marker, as the Mac does, if longer runs matter.
            for _ in 0..<5 {
                // The top spinner may already be loading a page while the rows fit on screen.
                while store.isLoadingOlder { do { try await Task.sleep(for: .milliseconds(100)) } catch { return } }
                guard let boundary = readBoundary, boundary.timeIntervalSince1970 > 0, store.canLoadOlder,
                      timeline.roots(in: store.posts).first.map({ $0.createdAt > boundary }) ?? true else { break }
                await store.loadOlder()
                guard !Task.isCancelled else { return }
            }
            openingID = firstUnread(in: timeline.roots(in: store.posts))?.id
            positioned = true
        }
        .onChange(of: roots.last?.createdAt) { previous, latest in
            // Messages that arrive while reading at the bottom are not news, so they get no divider.
            guard let opening = latestAtOpening, let latest, latest > max(opening, previous ?? .distantPast),
                  bottomVisible, scenePhase == .active else { return }
            readBoundary = latest
        }
        .task(id: visibleLatestPost?.id) {
            guard let latest = visibleLatestPost else { return }
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard visibleLatestPost?.id == latest.id else { return }
            await store.inbox.viewedLatest(channel: channel, through: latest.createdAt, visit: readVisit)
        }
    }

    private var visibleLatestPost: MMPost? {
        guard showing, positioned, store.selectedID == channel.id, store.hasLoadedTimeline, bottomVisible,
              scenePhase == .active, !store.isOffline else { return nil }
        return store.inbox.latestReadPost(in: channel, posts: store.posts, hasOlder: store.canLoadOlder,
                                          fetchedLatestID: store.latestFetchedIDs[channel.id], visit: readVisit)
    }

    private func firstUnread(in roots: [MMPost]) -> MMPost? {
        // A never-opened channel has a zero cursor and starts without a divider.
        guard let readBoundary, readBoundary.timeIntervalSince1970 > 0 else { return nil }
        return roots.first { $0.userID != store.user?.id && $0.createdAt > readBoundary }
    }
}

/// Messages above a composer, newest at the bottom, followed by those still waiting to send.
struct Transcript<Rows: View>: View {
    let store: ChatStore
    let channel: MMChannel
    var rootID: String?
    let enabled: Bool
    let posts: [MMPost]
    let lastRowID: String?
    /// The row to open at, such as the first unread one, once known; nil stays at the bottom.
    var openingID: String?
    /// Whether the last row is on screen, for read receipts.
    var bottomVisible: Binding<Bool> = .constant(false)
    @ViewBuilder let rows: Rows
    @State private var position: String?
    @State private var fits = true
    @State private var visibleIDs: Set<String> = []
    @State private var edit = ComposerMessageEdit()

    var body: some View {
        let queued = enabled ? store.queuedPosts(in: channel.id, rootID: rootID, excluding: posts) : []
        let lastID = queued.last?.id ?? lastRowID
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    rows
                    ForEach(queued) { entry in
                        let post = entry.pendingPost(userID: store.user?.id ?? "")
                        MessageRow(store: store, post: post, grouped: false, replies: 0,
                                   status: store.isDelivering(entry.id) ? "Sending…" : entry.failure ?? "Waiting to send")
                            .contextMenu {
                                Button("Retry", systemImage: "arrow.clockwise") { Task { await store.retryQueued(entry.id) } }
                                Button("Discard", systemImage: "trash", role: .destructive) { store.discardQueued(entry.id) }
                            }
                            .disabled(store.isDelivering(entry.id))
                    }
                }
                .scrollTargetLayout()
                .padding(.vertical, 8)
            }
            // Lay out the first rows in a fresh scroll view: one that grew from empty misplaces them.
            .id(lastRowID == nil)
            // Track the lowest visible row: older pages then load above it without moving it,
            // and new messages scroll into view only while it is the last row.
            // Never scroll while everything fits: SwiftUI then moves the rows off screen or leaves a gap.
            // For the same reason short content stays at the top rather than bottom-aligned.
            .scrollPosition(id: $position, anchor: .bottom)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height <= $0.containerSize.height } action: { _, new in fits = new }
            .onScrollTargetVisibilityChange(idType: String.self) { visibleIDs = Set($0) }
            .onChange(of: lastID) { old, new in
                // The first rows start from an estimated offset, so scroll once they are laid out.
                if old == nil { Task { if !fits { position = new } } }
                else if !fits, position == nil || position == old { position = new }
            }
            // Open at the given row once it is known and the rows overflow, whichever comes last.
            .onChange(of: fits ? nil : openingID) { _, id in
                // The bottom screen may already show it, and the whole unread run below it.
                guard let id, !visibleIDs.contains(id) else { return }
                // A proxy scroll leaves the tracked row behind, so track this row until the reader scrolls.
                position = id
                Task { proxy.scrollTo(id, anchor: .top) }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, _ in
                // A growing last row keeps its top, e.g. when an image loads, so pin its bottom again.
                // The scroll view ignores a scroll issued during its geometry update, hence the Task.
                if let lastID, !fits, position == lastID { Task { proxy.scrollTo(lastID, anchor: .bottom) } }
            }
            .onChange(of: fits || position == lastID || visibleIDs.contains(lastID ?? ""), initial: true) { _, visible in bottomVisible.wrappedValue = visible }
            .scrollDismissesKeyboard(.interactively)
            .environment(\.messageTeamID, channel.teamID)
            .environment(\.messageEdit, edit)
            .safeAreaBar(edge: .bottom) {
                VStack(spacing: 0) {
                    // Typing is known per channel, not per thread, as on the Mac.
                    if rootID == nil { TypingIndicator(people: store.typingPeople(in: channel.id)).padding(.trailing, 14) }
                    // Sending follows the bottom, so the new message scrolls into view.
                    Composer(store: store, channel: channel, rootID: rootID, enabled: enabled, posts: posts, edit: edit) { if !fits { position = lastID } }
                }
            }
        }
    }
}

struct MessageRow: View {
    let store: ChatStore
    let post: MMPost
    let grouped: Bool
    let replies: Int
    var status: String?
    /// Reply in Thread, for channel rows.
    var reply: (() -> Void)?
    @Environment(\.messageEdit) private var edit
    @State private var choosingEmoji = false
    @State private var deleting = false

    var body: some View {
        // Waiting rows have their own menu, and system messages take neither reactions nor replies.
        if status != nil || !post.type.isEmpty { content }
        else {
            content
                .contextMenu {
                    ControlGroup {
                        ForEach(store.reactions.quick(in: post.channelID), id: \.self) { name in
                            let quick = post.quickReaction(name, userID: store.user?.id)
                            Button { react(quick.name, add: !quick.mine) } label: {
                                // A menu draws only text and still images, at its own icon size. The compact row
                                // shows each emoji as an image and keeps its name for VoiceOver without showing it.
                                Label {
                                    Text(verbatim: ":\(name):")
                                } icon: {
                                    if let image = menuEmoji(name) {
                                        Image(decorative: image, scale: CGFloat(max(image.width, image.height)) / 22).renderingMode(.original)
                                    }
                                }
                            }
                        }
                        Button("Add Reaction", systemImage: "face.smiling") { choosingEmoji = true }
                    }
                    .controlGroupStyle(.compactMenu)
                    if let reply { Button("Reply in Thread", systemImage: "arrowshape.turn.up.left", action: reply) }
                    if post.userID == store.user?.id, let edit {
                        Divider()
                        Button("Edit Message", systemImage: "pencil") { edit.begin(post) }.disabled(edit.post != nil)
                        Button("Delete Message…", systemImage: "trash", role: .destructive) { deleting = true }
                    }
                }
                .confirmationDialog("Delete this message?", isPresented: $deleting, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        let client = store.client
                        Task {
                            do { try await store.deleteMessage(post) }
                            catch { if store.client === client { store.showError(error) } }
                        }
                    }
                }
                .popover(isPresented: $choosingEmoji) {
                    EmojiChooser { name in
                        choosingEmoji = false
                        react(name, add: !post.reactions.contains { $0.emojiName == name && $0.userID == store.user?.id })
                    }
                    .presentationCompactAdaptation(.popover)
                }
        }
    }

    /// The emoji as an image for the long-press menu: a custom emoji is the first frame of its artwork.
    private func menuEmoji(_ name: String) -> CGImage? {
        if let glyph = EmojiSearch.unicode(for: name) {
            let renderer = ImageRenderer(content: Text(verbatim: glyph).font(.system(size: 66)))
            return renderer.cgImage
        }
        return store.emoji.artwork(named: name)?.poster
    }

    private func react(_ name: String, add: Bool) {
        let client = store.client
        Task {
            do { try await store.react(name, on: post, added: add) }
            catch { if store.client === client { store.showError(error) } }
        }
    }

    private var author: String {
        store.users[post.userID]?.displayName ?? (post.userID.isEmpty ? "System" : "Member " + String(post.userID.prefix(6)))
    }

    private var content: some View {
        HStack(alignment: .top, spacing: 10) {
            if grouped { Color.clear.frame(width: 32, height: 1) }
            else { WorkspaceAvatar(name: author, id: post.userID, size: 32, user: post.userID) }
            VStack(alignment: .leading, spacing: 3) {
                if !grouped {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: author).fontWeight(.semibold)
                        Group {
                            if let status { Text(verbatim: status) }
                            else {
                                Text(post.createdAt, format: Calendar.current.isDateInToday(post.createdAt)
                                     ? .dateTime.hour().minute() : .dateTime.day().month().hour().minute())
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !post.message.isEmpty {
                    ChannelMarkdown(text: post.message).foregroundStyle(post.type.isEmpty ? .primary : .secondary)
                }
                if post.editedAt != nil { Text("Edited").font(.caption2).foregroundStyle(.tertiary) }
                if !post.fileIDs.isEmpty {
                    PostAttachments(post: post, context: [post], store: store.attachments).padding(.top, 4)
                }
                if !post.reactions.isEmpty {
                    ViewThatFits {
                        HStack(spacing: 4) { ReactionPills(post: post, store: store, toggle: react) }
                        ScrollView(.horizontal) { HStack(spacing: 4) { ReactionPills(post: post, store: store, toggle: react) } }
                            .scrollIndicators(.hidden)
                    }
                    .padding(.top, 4)
                }
                if replies > 0 {
                    NavigationLink("^[\(replies) reply](inflect: true)", value: JumpRoute.thread(containing: post))
                        .font(.caption.weight(.semibold))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, grouped ? 2 : 10)
    }
}

private struct Composer: View {
    let store: ChatStore
    let channel: MMChannel
    let rootID: String?
    let enabled: Bool
    /// Recent speakers rank first in @ suggestions.
    let posts: [MMPost]
    /// Editing a sent message borrows the field, like the Mac.
    let edit: ComposerMessageEdit
    let willSend: () -> Void
    @FocusState private var focused: Bool
    @State private var choosingEmoji = false
    @State private var previewing = false
    @State private var selection: TextSelection?
    /// A token just completed, which can still touch the caret, e.g. before punctuation.
    @State private var completed: ComposerToken?
    @State private var searchedPeople: (token: ComposerToken, members: [MMUser])?
    @State private var pickingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var importingFiles = false
    @State private var buttonHeight: CGFloat = 0

    private var key: String { rootID.map { channel.id + ":" + $0 } ?? channel.id }

    private var draft: Binding<String> {
        Binding { store.draftText(in: key) } set: {
            store.setDraftText($0, in: key)
            if !$0.isEmpty { store.publishTyping(channelID: channel.id, rootID: rootID) }
        }
    }

    private var input: Binding<String> {
        edit.post == nil ? draft : Binding { edit.text } set: { edit.text = $0 }
    }

    private var canSend: Bool {
        if previewing { return false }
        if edit.post != nil { return edit.canSave }
        return enabled && !store.isSubmittingDraft(key) && !store.draftRequiresMattermost(in: key)
            && (!store.attachments.staged(for: key).isEmpty || !store.draftFileIDs(in: key).isEmpty
            || !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// The @person, :emoji: or ~channel being typed at the caret.
    private var token: ComposerToken? {
        let text = input.wrappedValue
        guard case .selection(let range)? = selection?.indices, range.upperBound <= text.endIndex else { return nil }
        return ComposerToken(text, selection: NSRange(range, in: text))
    }

    private func suggestions(for token: ComposerToken) -> [ComposerMatch] {
        switch token.trigger {
        case "@":
            let members = searchedPeople.flatMap { $0.token == token ? $0.members : nil } ?? []
            return store.peopleSuggestions(channelID: channel.id, rootID: rootID, posts: posts).matches(token.query, members: members)
        case ":": return store.emojiSuggestions(for: token)
        default: return store.channelSuggestions(for: token, channelID: channel.id)
        }
    }

    var body: some View {
        let token = token.flatMap { $0 == completed ? nil : $0 }
        VStack(alignment: .leading, spacing: 6) {
            if let token {
                // Five rows leave room for the transcript above the keyboard.
                let matches = suggestions(for: token).prefix(5)
                if !matches.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(matches) { match in
                            Button { complete(token, with: match) } label: {
                                ComposerMatchLabel(match: match, trigger: token.trigger, emoji: store.emoji)
                                    .padding(.horizontal, 14).frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                    .glassEffect(in: .rect(cornerRadius: 22))
                    .accessibilityElement(children: .contain).accessibilityLabel(token.suggestionsLabel)
                }
            }
            if let message = store.errorMessage {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(verbatim: message).font(.callout)
                    Spacer(minLength: 0)
                    Button("Dismiss", systemImage: "xmark", action: store.dismissError).labelStyle(.iconOnly)
                }
            }
            if edit.post != nil {
                HStack {
                    Label("Editing message", systemImage: "pencil").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { edit.cancel() }
                }.font(.caption).padding(.horizontal, 4)
                if let error = edit.error { Text(verbatim: error).font(.caption).foregroundStyle(.red) }
            } else {
                RemoteDraftAttachments(store: store, key: key)
                if store.draftRequiresMattermost(in: key) {
                    Text("Send this draft in Mattermost to preserve its message options.").font(.caption)
                }
                StagedAttachmentStrip(store: store.attachments, key: key)
            }
            HStack(alignment: .bottom, spacing: 8) {
                if edit.post == nil {
                    // shortcut: no camera yet; add it with a UIImagePickerController wrapper when asked.
                    Menu {
                        Button("Photo Library", systemImage: "photo.on.rectangle") { pickingPhotos = true }
                        Button("Files", systemImage: "folder") { importingFiles = true }
                    } label: { Label("Attach", systemImage: "plus") }
                    .labelStyle(.iconOnly).fontWeight(.semibold)
                    .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                    .disabled(!enabled)
                }
                HStack(alignment: .bottom, spacing: 6) {
                    ZStack(alignment: .topLeading) {
                        if previewing { ComposerPreview(text: input.wrappedValue, inset: 0) }
                        TextField(edit.post != nil ? "Edit message" : rootID == nil ? "Message \(channel.workspaceTitle)" : "Reply in thread…",
                                  text: input, selection: $selection, axis: .vertical)
                            .lineLimit(1...6)
                            .focused($focused)
                            // On the field, like the Mac: it keeps text drops and pastes, and passes files on.
                            .dropDestination(for: PickedFile.self) { files, _ in attach(files) }
                            .modifier(PasteFiles(action: attach))
                            // Keep the field alive and its height under the preview, so it keeps its caret and nothing moves.
                            .opacity(previewing ? 0 : 1)
                            .disabled(previewing).accessibilityHidden(previewing)
                    }
                    if previewing || !input.wrappedValue.isEmpty {
                        Button(previewing ? "Return to Editing" : "Preview", systemImage: previewing ? "eye.fill" : "eye") {
                            previewing.toggle()
                            focused = !previewing
                        }
                        .labelStyle(.iconOnly).foregroundStyle(previewing ? Color.accentColor : .secondary)
                    }
                    Button("Insert Emoji", systemImage: "face.smiling") { choosingEmoji = true }
                        .labelStyle(.iconOnly).foregroundStyle(.secondary).disabled(previewing)
                        .popover(isPresented: $choosingEmoji) {
                            EmojiChooser { name in
                                choosingEmoji = false
                                replace(selectedRange(in: input.wrappedValue), with: EmojiSearch.insertion(for: name))
                                focused = true
                            }
                            .presentationCompactAdaptation(.popover)
                        }
                }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    // One line matches the buttons' height and reads as a capsule, like Messages.
                    .frame(minHeight: buttonHeight)
                    .glassEffect(in: .rect(cornerRadius: buttonHeight / 2))
                Button(edit.post != nil ? "Save" : "Send", systemImage: edit.post != nil ? "checkmark" : "arrow.up") {
                    input.wrappedValue = ComposerToken.finishingSmiley(in: input.wrappedValue)
                    if edit.post != nil { Task { await edit.save(in: store) } }
                    else {
                        willSend()
                        Task { await send() }
                    }
                }
                .labelStyle(.iconOnly).fontWeight(.semibold)
                .buttonStyle(.glassProminent).buttonBorderShape(.circle).controlSize(.large)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { buttonHeight = $0 }
                .disabled(!canSend)
            }
        }
        .disabled(edit.saving)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .onChange(of: input.wrappedValue.isEmpty) { _, empty in if empty { previewing = false } }
        .onChange(of: input.wrappedValue) { old, new in
            // The field ignores a change made while it writes, so convert a typed smiley here.
            guard let converted = ComposerToken.convertingSmiley(typed: new, after: old) else { return }
            input.wrappedValue = converted.text
            if let caret = Range(converted.caret, in: converted.text) { selection = TextSelection(insertionPoint: caret.lowerBound) }
        }
        .onChange(of: edit.post?.id) { _, editing in
            previewing = false
            // Put the caret at the end of the message being edited.
            selection = editing == nil ? nil : TextSelection(insertionPoint: edit.text.endIndex)
            if editing != nil { focused = true }
        }
        // Compatible encoding hands over JPEG rather than HEIC, which Mattermost can't preview.
        .photosPicker(isPresented: $pickingPhotos, selection: $photos, selectionBehavior: .ordered,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible)
        .onChange(of: photos) {
            guard !photos.isEmpty else { return }
            let items = photos
            photos = []
            Task { await stage(items) }
        }
        .onChange(of: self.token) { _, next in if next != completed { completed = nil } }
        .task(id: token) {
            // People beyond the loaded transcript come from a search; emoji wait for the catalog.
            guard let token else { return }
            if token.trigger == ":" { await store.emoji.waitForCatalog(); return }
            guard token.trigger == "@", !token.query.isEmpty, !store.isOffline, let client = store.client else { return }
            do {
                try await Task.sleep(for: .milliseconds(180))
                let members = try await client.searchPeople(token.query, channelID: channel.id)
                if store.client === client { searchedPeople = (token, members) }
            } catch {}
        }
        .fileImporter(isPresented: $importingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): store.attachments.stage(urls, for: key)
            case .failure(let error): store.attachments.message = error.localizedDescription
            }
        }
    }

    private func complete(_ token: ComposerToken, with match: ComposerMatch) {
        guard let (replacement, range) = token.insertion(of: match.value, into: input.wrappedValue) else { return }
        let caret = replace(range, with: replacement)
        completed = ComposerToken(input.wrappedValue, selection: caret)
    }

    /// The selected text, or the end when the field has no caret, e.g. before it was first focused.
    private func selectedRange(in text: String) -> NSRange {
        guard case .selection(let range)? = selection?.indices, range.upperBound <= text.endIndex else {
            return NSRange(location: (text as NSString).length, length: 0)
        }
        return NSRange(range, in: text)
    }

    /// Replaces text in the field and puts the caret after the replacement.
    @discardableResult private func replace(_ range: NSRange, with replacement: String) -> NSRange {
        let updated = (input.wrappedValue as NSString).replacingCharacters(in: range, with: replacement)
        let caret = NSRange(location: range.location + (replacement as NSString).length, length: 0)
        input.wrappedValue = updated
        if let end = Range(caret, in: updated) { selection = TextSelection(insertionPoint: end.lowerBound) }
        return caret
    }

    private func stage(_ items: [PhotosPickerItem]) async {
        do {
            for item in items {
                guard let file = try await item.loadTransferable(type: PickedFile.self) else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                try await stage([file])
            }
        } catch { store.attachments.message = error.localizedDescription }
    }

    private func attach(_ files: [PickedFile]) {
        Task {
            do { try await stage(files) } catch { store.attachments.message = error.localizedDescription }
        }
    }

    private func stage(_ files: [PickedFile]) async throws {
        defer { for file in files { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) } }
        try await store.attachments.stage(urls: files.map(\.url), for: key)
    }

    private func send() async {
        guard let rootID else { await store.send(); return }
        do { _ = try await store.post(text: draft.wrappedValue, channelID: channel.id, rootID: rootID, stagingKey: key) }
        catch is BroadcastCancelled {}
        catch { store.showError(error) }
    }
}

/// A photo, video or file copied out of a picker, drop or paste, whose own file is deleted once the transfer ends.
private struct PickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { try PickedFile(copying: $0.file) }
        FileRepresentation(importedContentType: .movie) { try PickedFile(copying: $0.file) }
        FileRepresentation(importedContentType: .data) { try PickedFile(copying: $0.file) }
    }

    init(copying file: URL) throws {
        let dir = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appending(component: file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: url)
    }
}

private struct PasteFiles: ViewModifier {
    let action: ([PickedFile]) -> Void

    func body(content: Content) -> some View {
        // SwiftUI's paste destination arrived in iOS 27. On iOS 26 pasting attachments does nothing, by choice.
        if #available(iOS 27, *) { content.pasteDestination(for: PickedFile.self, action: action) }
        else { content }
    }
}
