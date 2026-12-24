import MFlowCore
import SwiftUI

extension ChatStore {
    /// Whether every team's followed threads have been listed at least once.
    var hasThreadDirectory: Bool {
        guard let loaded = inbox.snapshot.threadsLoaded else { return false }
        return channels.allSatisfy { $0.teamID.isEmpty || loaded[$0.teamID] != nil }
    }

    /// A complete catalog is only needed when the Threads screen is visible. Each team is stored as it
    /// arrives, so leaving the screen keeps the finished ones, and later visits ask only for changes.
    func refreshThreadDirectory() async throws {
        guard let client, let user, !isOffline, !channels.isEmpty else { return }
        var teams = Set(channels.map(\.teamID).filter { !$0.isEmpty })
        if teams.isEmpty { teams = Set(try await client.teamIDs(userID: user.id)) }

        var includesDirect = false
        var error: Error?
        for team in teams.sorted() {
            try Task.checkCancellation()
            guard self.client === client else { throw CancellationError() }
            let previous = inbox.snapshot.threads
            let started = Date.now
            // shortcut: threads edited, unfollowed or deleted elsewhere while disconnected stay as they were
            // for up to an hour. Follow them up one by one if that shows.
            let loaded = inbox.snapshot.threadsLoaded?[team].flatMap { (0..<3_600).contains(started.timeIntervalSince($0)) ? $0 : nil }
            // Team lists include DMs and group messages by default. If the first team
            // fails, the next successful request still needs to include them.
            var direct = !includesDirect
            var threads: [MMFollowedThread] = []
            var denied = false
            do {
                // The extra hour allows for a clock that differs from the server's.
                threads = try await client.followedThreads(userID: user.id, teamID: team, excludeDirect: includesDirect,
                                                           since: loaded?.addingTimeInterval(-3_600))
                includesDirect = true
            } catch let failure {
                if (failure as? MattermostError)?.isUnauthorized == true { throw failure }
                error = failure
                guard case let MattermostError.http(status, _) = failure, [403, 404].contains(status) else { continue }
                denied = true
                direct = false
            }
            try Task.checkCancellation()
            guard self.client === client else { throw CancellationError() }
            let covered = Set(channels.filter { $0.teamID == team || (direct && $0.teamID.isEmpty) }.map(\.id))
            let fetched = Dictionary(threads.filter { covered.contains($0.post.channelID) }.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
            var replace = Set(fetched.keys)
            if loaded == nil || denied { replace.formUnion(previous.values.filter { covered.contains($0.post.channelID) }.map(\.id)) }
            inbox.mergeThreadMemberships(fetched, teamIDs: fetched.mapValues { _ in team }, replacing: replace, previous: previous)
            if denied { inbox.setThreadsLoaded(nil, team: team) }
            // A thread in a channel that isn't known yet has to be listed again once it is.
            else if loaded == nil, threads.allSatisfy({ channel(withID: $0.post.channelID) != nil }) { inbox.setThreadsLoaded(started, team: team) }
        }
        if let error { throw error }
    }

    /// The single-thread endpoint returns 404 for both a missing membership and an unfollowed thread.
    func refreshThreadMembership(_ rootID: String, in channel: MMChannel) async throws -> String? {
        guard let client, let user, !isOffline else { return nil }
        let previous = inbox.snapshot.threads
        let team: String
        if channel.teamID.isEmpty {
            var teams = Set(channels.map(\.teamID).filter { !$0.isEmpty })
            if teams.isEmpty { teams = Set(try await client.teamIDs(userID: user.id)) }
            let cached = inbox.snapshot.threadTeams[rootID].flatMap { teams.contains($0) ? $0 : nil }
            guard let available = cached ?? teams.sorted().first else { return nil }
            team = available
        } else {
            team = channel.teamID
        }
        let thread = try await client.followedThread(rootID, teamID: team, userID: user.id)
        try Task.checkCancellation()
        guard self.client === client, channels.contains(where: { $0.id == channel.id }) else { throw CancellationError() }
        guard thread == nil || thread?.post.channelID == channel.id else { throw MattermostError.invalidResponse }
        let record = thread.map { [rootID: $0] } ?? [:]
        inbox.mergeThreadMemberships(record, teamIDs: thread == nil ? [:] : [rootID: team], replacing: [rootID], previous: previous)
        return team
    }
}

/// Names the team a channel belongs to, with its icon. Direct messages have no team.
/// Account-wide lists can keep this visible even when the sidebar is scoped.
struct ChannelTeamTag: View {
    let store: ChatStore
    let channel: MMChannel
    /// A separator after the tag, for a line that continues with other text.
    var separator = false
    var alwaysShowTeam = false
    @AppStorage("sidebarTeam") private var selectedTeam = ""

