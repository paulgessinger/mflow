import MFlowCore
import SwiftUI

/// Keep the read boundaries from the click. Opening a foreground conversation in another
/// window can advance its live cursor while the popover is fetching an older unread page.
struct ChannelUnreadRequest: Identifiable {
    let id = UUID()
    let channel: MMChannel
    let snapshot: InboxSnapshot
    let reported: Int
    let cached: [MMPost]
    let upperBound: Date
    let mentions: Int
    let user: MMUser?

    @MainActor init(store: ChatStore, channel: MMChannel) {
        self.channel = channel
        snapshot = store.inbox.snapshot
        reported = snapshot.memberships[channel.id]?.unread(in: channel, collapsed: snapshot.collapsed && !InboxStore.isDirect(channel)) ?? 0
        mentions = store.inbox.mentions(in: channel)
        user = store.user
        cached = store.openingTimeline(in: channel.id) ?? []
        let cardLatest = snapshot.items.filter { $0.channel.id == channel.id }.flatMap(\.posts).map(\.createdAt).max()
        let threadLatest = snapshot.threads.values.filter { $0.post.channelID == channel.id }.map(\.lastReplyAt).max()
        // The directory can lag behind posts already on the server when the channel opens.
        // Keep known server timestamps too, in case this Mac's clock is behind Mattermost.
        upperBound = max(.now, channel.lastPostAt, cached.last?.createdAt ?? .distantPast,
                         cardLatest ?? .distantPast, threadLatest ?? .distantPast)
    }

    var cachedRows: UnreadActivityRows { UnreadActivityRows(request: self, posts: []) }

    /// Ordinary navigation needs an actionable target. The full activity list can fill in the rest on demand.
    func needsLookup(_ rows: UnreadActivityRows, previewing thread: ChannelThreadActivity?) -> Bool {
        (rows.isEmpty && rows.unlocatedCount > 0) ||
            (thread.map { $0.firstKnownUnreadReply == nil && (snapshot.threads[$0.id]?.unreadReplies ?? 0) > 0 } ?? false)
    }

    @MainActor fileprivate func unreadReplies(in rootID: String, store: ChatStore) async throws -> [MMPost] {
        guard let thread = snapshot.threads[rootID], thread.post.channelID == channel.id, thread.unreadReplies > 0,
              let client = store.client, store.user?.id == snapshot.userID else { return [] }
        func matching(_ posts: [MMPost]) -> [MMPost] {
            posts.filter {
                $0.channelID == channel.id && $0.rootID == rootID && $0.userID != snapshot.userID && !$0.isDeleted &&
                    $0.createdAt > thread.lastViewedAt && $0.createdAt <= min(thread.lastReplyAt, upperBound)
            }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        }
        let local = matching(await store.cachedThread(rootID, in: channel.id))
        try validate(store, client)
        if !local.isEmpty || store.isOffline { return local }
        let posts = try await client.thread(rootID, unreadAfter: thread.lastViewedAt)
        try validate(store, client)
        return matching(posts)
    }

    @MainActor private func validate(_ store: ChatStore, _ client: MattermostClient) throws {
        try Task.checkCancellation()
        guard store.client === client, store.user?.id == snapshot.userID else { throw CancellationError() }
    }

