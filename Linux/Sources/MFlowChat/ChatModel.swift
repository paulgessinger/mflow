import Foundation
import MFlowCore

/// The signed-in workspace: channels, loaded messages, unread counts and delivery.
/// Each window looks at it through its own `Conversation`.
@MainActor
package final class ChatModel {
    package enum Change: Hashable { case sidebar, connection, saved, inbox, search }
    package enum Connection: Equatable { case connecting, live, offline(String) }

    package let service: any ChatService
    package var onChange: (Change) -> Void = { _ in }
    package var onProblem: (String) -> Void = { _ in }
    package var onSessionExpired: () -> Void = {}
    package var onNotice: (Notice) -> Void = { _ in }
    /// The person has read what a notice from this place was about.
    package var onNoticeSeen: (_ place: String) -> Void = { _ in }

    package private(set) var me: MMUser?
    package private(set) var channels: [MMChannel] = []
    package private(set) var connection = Connection.connecting { didSet { if connection != oldValue { onChange(.connection) } } }
    package private(set) var collapsed = true
    package internal(set) var users: [String: MMUser] = [:]
    /// Emoji defined on this server, by name.
    package private(set) var customEmoji: [String: String] = [:]
    /// Limits the sidebar to one team. Empty for all teams.
    package var teamID = "" { didSet { if teamID != oldValue { onChange(.sidebar) } } }

    struct Timeline {
        var posts: [MMPost] = []
        var hasOlder = true
        /// Only for a part further back, which continues towards the newest messages.
        var hasNewer = false
        /// Events may have been missed, so reload before relying on it.
        var isStale = false
    }
    struct Counts: Equatable {
        var unread = 0
        var mentions = 0
        var lastViewed = Date.distantPast
        var isMuted = false
        /// The person's notification settings for this conversation.
        var props: [String: String] = [:]
        /// The server's own numbers, as of the last refresh.
        var server: ServerCount?
    }
    /// How many messages a conversation has, how many of them the server takes for read, and until when.
    struct ServerCount: Equatable {
        var total: Int
        var read: Int
        var viewed: Date
    }
    struct Outgoing {
        let post: MMPost
        var failure: String?
        var files: [URL] = []
        /// What has already arrived, so that trying again does not send it twice.
        var uploaded: [URL: [String]] = [:]
    }
    private struct Pane { weak var conversation: Conversation? }

    private var panes: [Pane] = []
    /// The newest messages by conversation. Parts further back have the ID of the message they were opened for after a "#".
    var timelines: [String: Timeline] = [:]
    /// Threads that are open in some window, by their first message.
    var threads: [String: [MMPost]] = [:]
    private(set) var counts: [String: Counts] = [:]
    /// The server's numbers when a conversation was last read here.
    private var readMarks: [String: ServerCount] = [:]
    private(set) var outgoing: [Outgoing] = []
    /// Messages whose replies are hidden.
    private(set) var foldedThreads: Set<String> = []
    private(set) var failures: [String: String] = [:]
    var lastPost: [String: Date] = [:]
    /// Favorites belong to a team. A direct message can be one in several teams.
    var favorites: [String: Set<String>] = [:]
    private(set) var savedIDs: Set<String> = []
    private var savedPosts: [MMPost] = []
    package private(set) var searchTerms = ""
    package private(set) var searchFailure: String?
    package private(set) var isSearching = false
    private var foundPosts: [MMPost] = []
    private var foundPages = 0
    private var hasMoreFound = false
    /// Followed threads with new replies, by their first message.
    var unreadThreads: [String: UnreadThread] = [:] {
        didSet {
            repliesByChannel = unreadThreads.values.reduce(into: [:]) { result, unread in
                let old = result[unread.channelID] ?? (0, 0)
                result[unread.channelID] = (old.unread + unread.thread.unreadReplies, old.mentions + (unread.thread.unreadMentions ?? 0))
            }
        }
    }
    private(set) var repliesByChannel: [String: (unread: Int, mentions: Int)] = [:]
    var threadRevision = 0
    var pendingThreads: Task<Void, Never>?
    var teamIDs: [String] = []
    private(set) var presence: MMPresence?
    var matchers: [Bool: MentionMatcher] = [:]
    /// Messages waiting for `decideNotices`.
    var undecided: [MMPost] = []
    /// The messages of each place in the Inbox, with the version they were fetched for.
    var inbox: [String: (version: String, root: MMPost?, posts: [MMPost])] = [:]
    package var isLoadingInbox = false
    package var inboxFailure: String?
    var reloadsInbox = false
    private var savedPages = 0
    package private(set) var isLoadingSaved = false
    private var hasMoreSaved = true
    private var loading: Set<String> = []
    private var requestedUsers: Set<String> = []
    private var revision = 0
    private var tasks: [Task<Void, Never>] = []
    private var deliveries: [String: Task<Void, Never>] = [:]
    private var pendingRefresh: Task<Void, Never>?
    private var pendingReload: Task<Void, Never>?
    private(set) var isStopped = false
    private var feed: (any LiveFeed)?

    package init(service: any ChatService) { self.service = service }

    // MARK: - Windows

    package func makeConversation() -> Conversation {
        let conversation = Conversation(model: self)
        panes.removeAll { $0.conversation == nil }
        panes.append(Pane(conversation: conversation))
        return conversation
    }

    var conversations: [Conversation] { panes.compactMap(\.conversation) }

    private func timelineChanged(_ channelID: String) {
        for pane in conversations where pane.channelID == channelID { pane.onChange(.timeline) }
    }

    private func threadChanged(_ rootID: String) {
        for pane in conversations where pane.rootID == rootID { pane.onChange(.thread) }
    }

    private func everythingChanged() {
        for pane in conversations { pane.onChange(.timeline); pane.onChange(.thread) }
        for change in [Change.sidebar, .saved, .inbox, .search] { onChange(change) }
    }

    private func markVisibleRead() { for pane in conversations { pane.markRead() } }

    // MARK: - Lifecycle

    package func start() {
        tasks.append(Task { [weak self] in
            await self?.connect()
            while let self, !self.isStopped {
                try? await Task.sleep(for: .seconds(self.connection == .live ? 120 : 45))
                guard !Task.isCancelled else { return }
                await self.refresh()
            }
        })
    }

    package func stop() {
        isStopped = true
        for task in tasks + [pendingRefresh, pendingReload, pendingThreads].compactMap({ $0 }) { task.cancel() }
        tasks = []
        feed?.close()
        feed = nil
    }

    private func connect() async {
        var retry = 1
        while !isStopped, !Task.isCancelled {
            do {
                let user = try await service.currentUser()
                setUser(user)
                collapsed = (try? await service.collapsedThreadsEnabled(userID: user.id)) ?? true
                tasks.append(Task { [weak self] in await self?.listen() })
                tasks.append(Task { [weak self] in await self?.loadExtras() })
                await refresh()
                return
            } catch {
                guard !handle(error) else { return }
                connection = .offline(ErrorText.describe(error))
                try? await Task.sleep(for: .seconds(retry))
                retry = min(60, retry * 2)
            }
        }
    }

    private func setUser(_ user: MMUser) {
        me = user
        users[user.id] = user
        matchers = [:]
    }

    /// Saved messages and the server's own emoji, which conversations can do without at first.
    private func loadExtras() async {
        await refreshSavedIDs()
        if let emoji = try? await service.customEmoji(), !emoji.isEmpty {
            customEmoji = Dictionary(emoji.map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first })
            everythingChanged()
        }
    }

    /// Reports an expired session once. Returns whether the error ended the session.
    @discardableResult
    func handle(_ error: any Error) -> Bool {
        guard (error as? MattermostError)?.isUnauthorized == true else { return false }
        if !isStopped {
            stop()
            onSessionExpired()
        }
        return true
    }

    private func report(_ problem: String, _ error: any Error) {
        if !handle(error) { onProblem("\(problem) \(ErrorText.describe(error))") }
    }

    package func refresh() async {
        guard let me, !isStopped else { return }
        let started = revision
        do {
            async let directory = service.channelsWithPartners(for: me.id, username: me.username)
            async let members = service.memberships(userID: me.id)
            let ((found, partners), memberships) = try await (directory, members)
            users.merge(partners) { _, new in new }
            channels = found
            let byChannel = Dictionary(memberships.map { ($0.channelID, $0) }, uniquingKeysWith: { first, _ in first })
            let before = counts
            counts = [:]
            for channel in found {
                lastPost[channel.id] = max(channel.lastPostAt, lastPost[channel.id] ?? .distantPast)
                guard let member = byChannel[channel.id] else { continue }
                let (unread, numbers) = unread(in: channel, member)
                let mentions = collapsed ? member.mentionCountRoot ?? member.mentionCount : member.mentionCount
                counts[channel.id] = Counts(unread: unread, mentions: unread == 0 ? 0 : mentions, lastViewed: member.lastViewedAt,
                                            isMuted: member.notifyProps["mark_unread"] == "mention", props: member.notifyProps, server: numbers)
                if unread == 0, before[channel.id]?.unread ?? 0 > 0 { onNoticeSeen(channel.id) }
            }
            onChange(.sidebar)
            markVisibleRead()
            presence = (try? await service.statuses(for: [me.id]))?[me.id] ?? presence
            await refreshFavorites()
            await refreshThreads()
            decideNotices()
            // The counts were fetched while something changed, so ask again shortly.
            if revision != started { scheduleRefresh(after: 5) }
        } catch {
            if !handle(error), connection != .live { connection = .offline(ErrorText.describe(error)) }
        }
    }

    /// What is new in a conversation according to the server, corrected for what was read here.
    ///
    /// The server counts all messages, and separately those outside of threads. It ignores that a conversation was
    /// opened unless the first number has something new. Where the two disagree, it would stay unread forever.
    private func unread(in channel: MMChannel, _ member: MMMembership) -> (Int, ServerCount) {
        var unread = member.unread(in: channel, collapsed: collapsed)
        if collapsed, channel.totalMsgCount > 0, member.mentionCount == 0 { unread = min(unread, max(0, channel.totalMsgCount - member.msgCount)) }
        let numbers = if collapsed, let total = channel.totalMsgCountRoot, let read = member.msgCountRoot {
            ServerCount(total: total, read: read, viewed: member.lastViewedAt)
        } else { ServerCount(total: channel.totalMsgCount, read: member.msgCount, viewed: member.lastViewedAt) }
        if let mark = readMarks[channel.id] {
            // Numbers that go back mean that it was marked as unread in another app.
            if numbers.read < mark.read || numbers.viewed < mark.viewed { readMarks[channel.id] = nil }
            else {
                unread = min(unread, max(0, numbers.total - mark.total))
                readMarks[channel.id] = ServerCount(total: mark.total, read: numbers.read, viewed: numbers.viewed)
            }
        }
        return (unread, numbers)
    }

    private func refreshFavorites() async {
        guard let me, let teams = try? await service.teamIDs(userID: me.id) else { return }
        teamIDs = teams
        var found: [String: Set<String>] = [:]
        for team in teams {
            guard let ids = try? await service.favorites(userID: me.id, teamID: team) else { return }
            found[team] = ids
        }
        guard found != favorites else { return }
        favorites = found
        onChange(.sidebar)
    }

    private func scheduleRefresh(after seconds: Double) {
        pendingRefresh?.cancel()
        pendingRefresh = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    // MARK: - Live updates

    private func listen() async {
        var retry = 1
        var hasConnected = false
        while !isStopped, !Task.isCancelled {
            do {
                let feed = try service.openFeed()
                self.feed = feed
                defer { feed.close() }
                while !isStopped, !Task.isCancelled {
                    let event = try await feed.receive()
                    if connection != .live {
                        connection = .live
                        retry = 1
                        if hasConnected { recoverMissedEvents() }
                        hasConnected = true
                    }
                    receive(event)
                }
            } catch {
                guard !isStopped, !Task.isCancelled else { return }
                connection = .offline("Reconnecting…")
            }
            try? await Task.sleep(for: .seconds(retry))
            retry = min(60, retry * 2)
        }
    }

    private func recoverMissedEvents() {
        for id in timelines.keys { timelines[id]?.isStale = true }
        scheduleRefresh(after: 0)
        reloadVisible(after: 0)
    }

    private func reloadVisible(after seconds: Double) {
        pendingReload?.cancel()
        pendingReload = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            for id in Set(self.conversations.filter { !$0.isThreadOnly }.compactMap(\.channelID)) { await self.loadLatest(id) }
            for root in Set(self.conversations.compactMap(\.rootID)) { await self.loadThread(root) }
        }
    }

    package func receive(_ event: MMLiveEvent) {
        switch event.event {
        case "posted":
            if let post = event.post { receivePost(post) }
        case "post_edited":
            if let post = event.post { replace(post) }
        case "post_deleted":
            if let post = event.post { remove(post) }
        case "reaction_added", "reaction_removed":
            if conversations.contains(where: { $0.channelID == event.channelID }) { reloadVisible(after: 1) }
        case "user_updated":
            guard let user = event.updatedUser else { break }
            users[user.id] = user
            everythingChanged()
            // The event leaves out private settings, such as the words that count as mentions.
            if user.id == me?.id { Task { if let user = try? await service.currentUser() { setUser(user) } } }
        case "status_change":
            if event.userID == me?.id { presence = event.presence }
        case "thread_updated", "thread_read_changed", "thread_follow_changed":
            scheduleThreads(after: 0.5)
        case "preferences_changed", "preferences_deleted":
            Task { await refreshSavedIDs() }
        case "channel_viewed", "multiple_channels_viewed", "channel_created", "channel_deleted", "channel_updated", "direct_added",
             "group_added", "user_added", "user_removed", "channel_member_updated", "sidebar_category_updated":
            scheduleRefresh(after: 1)
        case "post_unread":
            if let id = event.channelID { readMarks[id] = nil }
            scheduleRefresh(after: 1)
        default:
            break
        }
    }

    private func receivePost(_ post: MMPost) {
        revision += 1
        outgoing.removeAll { $0.post.id == post.pendingPostID }
        let isNew = timelines[post.channelID]?.posts.contains { $0.id == post.id } != true
        insert(post)
        lastPost[post.channelID] = max(post.createdAt, lastPost[post.channelID] ?? .distantPast)
        if !channels.contains(where: { $0.id == post.channelID }) { scheduleRefresh(after: 0) }
        let countsHere = !collapsed || post.rootID.isEmpty
        if isNew, countsHere, post.userID != me?.id, !post.type.hasPrefix("system_") {
            var count = counts[post.channelID] ?? Counts()
            count.unread += 1
            if isDirect(post.channelID) || mentionsMe(post.message, in: post.channelID) { count.mentions += 1 }
            counts[post.channelID] = count
            markVisibleRead()
        }
        if isNew {
            if !post.rootID.isEmpty { scheduleThreads(after: 0.5) }
            considerNotice(post)
        }
        onChange(.sidebar)
        resolveUsers([post.userID])
    }

    /// Adds a post to the loaded conversation and open thread it belongs to.
    private func insert(_ post: MMPost) {
        if var timeline = timelines[post.channelID] {
            Self.merge(post, into: &timeline.posts)
            timelines[post.channelID] = timeline
        }
        if !post.rootID.isEmpty {
            if var thread = threads[post.rootID] {
                Self.merge(post, into: &thread)
                threads[post.rootID] = thread
                threadChanged(post.rootID)
            }
        }
        timelineChanged(post.channelID)
    }

    private static func merge(_ post: MMPost, into posts: inout [MMPost]) {
        if let index = posts.firstIndex(where: { $0.id == post.id }) { posts[index] = post; return }
        let index = posts.lastIndex { ($0.createdAt, $0.id) < (post.createdAt, post.id) }.map { $0 + 1 } ?? 0
        posts.insert(post, at: index)
    }

    private func replace(_ post: MMPost) { change(post.id, in: post.channelID) { _ in post } }

    /// Changes a message everywhere it is shown.
    private func change(_ id: String, in channelID: String, _ body: (MMPost) -> MMPost) {
        for key in timelines.keys where Self.channelID(of: key) == channelID {
            guard let index = timelines[key]!.posts.firstIndex(where: { $0.id == id }) else { continue }
            timelines[key]!.posts[index] = body(timelines[key]!.posts[index])
            timelineChanged(channelID)
        }
        for (root, posts) in threads {
            guard let index = posts.firstIndex(where: { $0.id == id }) else { continue }
            threads[root]![index] = body(posts[index])
            threadChanged(root)
        }
        if let index = savedPosts.firstIndex(where: { $0.id == id }) {
            savedPosts[index] = body(savedPosts[index])
            onChange(.saved)
        }
        if let index = foundPosts.firstIndex(where: { $0.id == id }) {
            foundPosts[index] = body(foundPosts[index])
            onChange(.search)
        }
        for (place, content) in inbox {
            guard let index = content.posts.firstIndex(where: { $0.id == id }) else { continue }
            inbox[place]!.posts[index] = body(content.posts[index])
            onChange(.inbox)
        }
    }

    private func remove(_ post: MMPost) {
        for key in timelines.keys where Self.channelID(of: key) == post.channelID {
            timelines[key]!.posts.removeAll { $0.id == post.id || $0.rootID == post.id }
        }
        unreadThreads[post.id] = nil
        for pane in conversations where pane.rootID == post.id { pane.closeThread() }
        if threads[post.rootID] != nil {
            threads[post.rootID]?.removeAll { $0.id == post.id }
            threadChanged(post.rootID)
        }
        timelineChanged(post.channelID)
        if savedPosts.contains(where: { $0.id == post.id }) {
            savedPosts.removeAll { $0.id == post.id }
            onChange(.saved)
        }
        foundPosts.removeAll { $0.id == post.id }
        for place in inbox.keys { inbox[place]!.posts.removeAll { $0.id == post.id } }
        onChange(.search)
        onChange(.inbox)
    }

    package func isDirect(_ channelID: String) -> Bool {
        channels.first { $0.id == channelID }.map { $0.type == "D" || $0.type == "G" } ?? false
    }

    // MARK: - Loading messages

    /// The conversation that loaded messages belong to.
    private static func channelID(of key: String) -> String { key.split(separator: "#").first.map(String.init) ?? key }

    package func isLoading(_ key: String) -> Bool { loading.contains(key) }

    func loadLatest(_ channelID: String) async {
        guard loading.insert(channelID).inserted else { return }
        defer { loading.remove(channelID); timelineChanged(channelID) }
        failures[channelID] = nil
        timelineChanged(channelID)
        do {
            let page = try await service.messages(in: channelID, before: nil)
            var timeline = Timeline(posts: page.posts, hasOlder: page.hasOlder)
            if let existing = timelines[channelID], let first = page.posts.first, existing.posts.contains(where: { $0.id == first.id }) {
                // The pages meet, so keep what was already loaded further back.
                timeline.posts = existing.posts.filter { ($0.createdAt, $0.id) < (first.createdAt, first.id) } + page.posts
                timeline.hasOlder = existing.hasOlder
            }
            timelines[channelID] = timeline
            resolveUsers(page.posts.map(\.userID))
            markVisibleRead()
            await fillScreen(channelID)
        } catch {
            if !handle(error) { failures[channelID] = ErrorText.describe(error) }
        }
    }

    /// A page can consist mostly of hidden thread replies. Fetch more until even a tall window can scroll.
    private func fillScreen(_ channelID: String) async {
        for _ in 0..<6 {
            guard collapsed, let timeline = timelines[channelID], timeline.hasOlder,
                  timeline.posts.count(where: { $0.rootID.isEmpty }) < 50 else { return }
            guard await fetchOlder(channelID) else { return }
        }
    }

    func loadOlder(_ id: String) {
        guard timelines[id]?.hasOlder == true, loading.insert(id).inserted else { return }
        Task {
            _ = await fetchOlder(id)
            loading.remove(id)
            timelineChanged(Self.channelID(of: id))
        }
    }

    private func fetchOlder(_ key: String) async -> Bool {
        guard let first = timelines[key]?.posts.first else { return false }
        do {
            let page = try await service.messages(in: Self.channelID(of: key), before: first.id)
            guard var timeline = timelines[key], timeline.posts.first?.id == first.id else { return false }
            timeline.posts = page.posts.filter { ($0.createdAt, $0.id) < (first.createdAt, first.id) } + timeline.posts
            timeline.hasOlder = page.hasOlder && !page.posts.isEmpty
            timelines[key] = timeline
            resolveUsers(page.posts.map(\.userID))
            return true
        } catch {
            handle(error)
            return false
        }
    }

    /// Finds the loaded messages that contain one, fetching the part around it when it is further back.
    func locate(_ postID: String, in channelID: String) async -> String? {
        while loading.contains(channelID) { try? await Task.sleep(for: .milliseconds(30)) }
        if timelines[channelID] == nil { await loadLatest(channelID) }
        if timelines[channelID]?.posts.contains(where: { $0.id == postID }) == true { return channelID }
        let key = "\(channelID)#\(postID)"
        if timelines[key] != nil { return key }
        do {
            let posts = try await service.context(around: postID, in: channelID)
            timelines[key] = Timeline(posts: posts, hasOlder: true, hasNewer: true)
            resolveUsers(posts.map(\.userID))
            return key
        } catch {
            report("The message could not be found.", error)
            return nil
        }
    }

    func loadNewer(_ key: String) {
        guard let timeline = timelines[key], timeline.hasNewer, let last = timeline.posts.last, loading.insert(key).inserted else { return }
        let channelID = Self.channelID(of: key)
        Task {
            defer { loading.remove(key); timelineChanged(channelID) }
            do {
                let posts = try await service.timeline(after: last.id, in: channelID, collapsed: false).filter { ($0.createdAt, $0.id) > (last.createdAt, last.id) }
                guard timelines[key]?.posts.last?.id == last.id else { return }
                timelines[key]!.posts += posts
                timelines[key]!.hasNewer = !posts.isEmpty
                resolveUsers(posts.map(\.userID))
                joinNewest(key)
            } catch { handle(error) }
        }
    }

    /// Once a part further back reaches the newest messages, the conversation simply continues.
    private func joinNewest(_ key: String) {
        let channelID = Self.channelID(of: key)
        guard let part = timelines[key], let last = part.posts.last, var newest = timelines[channelID] else { return }
        let reaches = newest.posts.first.map { ($0.createdAt, $0.id) <= (last.createdAt, last.id) } ?? true
        guard reaches || !part.hasNewer else { return }
        newest.posts = part.posts + newest.posts.filter { ($0.createdAt, $0.id) > (last.createdAt, last.id) }
        newest.hasOlder = part.hasOlder
        timelines[channelID] = newest
        for conversation in conversations where conversation.excerpt == key { conversation.joinNewest() }
        timelines[key] = nil
    }

    /// Forgets a part further back when nobody looks at it any more.
    func release(_ key: String) { if !conversations.contains(where: { $0.excerpt == key }) { timelines[key] = nil } }

    func markRead(_ id: String) { if timelines[id]?.isStale == false { readChannel(id) } }

    func readChannel(_ id: String) {
        guard let me, let count = counts[id], count.unread > 0 || count.mentions > 0 else { return }
        onNoticeSeen(id)
        if let numbers = count.server { readMarks[id] = numbers }
        counts[id]?.unread = 0
        counts[id]?.mentions = 0
        revision += 1
        onChange(.sidebar)
        Task {
            do {
                if let viewed = try await service.viewChannel(id, userID: me.id, collapsed: collapsed) { counts[id]?.lastViewed = viewed }
            } catch { handle(error) }
        }
    }

    /// Marks a conversation as read without opening it, including the threads the person follows there.
    package func markConversationRead(_ id: String) {
        readChannel(id)
        for (root, unread) in unreadThreads where unread.channelID == id { markThreadRead(root) }
    }

    /// Hides the replies under a message, or shows them again.
    package func toggleReplies(to post: MMPost) {
        if foldedThreads.remove(post.id) == nil { foldedThreads.insert(post.id) }
        timelineChanged(post.channelID)
    }

    /// Shows what is already known of a thread, then fetches the rest.
    func openThread(_ rootID: String, in channelID: String?) {
        if threads[rootID] == nil {
            threads[rootID] = channelID.flatMap { timelines[$0]?.posts.filter { $0.id == rootID || $0.rootID == rootID } } ?? []
        }
        Task { await loadThread(rootID) }
    }

    func releaseThread(_ rootID: String) {
        if !conversations.contains(where: { $0.rootID == rootID }) { threads[rootID] = nil }
    }

    private func loadThread(_ rootID: String) async {
        do {
            let posts = try await service.thread(rootID, unreadAfter: nil)
            guard threads[rootID] != nil else { return }
            threads[rootID] = posts.filter { !$0.isDeleted }
            resolveUsers(posts.map(\.userID))
            threadChanged(rootID)
        } catch { handle(error) }
    }

    // MARK: - Sending

    func send(_ text: String, files: [URL], in channelID: String, rootID: String?) {
        let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard let me, !isEmpty || !files.isEmpty else { return }
        let post = MMPost(pendingID: UUID().uuidString, channelID: channelID, userID: me.id, message: isEmpty ? "" : text, rootID: rootID, createdAt: .now)
        outgoing.append(Outgoing(post: post, files: files))
        outgoingChanged(post)
        deliver(post)
    }

    /// Retrying reuses the client ID, so the server can recognise a message that did arrive.
    package func retry(_ id: String) {
        guard let index = outgoing.firstIndex(where: { $0.post.id == id && $0.failure != nil }) else { return }
        outgoing[index].failure = nil
        outgoingChanged(outgoing[index].post)
        deliver(outgoing[index].post)
    }

    package func discard(_ id: String) {
        guard let index = outgoing.firstIndex(where: { $0.post.id == id && $0.failure != nil }) else { return }
        outgoingChanged(outgoing.remove(at: index).post)
    }

    private func outgoingChanged(_ post: MMPost) {
        timelineChanged(post.channelID)
        if !post.rootID.isEmpty { threadChanged(post.rootID) }
    }

    // One message at a time in each conversation, so they arrive in the order they were written.
    private func deliver(_ post: MMPost) {
        deliveries[post.channelID] = Task { [previous = deliveries[post.channelID]] in
            await previous?.value
            do {
                var fileIDs: [String] = []
                for file in outgoing.first(where: { $0.post.id == post.id })?.files ?? [] {
                    if let sent = outgoing.first(where: { $0.post.id == post.id })?.uploaded[file] { fileIDs += sent; continue }
                    let sent = try await service.uploadFile(file, in: post.channelID).map(\.id)
                    if let index = outgoing.firstIndex(where: { $0.post.id == post.id }) { outgoing[index].uploaded[file] = sent }
                    fileIDs += sent
                }
                let root = post.rootID.isEmpty ? nil : post.rootID
                let sent = try await service.send(post.message, in: post.channelID, pendingPostID: post.id, rootID: root, fileIDs: fileIDs)
                outgoing.removeAll { $0.post.id == post.id }
                revision += 1
                insert(sent)
                lastPost[sent.channelID] = max(sent.createdAt, lastPost[sent.channelID] ?? .distantPast)
                onChange(.sidebar)
            } catch {
                if !handle(error), let index = outgoing.firstIndex(where: { $0.post.id == post.id }) {
                    outgoing[index].failure = ErrorText.describe(error)
                }
            }
            outgoingChanged(post)
        }
    }

    // MARK: - Changing messages

    /// People change their own messages. Those of webhooks belong to nobody.
    package func isOwn(_ post: MMPost) -> Bool {
        post.userID == me?.id && !post.type.hasPrefix("system_") && post.properties["from_webhook"] != .string("true")
    }

    /// Returns whether the server accepted the new text.
    package func edit(_ post: MMPost, to text: String) async -> Bool {
        do {
            replace(try await service.editMessage(text, postID: post.id))
            return true
        } catch {
            report("The message was not changed.", error)
            return false
        }
    }

    package func delete(_ post: MMPost) async {
        do {
            try await service.deleteMessage(post.id)
            remove(post)
        } catch { report("The message was not deleted.", error) }
    }

    // MARK: - Reactions, saved messages and favorites

    /// Adds the person's reaction, or removes it when it is already there.
    package func toggleReaction(_ name: String, on post: MMPost) {
        guard let me else { return }
        let adding = !post.reactions.contains { $0.userID == me.id && $0.emojiName == name }
        change(post.id, in: post.channelID) { $0.settingReaction(name, userID: me.id, added: adding) }
        Task {
            do { try await service.react(name, add: adding, postID: post.id, userID: me.id) } catch {
                change(post.id, in: post.channelID) { $0.settingReaction(name, userID: me.id, added: !adding) }
                report("The reaction was not saved.", error)
            }
        }
    }

    package func toggleSaved(_ post: MMPost) {
        guard let me else { return }
        let saving = !savedIDs.contains(post.id)
        func set(_ saved: Bool) {
            if saved { savedIDs.insert(post.id) } else { savedIDs.remove(post.id) }
            if saved, savedPages > 0, !savedPosts.contains(where: { $0.id == post.id }) { savedPosts.append(post) }
            everythingChanged()
        }
        set(saving)
        Task {
            do { try await service.setSaved(saving, postID: post.id, userID: me.id) } catch {
                set(!saving)
                report(saving ? "The message was not saved." : "The message is still saved.", error)
            }
        }
    }

    private func refreshSavedIDs() async {
        guard let me, let ids = try? await service.savedPostIDs(userID: me.id), ids != savedIDs else { return }
        let added = ids.subtracting(savedIDs)
        savedIDs = ids
        everythingChanged()
        // Something was saved on another device.
        if savedPages > 0, !added.isSubset(of: savedPosts.map(\.id)) { await reloadSaved() }
    }

    package func reloadSaved() async {
        savedPages = 0
        hasMoreSaved = true
        await loadMoreSaved()
    }

    package func loadMoreSaved() async {
        guard let me, hasMoreSaved, !isLoadingSaved else { return }
        isLoadingSaved = true
        onChange(.saved)
        defer { isLoadingSaved = false; onChange(.saved) }
        do {
            let page = savedPages
            let found = try await service.savedMessages(userID: me.id, page: page).filter { !$0.isDeleted }
            let known = page == 0 ? [] : savedPosts
            savedPosts = known + found.filter { post in !known.contains { $0.id == post.id } }
            savedIDs.formUnion(found.map(\.id))
            savedPages = page + 1
            hasMoreSaved = !found.isEmpty
            resolveUsers(found.map(\.userID))
        } catch {
            hasMoreSaved = false
            report("Saved messages could not be loaded.", error)
        }
    }

    // MARK: - Search

    /// Finds messages in every team. Mattermost understands `from:`, `in:`, `before:` and "quoted words".
    package func search(_ terms: String) async {
        searchTerms = terms.trimmingCharacters(in: .whitespacesAndNewlines)
        foundPosts = []
        foundPages = 0
        searchFailure = nil
        isSearching = false
        hasMoreFound = !searchTerms.isEmpty
        onChange(.search)
        await loadMoreFound()
    }

    package func loadMoreFound() async {
        guard hasMoreFound, !isSearching else { return }
        isSearching = true
        onChange(.search)
        let terms = searchTerms
        do {
            let found = try await find(terms, page: foundPages).filter { !$0.isDeleted }
            // Another search may have begun.
            guard terms == searchTerms else { return }
            let new = found.filter { post in !foundPosts.contains { $0.id == post.id } }
            foundPosts += new
            foundPages += 1
            hasMoreFound = !new.isEmpty
            resolveUsers(new.map(\.userID))
        } catch {
            guard terms == searchTerms else { return }
            hasMoreFound = false
            if !handle(error) { searchFailure = ErrorText.describe(error) }
        }
        isSearching = false
        onChange(.search)
    }

    /// The names in `in:` and `from:` only mean something within a team, so those searches ask every team.
    private func find(_ terms: String, page: Int) async throws -> [MMPost] {
        let hasNames = terms.range(of: #"(^|\s)-?(in|channel|from):"#, options: [.regularExpression, .caseInsensitive]) != nil
        guard hasNames, !teamIDs.isEmpty else { return try await service.searchMessages(terms, teamID: nil, page: page) }
        return try await withThrowingTaskGroup(of: [MMPost].self) { group in
            for team in teamIDs { group.addTask { [service] in try await service.searchMessages(terms, teamID: team, page: page) } }
            var found: [String: MMPost] = [:]
            // Every team also finds direct messages.
            for try await posts in group { for post in posts { found[post.id] = post } }
            return found.values.sorted { $0.createdAt > $1.createdAt }
        }
    }

    package func searchRows(now: Date = .now) -> [TimelineRow] { sourced(foundPosts, now: now) }

    package func isFavorite(_ channelID: String) -> Bool {
        if let team = selectedTeam { return favorites[team.id]?.contains(channelID) == true }
        return favorites.values.contains { $0.contains(channelID) }
    }

    /// Works out what starring a conversation changes. `note` describes side effects worth confirming.
    package func favoriteChange(_ channelID: String) async -> (note: String?, apply: () async -> Void)? {
        guard let me, let channel = channels.first(where: { $0.id == channelID }) else { return nil }
        let adding = !isFavorite(channelID)
        // Direct messages appear in every team, and each team has its own favorites.
        let teams = isDirect(channelID) ? selectedTeam.map { [$0.id] } ?? favorites.keys.sorted() : [channel.teamID]
        do {
            var changes: [FavoriteChange] = []
            for team in teams {
                if let change = try await service.favoriteChange(userID: me.id, teamID: team, channel: channel, adding: adding) { changes.append(change) }
            }
            let notes = changes.compactMap(\.note)
            return (notes.first, { [weak self] in
                do { for change in changes { self?.favorites[change.teamID] = try await change.apply() } }
                catch { self?.report("The favorite was not changed.", error) }
                self?.onChange(.sidebar)
                self?.revision += 1
            })
        } catch {
            report("The favorite was not changed.", error)
            return nil
        }
    }

    // MARK: - People

    package func name(of userID: String) -> String { users[userID]?.displayName ?? "…" }

    func resolveUsers(_ ids: [String]) {
        let missing = Set(ids).filter { !$0.isEmpty && users[$0] == nil && !requestedUsers.contains($0) }
        guard !missing.isEmpty else { return }
        requestedUsers.formUnion(missing)
        Task {
            if let found = try? await service.users(ids: Array(missing)), !found.isEmpty {
                users.merge(found) { _, new in new }
                everythingChanged()
            }
            requestedUsers.subtract(missing)
        }
    }

    // MARK: - Presentation

    package func channel(_ id: String?) -> MMChannel? { channels.first { $0.id == id } }

    /// Every team with a channel in it, by name, with what is new there.
    package var teams: [Team] {
        var found: [String: Team] = [:], slugs: [String: String] = [:]
        for channel in channels where !channel.teamID.isEmpty && channel.type != "D" && channel.type != "G" {
            let name = channel.teamDisplayName ?? channel.teamSlug ?? "Team …\(channel.teamID.suffix(6))"
            slugs[channel.teamID] = channel.teamSlug
            var team = found[channel.teamID] ?? Team(id: channel.teamID, name: name)
            let news = news(in: channel.id)
            team.mentions += news.mentions
            if news.unread > 0, !news.isMuted { team.unreadChannels += 1 }
            found[channel.teamID] = team
        }
        let byName = Dictionary(grouping: found.values, by: \.name)
        return found.values.map { team in
            guard byName[team.name, default: []].count > 1 else { return team }
            return Team(id: team.id, name: "\(team.name) (\(slugs[team.id] ?? team.id))", unreadChannels: team.unreadChannels, mentions: team.mentions)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    package var selectedTeam: Team? { teams.first { $0.id == teamID } }

    /// Unread conversations come first, newest on top. The server lists every direct message ever opened, so older
    /// ones only appear when searching.
    package func sidebar(matching filter: String = "", open: Conversation? = nil) -> [SidebarRow] {
        let filter = filter.trimmingCharacters(in: .whitespaces)
        let team = selectedTeam?.id
        let names = Dictionary(uniqueKeysWithValues: teams.map { ($0.id, $0.name) })
        // Searching covers every team, so nothing is missed.
        let listed = channels.filter { team == nil || !filter.isEmpty || $0.teamID == team || $0.type == "D" || $0.type == "G" }
        let items = listed.map { channel in
            let news = news(in: channel.id)
            let showsTeam = names.count > 1 && names[channel.teamID] != nil && channel.teamID != team
            let kind: SidebarItem.Kind = switch channel.type {
            case "D": .direct(channel.directPartnerID(for: me?.id ?? "") ?? "")
            case "G": .group
            case "P": .privateChannel
            default: .publicChannel
            }
            return SidebarItem(id: channel.id, title: channel.displayName, teamID: showsTeam ? channel.teamID : nil,
                               teamName: showsTeam ? names[channel.teamID] : nil, kind: kind,
                               unread: news.unread, newReplies: min(news.unread, repliesByChannel[channel.id]?.unread ?? 0), mentions: news.mentions, isMuted: news.isMuted)
        }
        if !filter.isEmpty {
            let found = items.filter { $0.title.localizedStandardContains(filter) }
            return found.sorted { recency($0) > recency($1) }.map(SidebarRow.item) + [.search(filter)]
        }
        let isUnread = { (item: SidebarItem) in item.unread > 0 || item.id == open?.channelID && open?.staysUnread == true }
        let unread = items.filter(isUnread).sorted { recency($0) > recency($1) }
        let read = items.filter { !isUnread($0) }
        let favorites = team.map { self.favorites[$0] ?? [] } ?? self.favorites.values.reduce(into: []) { $0.formUnion($1) }
        let starred = read.filter { favorites.contains($0.id) }
        let others = read.filter { !favorites.contains($0.id) }
        let direct = others.filter(\.isDirect).sorted { recency($0) > recency($1) }
        let recent = direct.enumerated().filter { $0.offset < 30 || $0.element.id == open?.channelID }.map(\.element)
        let rooms = others.filter { !$0.isDirect }
        return (channels.isEmpty ? [] : [.inbox(inboxCount), .saved]) + section("Unread", unread) + section("Favorites", alphabetical(starred))
            + section("Direct messages", recent) + section("Channels", alphabetical(rooms))
    }

    /// Whether the sidebar lists a conversation as unread.
    func isUnread(_ id: String) -> Bool { news(in: id).unread > 0 }

    private func recency(_ item: SidebarItem) -> Date { lastPost[item.id] ?? .distantPast }

    private func alphabetical(_ items: [SidebarItem]) -> [SidebarItem] {
        items.sorted {
            if $0.isMuted != $1.isMuted { return !$0.isMuted }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    private func section(_ title: String, _ items: [SidebarItem]) -> [SidebarRow] {
        items.isEmpty ? [] : [.header(title)] + items.map(SidebarRow.item)
    }

    /// Saved messages, newest first, each with the conversation it comes from.
    package func savedRows(now: Date = .now) -> [TimelineRow] {
        sourced(savedPosts.filter { savedIDs.contains($0.id) }.sorted { $0.createdAt > $1.createdAt }, now: now)
    }

    func title(of channel: MMChannel) -> String { (isDirect(channel.id) ? "" : "# ") + channel.displayName }

    private func sourced(_ posts: [MMPost], now: Date) -> [TimelineRow] {
        posts.flatMap { post -> [TimelineRow] in
            let channel = channel(post.channelID)
            let name = channel.map(title) ?? "Another conversation"
            let source = MessageSource(postID: post.id, channelID: post.channelID, rootID: post.rootID.isEmpty ? post.id : post.rootID,
                                       title: "\(name) · \(DayLabel.text(for: post.createdAt, now: now))", canOpen: channel != nil)
            return [.source(source), .post(row(post))]
        }
    }

    func row(_ post: MMPost, delivery: PostRow.Delivery = .sent, files: [URL] = []) -> PostRow {
        PostRow(post: post, author: author(of: post), delivery: delivery, localFiles: files, isSaved: savedIDs.contains(post.id), customEmoji: usedEmoji(post))
    }

    /// Whether a message can do without repeating the author of the one above it.
    func continues(_ above: MMPost?, _ post: MMPost) -> Bool {
        guard let above, above.userID == post.userID, above.type == post.type, author(of: above) == author(of: post) else { return false }
        return post.createdAt.timeIntervalSince(above.createdAt) <= 300 && Calendar.current.isDate(above.createdAt, inSameDayAs: post.createdAt)
    }

    /// The server's own emoji that appear in a message or its reactions.
    private func usedEmoji(_ post: MMPost) -> [String: String] {
        guard !customEmoji.isEmpty else { return [:] }
        var used: [String: String] = [:]
        for reaction in post.reactions { used[reaction.emojiName] = customEmoji[reaction.emojiName] }
        if post.message.contains(":") {
            for part in post.message.split(separator: ":") { if let id = customEmoji[String(part)] { used[String(part)] = id } }
        }
        return used
    }

    func author(of post: MMPost) -> String {
        if case .string("true")? = post.properties["from_webhook"], case .string(let name)? = post.properties["override_username"], !name.isEmpty { return name }
        return name(of: post.userID)
    }
}