    var body: some View {
        if alwaysShowTeam || !store.workspaceTeams.contains(where: { $0.id == selectedTeam }) {
            tag
            if separator, !channel.isDM, channel.teamDisplayName != nil || store.workspaceTeams.contains(where: { $0.id == channel.teamID }) {
                Text(verbatim: "·").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var tag: some View {
        if !channel.isDM, let team = store.workspaceTeams.first(where: { $0.id == channel.teamID }) {
            HStack(spacing: 4) {
                TeamIcon(team: team, size: 14)
                Text(verbatim: team.name).lineLimit(1)
            }
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityElement(children: .combine).accessibilityLabel(Text("Team \(team.name)"))
        } else if !channel.isDM, let name = channel.teamDisplayName {
            Text(verbatim: name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

/// The conversation a message came from, alongside its author in Threads and Saved.
struct MessageChannelTag: View {
    let channel: MMChannel
    let fromMe: Bool

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: channel.type == "D" ? "person" : channel.channelSymbol).imageScale(.small)
            // The author's name already identifies the sender of an incoming DM.
            if channel.type == "D", !fromMe { Text("Direct message") }
            else { Text(verbatim: channel.workspaceTitle) }
        }
        .lineLimit(1).font(.caption.weight(.medium)).foregroundStyle(.secondary)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(.quaternary.opacity(0.7), in: Capsule())
    }
}

extension View {
    @ViewBuilder func workspaceFilter(_ prompt: LocalizedStringKey, id: String, text: Binding<String>, embedded: Bool) -> some View {
        let field = HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(prompt, text: text).textFieldStyle(.plain)
            if !text.wrappedValue.isEmpty {
                Button("Clear filter", systemImage: "xmark.circle.fill") { text.wrappedValue = "" }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .frame(minWidth: 170, idealWidth: 230, maxWidth: 260)
        if embedded {
            // A beside pane shares the window with another destination that may have its own search.
            safeAreaInset(edge: .top, spacing: 0) {
                field.background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 16).padding(.vertical, 6)
            }
        } else {
            toolbar {
                ToolbarItem(id: id, placement: .primaryAction) { field }
            }
        }
    }
}

struct InboxThreadsView: View {
    let store: ChatStore
    var embedded = false
    var openThread: (MMPost) -> Void
    @State private var loading = false
    @State private var loadError: String?
    @State private var retry = 0
    @State private var scope = Scope.all
    @State private var query = ""
    @State private var selectedID: String?
    @State private var rowDetails: [String: RowDetail] = [:]

    private struct DetailRequest: Equatable {
        let userID: String
        let teamID: String
        let lastReplyAt: Date
    }

    private struct RowDetail {
        let request: DetailRequest
        let thread: MMFollowedThread
    }
    /// Threads opened while unread stay in the Unread group, so the row does not move while it is being read.
    @State private var opened: Set<String> = []
    @FocusState private var listFocus: Bool
    @AppStorage("conversationInspectorWidth") private var inspectorWidth: Double = 360

    enum Scope: Hashable { case all, unread, mine }

    private struct Request: Equatable {
        let user: String?
        let inboxUser: String
        let channels: Set<String>
        let offline: Bool
        let revision: Int
        let retry: Int
    }

    private struct Section: Identifiable {
        let title: LocalizedStringKey
        let id: Int
        var threads: [MMFollowedThread] = []
    }

    private func unread(_ thread: MMFollowedThread) -> Int { store.inbox.snapshot.unreadReplyCount(thread) }
    private func isUnread(_ thread: MMFollowedThread) -> Bool { unread(thread) > 0 || opened.contains(thread.id) }

    private func visible(_ threads: [MMFollowedThread]) -> [MMFollowedThread] {
        let me = store.user?.id
        let needle = query.trimmingCharacters(in: .whitespaces)
        return threads.filter { thread in
            switch scope {
            case .all: true
            case .unread: isUnread(thread)
            case .mine: thread.post.userID == me
            }
        }.filter { thread in
            needle.isEmpty || thread.post.message.localizedCaseInsensitiveContains(needle)
                || author(thread.post).localizedCaseInsensitiveContains(needle)
                || store.channel(withID: thread.post.channelID)?.workspaceTitle.localizedCaseInsensitiveContains(needle) == true
        }
    }

    /// Unread first, then by the day of the latest reply.
    private func sections(_ threads: [MMFollowedThread]) -> [Section] {
        let calendar = Calendar.current
        let week = calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: .now)) ?? .distantPast
        var sections = [Section(title: "Unread", id: 0), Section(title: "Today", id: 1),
                        Section(title: "This week", id: 2), Section(title: "Earlier", id: 3)]
        for thread in threads {
            let index = isUnread(thread) ? 0 : calendar.isDateInToday(thread.lastReplyAt) ? 1 : thread.lastReplyAt >= week ? 2 : 3
            sections[index].threads.append(thread)
        }
        return sections.filter { !$0.threads.isEmpty }
    }

    private func author(_ post: MMPost) -> String {
        if post.userID == store.user?.id { return String(localized: "You") }
        return store.inbox.authors[post.userID]?.displayName ?? store.users[post.userID]?.displayName ?? String(localized: "Member")
    }

    var body: some View {
        let all = store.inbox.followedThreads
        let groups = sections(visible(all))
        let ordered = groups.flatMap(\.threads)
        let selected = ordered.first { $0.id == selectedID }
        let unreadCount = all.count { unread($0) > 0 }
        GeometryReader { geo in
            let split = geo.size.width >= 620
            HStack(spacing: 0) {
                list(groups, all: all, selected: split ? selected?.id : nil, split: split)
                    .frame(maxWidth: .infinity)
                if split, let selected, let channel = store.channel(withID: selected.post.channelID) {
                    Divider()
                    ChannelThread(store: store, channel: channel, rootID: selected.id, close: { selectedID = nil; listFocus = true })
                        .id(selected.id).environment(\.messageTeamID, channel.teamID)
                        .frame(width: min(inspectorWidth, geo.size.width - 300))
                }
            }
            .background {
                Color.clear.focusable().focusEffectDisabled().focused($listFocus)
                    .onKeyPress(phases: [.down]) { press in handle(press, in: ordered, split: split) }
                    .accessibilityHidden(true)
            }
        }
        .defaultFocus($listFocus, true)
        .onAppear { listFocus = true }
        .onChange(of: scope) { opened = [] }
        .task(id: Request(user: store.user?.id, inboxUser: store.inbox.snapshot.userID, channels: Set(store.channels.map(\.id)), offline: store.isOffline,
                          revision: store.threadFollowRevision, retry: retry)) {
            loadError = nil
            // Later refreshes are short and the list is already there, so they stay quiet.
            loading = !store.isOffline && !store.hasThreadDirectory
            do { try await store.refreshThreadDirectory() }
            catch { if !Task.isCancelled { loadError = error.localizedDescription } }
            if !Task.isCancelled { loading = false }
        }
        .navigationTitle("Threads")
        .navigationSubtitle(all.isEmpty ? Text("") : Text("\(unreadCount) unread · \(all.count) followed"))
        .workspaceFilter("Filter threads", id: "threads.filter", text: $query, embedded: embedded)
    }

    private var filters: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                WorkspaceFilterPill(title: String(localized: "All"), selected: scope == .all) { scope = .all }
                WorkspaceFilterPill(title: String(localized: "Unread"), selected: scope == .unread) { scope = .unread }
                WorkspaceFilterPill(title: String(localized: "Mine"), selected: scope == .mine) { scope = .mine }
                    .help("Mine shows threads you started")
            }
            Spacer(minLength: 0)
            if loading && !store.inbox.snapshot.threads.isEmpty {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Refreshing threads…").font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func list(_ groups: [Section], all: [MMFollowedThread], selected: String?, split: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let loadError {
                HStack {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(loadError).lineLimit(2)
                    Spacer()
                    Button("Retry") { retry += 1 }
                }.font(.callout).padding(.horizontal, 12).padding(.bottom, 6)
            }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(groups) { group in
                            Text(group.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .padding(.horizontal, 10).padding(.top, 10)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(group.threads) { thread in
                                row(thread, selected: thread.id == selected, split: split).id(thread.id)
                            }
                        }
                    }.padding(.horizontal, 14).padding(.bottom, 12)
                }
                .overlay {
                    if groups.isEmpty {
                        if all.isEmpty && loading { ProgressView("Loading followed threads…") }
                        else if all.isEmpty && loadError == nil {
                            ContentUnavailableView(store.isOffline ? "No cached followed threads" : "No followed threads",
                                                   systemImage: "bubble.left.and.bubble.right")
                        } else if !all.isEmpty {
                            ContentUnavailableView("No matching threads", systemImage: "line.3.horizontal.decrease")
                        }
                    }
                }
                .safeAreaBar(edge: .top, spacing: 0) { filters }
                .onChange(of: selectedID) { _, id in if let id { reader.scrollTo(id) } }
            }
            if split && !groups.isEmpty {
                Text("J K move · E mark read · Esc close · → open in channel")
                    .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    .padding(.horizontal, 18).padding(.vertical, 7)
            }
        }
    }

    private func row(_ thread: MMFollowedThread, selected: Bool, split: Bool) -> some View {
        let post = thread.post
        let channel = store.channel(withID: post.channelID)
        let count = unread(thread)
        let name = author(post)
        let text = post.message.split(whereSeparator: \.isNewline).joined(separator: " ")
        let line = text.isEmpty ? post.files.first?.name ?? String(localized: "Thread") : text
        let listedReplies = max(thread.replyCount ?? 0, post.replyCount)
        let detailRequest: DetailRequest?
        if listedReplies == 0, let user = store.user, let team = store.inbox.snapshot.threadTeams[thread.id] {
            detailRequest = DetailRequest(userID: user.id, teamID: team, lastReplyAt: thread.lastReplyAt)
        } else {
            detailRequest = nil
        }
        let cached = rowDetails[thread.id]
        let detail = cached?.request == detailRequest ? cached?.thread : nil
        let replies = max(listedReplies, detail?.replyCount ?? 0, detail?.post.replyCount ?? 0)
        let people = (detail?.participants ?? thread.participants ?? []).map(\.id).filter { $0 != post.userID }.prefix(4)
        return Button {
            if split { select(thread) } else { openThread(post) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Circle().fill(count > 0 ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.clear))
                    .frame(width: 7, height: 7).padding(.top, 14).accessibilityHidden(true)
                WorkspaceAvatar(name: name, id: post.userID, size: 36, user: post.userID)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: name).fontWeight(.semibold).authorLink(post.userID).lineLimit(1)
                        if let channel {
                            MessageChannelTag(channel: channel, fromMe: post.userID == store.user?.id)
                            ChannelTeamTag(store: store, channel: channel).layoutPriority(-1)
                        }
                        Spacer(minLength: 4)
                        Text(thread.lastReplyAt, format: .relative(presentation: .named))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    MessageText(source: line).fontWeight(count > 0 ? .semibold : .regular).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 8) {
                        if !people.isEmpty {
                            HStack(spacing: -5) {
                                ForEach(Array(people), id: \.self) { id in
                                    WorkspaceAvatar(name: store.users[id]?.displayName ?? "Member", id: id, size: 18, user: id)
                                        .overlay { Circle().strokeBorder(.background, lineWidth: 1.5) }
                                }
                            }.accessibilityHidden(true)
                        }
                        if replies > 0 {
                            Label { Text("^[\(replies) reply](inflect: true)") } icon: { Image(systemName: UnreadBadge.Kind.reply.symbol) }
                                .labelStyle(.titleAndIcon)
                        }
                        Spacer(minLength: 0)
                        if count > 0 { UnreadBadge(.reply, count: count) }
                    }.font(.caption).foregroundStyle(.secondary).padding(.top, 1)
                }
            }
            .padding(.leading, 8).padding(.trailing, 14).padding(.vertical, 10)
            .background(selected ? AnyShapeStyle(Color.accentColor.opacity(0.14)) : AnyShapeStyle(.quaternary.opacity(0.3)),
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if selected { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.6)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: store.isOffline ? nil : detailRequest) {
            guard !store.isOffline, let detailRequest, rowDetails[thread.id]?.request != detailRequest,
                  let client = store.client,
                  let result = try? await client.followedThread(thread.id, teamID: detailRequest.teamID, userID: detailRequest.userID),
                  !Task.isCancelled, store.client === client, result.post.channelID == post.channelID else { return }
            rowDetails[thread.id] = RowDetail(request: detailRequest, thread: result)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("Open in Channel") { openThread(post) }
            if let channel { MarkConversationReadButton(store: store, channel: channel, thread: thread) }
            OpenConversationWindowButton(route: .thread(containing: post))
        }
    }

    private func select(_ thread: MMFollowedThread) {
        if unread(thread) > 0 { opened.insert(thread.id) }
        selectedID = thread.id
        listFocus = true
    }

    private func handle(_ press: KeyPress, in threads: [MMFollowedThread], split: Bool) -> KeyPress.Result {
        if NSApp.keyWindow?.firstResponder is NSTextView { return .ignored }
        guard split, press.modifiers.isDisjoint(with: [.command, .control, .option]), !threads.isEmpty else { return .ignored }
        if press.key == .escape, selectedID != nil { selectedID = nil; return .handled }
        let index = threads.firstIndex { $0.id == selectedID }
        switch press.characters.lowercased() {
        case "j", "k":
            let down = press.characters.lowercased() == "j"
            let next = index.map { max(0, min(threads.count - 1, $0 + (down ? 1 : -1))) } ?? 0
            select(threads[next])
        case "e":
            guard let index, let channel = store.channel(withID: threads[index].post.channelID), !store.isOffline else { return .ignored }
            let thread = threads[index]
            Task {
                let result = await store.inbox.markRead(channel: channel, rootID: thread.id, through: thread.lastReplyAt)
                if case .failure(let error) = result, !(error is CancellationError) { store.showError(error) }
            }
        default:
            guard press.key == .rightArrow, let index else { return .ignored }
            openThread(threads[index].post)
        }
        return .handled
    }
}