    @MainActor func resolve(in store: ChatStore, posts: [MMPost] = [],
                            previewing threadID: String? = nil,
                            onCached: ((UnreadActivityRows) -> Void)? = nil) async throws -> UnreadActivityRows {
        guard let client = store.client, store.user?.id == snapshot.userID else { throw CancellationError() }
        var known = posts
        if cached.isEmpty && known.isEmpty { known = await store.loadCachedTimeline(in: channel.id) }
        try validate(store, client)
        var rows = UnreadActivityRows(request: self, posts: known)
        onCached?(rows)
        var threadPosts: [MMPost] = []
        if let threadID, rows.threads.first(where: { $0.id == threadID })?.firstKnownUnreadReply == nil {
            // A thread root remains actionable when its replies are temporarily unavailable.
            threadPosts = (try? await unreadReplies(in: threadID, store: store)) ?? []
            try validate(store, client)
            rows = UnreadActivityRows(request: self, posts: known + threadPosts)
            onCached?(rows)
        }
        guard !store.isOffline, rows.unlocatedCount > 0, let member = snapshot.memberships[channel.id] else { return rows }

        let fetched = try await client.unreadPosts(userID: snapshot.userID, channelID: channel.id, since: member.lastViewedAt,
                                                   collapsed: false, fromLatestPage: true)
        try validate(store, client)
        // The server page supersedes cached transcript rows. Keep parent posts for thread titles.
        let roots = Set(fetched.lazy.map(\.rootID).filter { !$0.isEmpty })
        let titles = (cached + known).filter { roots.contains($0.id) }
        rows = UnreadActivityRows(request: self, posts: titles + fetched + threadPosts, includeOpeningCache: false)
        guard rows.unlocatedCount > 0, rows.messages.isEmpty else { return rows }

        let current = try await client.membership(in: channel.id, userID: snapshot.userID)
        try validate(store, client)
        let collapsed = snapshot.collapsed && !InboxStore.isDirect(channel)
        let remaining = current.unread(in: channel, collapsed: collapsed)
        let mentions = (snapshot.collapsed ? current.mentionCountRoot : nil) ?? current.mentionCount
        if remaining == 0 && mentions == 0 {
            rows.unlocatedCount = 0
            if store.channel(withID: channel.id) == channel {
                store.inbox.confirmReadMembership(current, replacing: member, channel: channel, userID: snapshot.userID)
            }
        } else if current.lastViewedAt < member.lastViewedAt {
            // The server may have an older explicit unread marker than the cached membership.
            let earlier = try await client.unreadPosts(userID: snapshot.userID, channelID: channel.id, since: current.lastViewedAt, collapsed: false)
            try validate(store, client)
            rows = UnreadActivityRows(request: self, posts: titles + fetched + earlier + threadPosts, includeOpeningCache: false, member: current)
        } else {
            rows.unlocatedCount = min(rows.unlocatedCount, max(remaining, mentions))
        }
        return rows
    }
}

#if os(macOS)
struct ChannelUnreadButton<Label: View>: View {
    let store: ChatStore
    let channel: MMChannel
    let reason: Text?
    let open: (JumpRoute) -> Void
    @ViewBuilder let label: () -> Label
    @State private var request: ChannelUnreadRequest?

    var body: some View {
        Button { request = ChannelUnreadRequest(store: store, channel: channel) } label: { label() }
            .buttonStyle(.borderless).pointerStyle(.link)
            .help(reason.map { Text("\($0) · Show unread activity") } ?? Text("Show unread activity"))
            .accessibilityLabel("Show unread activity in \(channel.workspaceTitle)")
            .accessibilityValue(reason ?? Text(verbatim: ""))
            .popover(item: $request) { request in
                ChannelUnreadActivity(store: store, request: request) { route in
                    self.request = nil
                    open(route)
                }
            }
    }
}
#endif

struct UnreadActivityRows {
    let threads: [ChannelThreadActivity]
    let messages: [MMPost]
    let unreadPostIDs: Set<String>
    fileprivate(set) var unlocatedCount: Int
    fileprivate let locatedPosts: [MMPost]
    var isEmpty: Bool { messages.isEmpty && threads.isEmpty }

    init(request: ChannelUnreadRequest, posts: [MMPost], includeOpeningCache: Bool = true, member: MMMembership? = nil) {
        let channel = request.channel
        var snapshot = request.snapshot
        if let member { snapshot.memberships[channel.id] = member }
        let membership = snapshot.memberships[channel.id]
        let collapsed = snapshot.collapsed && !InboxStore.isDirect(channel)
        let reported = member?.unread(in: channel, collapsed: collapsed) ?? request.reported
        let reportedMentions = member.map { (snapshot.collapsed ? $0.mentionCountRoot : nil) ?? $0.mentionCount } ?? request.mentions
        let allCards = snapshot.items.filter { $0.channel.id == channel.id }
        let cards = allCards.filter { $0.root == nil }
        let cardPosts = cards.flatMap(\.posts)
        let known = (includeOpeningCache ? request.cached : []) + posts
        let candidates = (allCards.flatMap(\.posts) + known).filter { $0.channelID == channel.id && $0.createdAt <= request.upperBound }
        let byID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            .filter { !$0.value.isDeleted }
        let cardIDs = Set(cardPosts.map(\.id))
        var mentionIDs = Set(cards.filter { $0.kind == .mentions }.flatMap(\.posts).map(\.id))
        if reportedMentions > 0, let membership, let user = request.user {
            let match = InboxMentionMatcher(user: user, keywords: user.mentionKeys.joined(separator: ","),
                                            directOnly: false, broadcast: membership.notifyProps["ignore_channel_mentions"] != "on")
            for post in byID.values where post.userID != user.id && post.createdAt > membership.lastViewedAt && match.matches(post.message) {
                mentionIDs.insert(post.id)
            }
        }
        threads = snapshot.channelThreadActivity(in: channel, posts: known, through: request.upperBound, mentioned: mentionIDs)
        messages = byID.values.filter { post in
            post.rootID.isEmpty && post.userID != snapshot.userID && (cardIDs.contains(post.id) || mentionIDs.contains(post.id) ||
                (reported > 0 && membership.map { post.createdAt > $0.lastViewedAt } == true))
        }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        unreadPostIDs = Set(messages.map(\.id)).union(threads.flatMap(\.unreadReplyIDs))
        let locatedIDs = unreadPostIDs.union(threads.map(\.id))
        locatedPosts = byID.values.filter { locatedIDs.contains($0.id) }
        let includeReplies = !collapsed || membership?.msgCountRoot == nil || channel.totalMsgCountRoot == nil
        let counted = includeReplies ? unreadPostIDs.filter { id in
            guard let post = byID[id], let membership else { return false }
            return post.createdAt > membership.lastViewedAt
        }.count : messages.count
        let knownMentions = mentionIDs.intersection(unreadPostIDs).count
        unlocatedCount = max(0, reported - counted, reportedMentions - knownMentions)
    }
}

struct UnreadMessagesDivider: View {
    static func firstUnread(in posts: [MMPost], after boundary: Date?, excluding rootID: String? = nil) -> MMPost? {
        // A never-opened channel starts at the bottom. A known unread thread with a zero
        // cursor starts at its first reply, even if its complete history arrived after opening.
        guard let boundary, rootID != nil || boundary.timeIntervalSince1970 > 0 else { return nil }
        return posts.first { $0.id != rootID && $0.createdAt > boundary }
    }

    var body: some View {
        HStack(spacing: 8) {
            line
            Text("New messages")
                .font(.caption.weight(.semibold)).fixedSize()
                .padding(.horizontal, 9).padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.13), in: Capsule())
            line
        }
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .accessibilityElement(children: .ignore).accessibilityLabel("Unread messages start here")
    }

    private var line: some View {
        Capsule().fill(Color.accentColor.opacity(0.8)).frame(height: 1.5)
    }
}

#if os(macOS)
struct ChannelUnreadActivity: View {
    let store: ChatStore
    let request: ChannelUnreadRequest
    private let initialRows: UnreadActivityRows?
    let open: (JumpRoute) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var rows: UnreadActivityRows
    @State private var replyPreviews: [String: MMPost] = [:]
    @State private var loading = true
    @State private var failure: String?
    @State private var retry = 0
    @State private var markingRead = false

    init(store: ChatStore, request: ChannelUnreadRequest, rows: UnreadActivityRows? = nil, open: @escaping (JumpRoute) -> Void) {
        self.store = store
        self.request = request
        initialRows = rows
        self.open = open
        _rows = State(initialValue: rows ?? request.cachedRows)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Unread activity").font(.headline)
                Spacer(minLength: 8)
                if loading { ProgressView().controlSize(.small).accessibilityLabel("Checking unread activity") }
            }
            Text(verbatim: request.channel.workspaceTitle).font(.subheadline).foregroundStyle(.secondary)
            Divider()
            if !rows.threads.isEmpty || !rows.messages.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if !rows.threads.isEmpty {
                            Text("Unread replies").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(rows.threads) { thread in
                                let reply = thread.firstKnownUnreadReply ?? replyPreviews[thread.id]
                                if let post = reply ?? thread.root {
                                    row(post: post, replies: thread.unreadCount, showsThreadTitle: reply == nil) {
                                        open(.thread(channelID: request.channel.id, rootID: thread.id, replyID: reply?.id))
                                    }
                                    .task(id: store.isOffline) {
                                        guard reply == nil, let posts = try? await request.unreadReplies(in: thread.id, store: store),
                                              let first = posts.first, !Task.isCancelled else { return }
                                        replyPreviews[thread.id] = first
                                        await store.resolveAuthors([first])
                                    }
                                }
                            }
                        }
                        if !rows.messages.isEmpty {
                            Text("Unread messages").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .padding(.top, rows.threads.isEmpty ? 0 : 6)
                            ForEach(rows.messages) { post in
                                row(post: post, replies: nil) {
                                    open(.message(channelID: request.channel.id, postID: post.id))
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
                if !loading, rows.unlocatedCount > 0, failure == nil, !store.isOffline {
                    Text("^[\(rows.unlocatedCount) additional unread message](inflect: true) reported without a matching post.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else if !loading, failure == nil, !store.isOffline {
                if rows.unlocatedCount > 0 {
                    Text("Mattermost reports ^[\(rows.unlocatedCount) unread message](inflect: true).")
                    Text("No matching posts were returned.").foregroundStyle(.secondary)
                } else if request.snapshot.keptUnread?.contains(request.channel.id) == true {
                    Text("Unread conversation").foregroundStyle(.secondary)
                } else {
                    Text("No unread messages.").foregroundStyle(.secondary)
                }
                if rows.unlocatedCount > 0 || request.snapshot.keptUnread?.contains(request.channel.id) == true {
                    Button("Mark channel as read") {
                        guard store.user?.id == request.snapshot.userID,
                              let channel = store.channels.first(where: { $0.id == request.channel.id }) else { return }
                        markingRead = true
                        Task {
                            let result = await store.inbox.markRead(channel: channel, through: channel.lastPostAt)
                            markingRead = false
                            switch result {
                            case .success: dismiss()
                            case .failure(let error): failure = error.localizedDescription
                            }
                        }
                    }.disabled(markingRead)
                }
            }
            if let failure {
                Text(verbatim: failure).font(.callout).foregroundStyle(.secondary)
                Button("Retry") { retry += 1 }
            } else if store.isOffline {
                Text("Offline · Showing cached activity").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14).frame(width: 340, alignment: .leading)
        .messageReferenceNavigation(store: store, open: open)
        .task(id: retry) { await load() }
    }

    private func row(post: MMPost, replies: Int?, showsThreadTitle: Bool = false, action: @escaping () -> Void) -> some View {
        let text = post.message.split(whereSeparator: \.isNewline).first.map(String.init) ?? post.files.first?.name ?? String(localized: "Attachment")
        let author = (store.users[post.userID] ?? request.snapshot.authors[post.userID])?.displayName
        return Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                if showsThreadTitle { Text("Thread title").font(.caption).foregroundStyle(.secondary) }
                Text(verbatim: text).fontWeight(.medium).lineLimit(2)
                HStack(spacing: 6) {
                    if let author { Text(verbatim: author).lineLimit(1).authorLink(post.userID) }
                    if let replies {
                        UnreadBadge(.reply, count: replies)
                    }
                    Spacer(minLength: 2)
                    Text(post.createdAt.formatted(date: .abbreviated, time: .shortened)).lineLimit(1)
                }.font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).pointerStyle(.link).accessibilityElement(children: .combine)
    }

    private func load() async {
        loading = true
        failure = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            if let initialRows, initialRows.unlocatedCount == 0 {
                rows = initialRows
            } else {
                rows = try await request.resolve(in: store, posts: initialRows?.locatedPosts ?? []) { rows = $0 }
            }
            await store.resolveAuthors(rows.messages + rows.threads.compactMap { $0.firstKnownUnreadReply ?? $0.root })
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}
#endif
