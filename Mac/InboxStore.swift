import Foundation
import MFlowCore
import Observation
import OSLog

enum InboxKind: String, CaseIterable, Codable, Sendable {
    case direct = "Direct", following = "Followed channels", thread = "Threads", mentions = "Mentions"
}

struct InboxItem: Identifiable, Codable, Hashable, Sendable {
    let channel: MMChannel
    let kind: InboxKind
    let posts: [MMPost]
    let root: MMPost?
    let omittedCount: Int
    /// Earliest unread post before the Inbox's mention and author filters.
    var firstUnreadPostID: String?
    /// Replies sent from this card travel with the conversation, outside its unread count.
    var sentReplies: [MMPost]?
    var reasons: [InboxReason]?
    var id: String { root.map { "thread-" + $0.id } ?? channel.id }
    var unreadCount: Int { posts.count }
    var title: String {
        if let root { return root.message.split(separator: "\n").first.map(String.init) ?? root.files.first?.name ?? "Thread" }
        return channel.displayName.isEmpty ? channel.name : channel.displayName
    }
    var since: Date { posts.first?.createdAt ?? .distantFuture }
    func transcript(collapsed: Bool = false) -> [MMPost] {
        let incoming = collapsed ? Array(posts.suffix(3)) : posts
        guard let sentReplies, !sentReplies.isEmpty else { return incoming }
        return (incoming + sentReplies).sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }
    var openRoute: JumpRoute {
        if let root { return .thread(containing: root) }
        if let first = posts.first { return .message(channelID: channel.id, postID: first.id) }
        return .channel(channel.id)
    }
}

/// A channel mention and a followed thread can describe the same conversation,
/// while Mattermost still tracks their read cursors independently.
struct InboxConversation: Identifiable {
    let primary: InboxItem
    let relatedThread: InboxItem?
    var id: String { primary.id }
    var itemIDs: [String] { relatedThread.map { [id, $0.id] } ?? [id] }

    func contains(_ itemID: String) -> Bool { id == itemID || relatedThread?.id == itemID }

    static func rows(for items: [InboxItem]) -> [Self] {
        let threads = Dictionary(items.compactMap { item in item.root.map { ($0.id, item) } },
                                 uniquingKeysWith: { first, _ in first })
        var related = [String: InboxItem]()
        var groupedThreads = Set<String>()
        for item in items where item.kind == .mentions {
            guard let first = item.posts.first else { continue }
            let rootID = first.rootID.isEmpty ? first.id : first.rootID
            guard let thread = threads[rootID], thread.channel.id == item.channel.id,
                  item.posts.allSatisfy({ $0.id == rootID || $0.rootID == rootID }) else { continue }
            related[item.id] = thread
            groupedThreads.insert(thread.id)
        }
        return items.compactMap { item in
            groupedThreads.contains(item.id) ? nil : Self(primary: item, relatedThread: related[item.id])
        }
    }
}

enum InboxFocusMode: String, Codable, CaseIterable, Sendable {
    case all = "Everything in Inbox", directOnly = "Direct messages only", hideText = "Hide message text"
}
struct InboxSettings: Codable, Equatable {
    var rules: [String: InboxRule]?
    private var expandedThreadChannels: Set<String>?

    subscript(expandThreads channelID: String) -> Bool {
        get { expandedThreadChannels?.contains(channelID) == true }
        set {
            if newValue {
                if expandedThreadChannels == nil { expandedThreadChannels = [] }
                expandedThreadChannels?.insert(channelID)
            } else {
                expandedThreadChannels?.remove(channelID)
            }
        }
    }

    var sidebar: SidebarPreferences?
    var directFirst = true
    var markOnScroll = true
    var collapseThreshold = 10
    var showBadge = true
    var focusMode = InboxFocusMode.all
    // Accounts saved before the switch was introduced have no override.
    private var notificationPreference: Bool?
    var notificationsEnabled: Bool {
        get { notificationPreference ?? true }
        set { notificationPreference = newValue }
    }
}

struct ChannelThreadActivity: Identifiable {
    let id: String
    let root: MMPost?
    let firstKnownUnreadReply: MMPost?
    let latestReply: MMPost?
    let firstUnreadReplyID: String?
    let unreadReplyIDs: Set<String>
    let unreadCount: Int
    let lastActivity: Date
}

/// Receipts from a conversation already on screen when a mark was made must
/// leave that mark alone. A later visit can consume it normally.
struct InboxReadVisit: Equatable {
    let began = ContinuousClock.now
}

struct InboxSnapshot: Codable, Sendable {
    var userID = ""
    var memberships: [String: MMMembership] = [:]
    var items: [InboxItem] = []
    var threads: [String: MMFollowedThread] = [:]
    var threadTeams: [String: String] = [:]
    var authors: [String: MMUser] = [:]
    var skim: [MMChannel] = []
    var snoozed: [String: Date] = [:]
    var keptUnread: Set<String>?
    var collapsed = true
    var hasLoadedMemberships = false
    var localThreadReads: [String: [String: Date]]?
    var favorites: FavoriteDirectory?
    /// When each team's followed threads were last listed in full.
    var threadsLoaded: [String: Date]?

    func unreadReplyCount(_ thread: MMFollowedThread) -> Int {
        max(thread.unreadReplies, keptUnread?.contains("thread-" + thread.id) == true ? 1 : 0)
    }

    fileprivate func replyReadThrough(_ rootID: String, channelID: String) -> Date {
        let local = localThreadReads?[channelID]?[rootID] ?? .distantPast
        guard let thread = threads[rootID] else { return local }
        // An explicit server unread cursor takes precedence over an older local viewing session.
        if unreadReplyCount(thread) > 0 { return thread.lastViewedAt }
        // The unread-only refresh can confirm zero unread replies without returning a new cursor.
        return max(local, thread.lastViewedAt, thread.lastReplyAt)
    }

    /// Followed threads have independent server cursors. For other threads, identify only
    /// replies actually present in the channel's unread interval or its mention card.
    func channelThreadActivity(in channel: MMChannel, posts: [MMPost] = [], through upperBound: Date = .distantFuture,
                               mentioned: Set<String> = []) -> [ChannelThreadActivity] {
        let cards = items.filter { $0.channel.id == channel.id }
        let known = cards.flatMap(\.posts) + posts.filter { $0.channelID == channel.id }
        let byID = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let replies = byID.values.filter {
            !$0.rootID.isEmpty && $0.userID != userID && $0.createdAt <= upperBound && !$0.isDeleted
        }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let byRoot = Dictionary(grouping: replies, by: \.rootID)
        var activity: [ChannelThreadActivity] = []
        for thread in threads.values where thread.post.channelID == channel.id {
            let count = unreadReplyCount(thread)
            guard count > 0 else { continue }
            let unread = byRoot[thread.id, default: []].filter {
                thread.unreadReplies > 0 && $0.createdAt > thread.lastViewedAt && $0.createdAt <= thread.lastReplyAt
            }
            activity.append(ChannelThreadActivity(id: thread.id, root: byID[thread.id] ?? thread.post,
                firstKnownUnreadReply: unread.first, latestReply: unread.last, firstUnreadReplyID: unread.count == count ? unread.first?.id : nil,
                unreadReplyIDs: Set(unread.map(\.id)), unreadCount: count, lastActivity: thread.lastReplyAt))
        }
        if let member = memberships[channel.id] {
            let allPostsCount = !collapsed || InboxStore.isDirect(channel) || member.msgCountRoot == nil || channel.totalMsgCountRoot == nil
            let includesChannelReplies = allPostsCount && member.unread(in: channel, collapsed: false) > 0
            let cardPosts = Set(cards.first(where: { $0.root == nil })?.posts.map(\.id) ?? []).union(mentioned)
            for (rootID, replies) in byRoot where threads[rootID] == nil {
                let through = max(member.lastViewedAt, replyReadThrough(rootID, channelID: channel.id))
                let unread = replies.filter { $0.createdAt > through && (includesChannelReplies || cardPosts.contains($0.id)) }
                guard let latest = unread.last else { continue }
                activity.append(ChannelThreadActivity(id: rootID, root: byID[rootID], firstKnownUnreadReply: unread.first, latestReply: latest,
                    firstUnreadReplyID: unread.first?.id, unreadReplyIDs: Set(unread.map(\.id)), unreadCount: unread.count, lastActivity: latest.createdAt))
            }
        }
        return activity.sorted { ($0.lastActivity, $0.id) > ($1.lastActivity, $1.id) }
    }
}

@MainActor
@Observable
final class InboxStore {
    nonisolated private static let log = Logger(subsystem: "com.paulgessinger.MFlow", category: "Inbox")
    private struct ReadUndo {
        let order: Int
        let item: InboxItem
        let member: MMMembership?
        let thread: MMFollowedThread?
        let wasKeptUnread: Bool
        var showsBanner = true
    }
    private var lastRead: ReadUndo?
    @ObservationIgnored private var nextReadOrder = 0
    @ObservationIgnored private var lastRecordedOrder = 0
    var lastReadItem: InboxItem? { lastRead?.item }
    var readBannerItem: InboxItem? { lastRead?.showsBanner == true ? lastRead?.item : nil }

    func didMarkRead(in scope: WorkspaceReadScope, started: ContinuousClock.Instant) {
        func includes(_ channel: MMChannel) -> Bool {
            !Self.isDirect(channel) && scope.teamIDs.contains(channel.teamID) && scope.channelIDs?.contains(channel.id) != false
        }
        if let channel = lastRead?.item.channel, includes(channel) { lastRead = nil }
        // The batch sends its own receipts. Accept their refreshed counts even if
        // the server returns the same cursor twice, preserving marks made meanwhile.
        for channel in channels where includes(channel) {
            if let mark = manualMarks[channel.id], mark.requested <= started {
                manualMarks[channel.id] = nil
            }
        }
    }
    private(set) var snapshot = InboxSnapshot() {
        didSet { unreadByChannel = nil; sidebarCounts = nil; visibleCounts = nil }
    }
    @ObservationIgnored private var unreadByChannel: [String: Int]?
    private struct SidebarCounts {
        var roots = 0
        var replies = 0
        var followedReplies = 0
        var threadMentions = 0
    }
    @ObservationIgnored private var sidebarCounts: [String: SidebarCounts]?
    private struct VisibleCounts {
        var messages = 0
        var conversations = 0
        var messagesByKind: [InboxKind: Int] = [:]
        var conversationsByKind: [InboxKind: Int] = [:]
        var expires = Date.distantFuture
    }
    @ObservationIgnored private var visibleCounts: VisibleCounts?
    private(set) var errorMessage: String?
    private(set) var busy = false
    private(set) var loadProgress: (completed: Int, total: Int)?
    private(set) var keywords = ""
    var focusedItemID: String?
    var accountPrefix = ""
    var settings = InboxSettings() {
        didSet {
            guard settings != oldValue else { return }
            if !snapshot.userID.isEmpty, let bytes = try? JSONEncoder().encode(settings) {
                UserDefaults.standard.set(bytes, forKey: "inbox.settings." + accountPrefix + snapshot.userID)
            }
            onChange?()
        }
    }
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var sendReply: ((String, String, String?, String?, String?) async throws -> MMPost)?
    @ObservationIgnored private var client: MattermostClient?
    @ObservationIgnored private var me: MMUser?
    @ObservationIgnored private var channels: [MMChannel] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var refreshInProgress = false
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var refreshFavorites = true
    @ObservationIgnored private var favoriteUpdatesDuringLoad: [String: Set<String>] = [:]
    @ObservationIgnored private var favoriteLoads: [String: Task<Void, Never>] = [:]
    private(set) var favoritesIncomplete = false
    private(set) var savingNotifications = false
    @ObservationIgnored private var profileCheckedAt = Date.distantPast
    @ObservationIgnored private var mutations: Set<String> = []
    @ObservationIgnored private var mutationWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var loadIssue: String?
    @ObservationIgnored private var replyIDs: [String: (String, String)] = [:]
    @ObservationIgnored private var sendingUnreadItems: [UUID: InboxItem] = [:]
    private struct UnreadMark {
        let requested: ContinuousClock.Instant
        let previousChannelCursor: Date?
    }
    @ObservationIgnored private var manualMarks: [String: UnreadMark] = [:]

    var memberships: [String: MMMembership] { snapshot.memberships }
    var lastRefreshFailed: Bool { loadIssue != nil }
    var authors: [String: MMUser] { snapshot.authors }
    func hasSession(_ client: MattermostClient) -> Bool { self.client === client }
    var skimChannels: [MMChannel] { snapshot.skim }
    var followedThreads: [MMFollowedThread] { snapshot.threads.values.sorted { $0.lastReplyAt > $1.lastReplyAt } }
    private func countsForSidebar(in channel: MMChannel) -> SidebarCounts {
        let state = snapshot
        if sidebarCounts == nil {
            var counts = [String: SidebarCounts]()
            var seen = Set<String>()
            var repliesByRoot = [String: Int]()
            for item in state.items {
                for post in item.posts where seen.insert(post.id).inserted {
                    if post.rootID.isEmpty {
                        counts[item.channel.id, default: SidebarCounts()].roots += 1
                    } else {
                        counts[item.channel.id, default: SidebarCounts()].replies += 1
                        repliesByRoot[post.rootID, default: 0] += 1
                    }
                }
            }
            for thread in state.threads.values {
                let id = thread.post.channelID
                let unread = state.unreadReplyCount(thread)
                counts[id, default: SidebarCounts()].followedReplies += unread
                // A thread card may be partial or missing. Only add replies it hasn't covered.
                counts[id, default: SidebarCounts()].replies += max(0, unread - repliesByRoot[thread.id, default: 0])
                counts[id, default: SidebarCounts()].threadMentions += min(unread, thread.unreadMentions ?? 0)
            }
            sidebarCounts = counts
        }
        return sidebarCounts?[channel.id] ?? SidebarCounts()
    }

    func unreadThreadReplies(in channel: MMChannel) -> Int {
        countsForSidebar(in: channel).followedReplies
    }

    func sidebarUnread(in channel: MMChannel) -> (total: Int, replies: Int, mentions: Int) {
        let counts = countsForSidebar(in: channel)
        let member = memberships[channel.id]
        let mentions = if snapshot.collapsed, let roots = member?.mentionCountRoot {
            roots + counts.threadMentions
        } else {
            max(member?.mentionCount ?? 0, counts.threadMentions)
        }
        if snapshot.hasLoadedMemberships, Self.isDirect(channel) || effectiveRule(for: channel) == .all {
            return (counts.roots + counts.replies, counts.replies, mentions)
        }
        let rootsOnly = snapshot.collapsed && !Self.isDirect(channel)
            && member?.msgCountRoot != nil && channel.totalMsgCountRoot != nil
        let unread = member?.unread(in: channel, collapsed: rootsOnly) ?? 0
        let replies = counts.followedReplies
        // Legacy membership totals can already include replies.
        return (rootsOnly ? unread + replies : max(unread, replies), replies, mentions)
    }

    var items: [InboxItem] {
        snapshot.items.filter { (snapshot.snoozed[$0.id] ?? .distantPast) <= .now }.sorted {
            if settings.directFirst, ($0.kind == .direct) != ($1.kind == .direct) { return $0.kind == .direct }
            return ($0.since, $0.id) < ($1.since, $1.id)
        }
    }
    var totalUnread: Int { counts.messages }
    func count(for kind: InboxKind) -> Int { counts.messagesByKind[kind] ?? 0 }
    var conversationCount: Int { counts.conversations }
    func conversationCount(for kind: InboxKind) -> Int { counts.conversationsByKind[kind] ?? 0 }

    private var counts: VisibleCounts {
        let now = Date.now
        let state = snapshot
        if let visibleCounts, now < visibleCounts.expires { return visibleCounts }
        var result = VisibleCounts()
        var posts = Set<String>()
        var visible: [InboxItem] = []
        for item in state.items {
            if let until = state.snoozed[item.id], until > now {
                result.expires = min(result.expires, until)
            } else {
                visible.append(item)
                posts.formUnion(item.posts.lazy.map(\.id))
                result.messagesByKind[item.kind, default: 0] += item.unreadCount
                // Each single-kind filter displays one card per matching item.
                result.conversationsByKind[item.kind, default: 0] += 1
            }
        }
        result.messages = posts.count
        result.conversations = InboxConversation.rows(for: visible).count
        visibleCounts = result
        return result
    }
    func isFollowing(thread rootID: String) -> Bool { snapshot.threads[rootID] != nil }
    func threadReadDate(_ rootID: String, in channelID: String) -> Date? {
        if let thread = snapshot.threads[rootID] { return snapshot.unreadReplyCount(thread) > 0 ? thread.lastViewedAt : nil }
        return snapshot.localThreadReads?[channelID]?[rootID]
    }

    func holdsUnread(_ key: String, for visit: InboxReadVisit) -> Bool {
        guard snapshot.keptUnread?.contains(key) == true else { return false }
        return manualMarks[key].map { $0.requested >= visit.began } ?? false
    }

    func rememberThreadRead(_ rootID: String, in channelID: String, through date: Date, visit: InboxReadVisit = InboxReadVisit()) {
        guard !holdsUnread("thread-" + rootID, for: visit),
              isFollowing(thread: rootID) || !holdsUnread(channelID, for: visit) else { return }
        guard date > (snapshot.localThreadReads?[channelID]?[rootID] ?? .distantPast) else { return }
        setThreadReadDate(date, rootID: rootID, channelID: channelID)
        onChange?()
    }

    private func setThreadReadDate(_ date: Date, rootID: String, channelID: String) {
        if snapshot.localThreadReads == nil { snapshot.localThreadReads = [:] }
        snapshot.localThreadReads?[channelID, default: [:]][rootID] = date
    }
    func invalidateFavorites() {
        refreshFavorites = true
        if refreshInProgress { refreshAgain = true }
    }

    func setRule(_ rule: InboxRule, for channel: MMChannel) async {
        guard !channel.isDM, !snapshot.userID.isEmpty else { return }
        var rules = settings.rules ?? [:]
        rules[channel.id] = rule == .automatic ? nil : rule
        settings.rules = rules
        if rule == .off {
            snapshot.items.removeAll { $0.channel.id == channel.id }
            snapshot.skim.removeAll { $0.id == channel.id }
            onChange?()
        }
        revision += 1
        if let client, let me { await refresh(client: client, user: me, channels: channels) }
    }

    /// Unread messages shown beside a conversation. For conversations the Inbox lists in full (direct
    /// messages and channels set to All messages) this is exactly what the Inbox holds, so the two always agree.
    /// The server's message counters also count replies in threads that were already read there.
    func unread(in channel: MMChannel) -> Int {
        let minimum = snapshot.keptUnread?.contains(channel.id) == true ? 1 : 0
        if snapshot.hasLoadedMemberships, Self.isDirect(channel) || effectiveRule(for: channel) == .all {
            if unreadByChannel == nil {
                unreadByChannel = snapshot.items.reduce(into: [:]) { counts, item in
                    counts[item.channel.id, default: 0] += item.unreadCount
                }
            }
            return max(minimum, unreadByChannel?[channel.id] ?? 0)
        }
        return max(minimum, memberships[channel.id]?.unread(in: channel, collapsed: snapshot.collapsed && !Self.isDirect(channel)) ?? 0)
    }
    /// Conversations hidden from the Inbox until their reminder is due. They still count as unread elsewhere.
    var snoozedCount: Int { snapshot.items.count - items.count }
    func showSnoozed() {
        snapshot.snoozed = [:]
        onChange?()
    }
    func mentions(in channel: MMChannel) -> Int {
        guard let m = memberships[channel.id] else { return 0 }
        return (snapshot.collapsed ? m.mentionCountRoot : nil) ?? m.mentionCount
    }
    func restore(_ value: InboxSnapshot) {
        guard me == nil || me?.id == value.userID else { return }
        // Older snapshots can contain membership-only cards even when offline.
        var restored = value
        restored.items = value.items.compactMap { item in
            let posts = item.posts.filter { !$0.isMembershipNotice }
            guard !posts.isEmpty else { return nil }
            guard posts.count != item.posts.count else { return item }
            return InboxItem(channel: item.channel, kind: item.kind, posts: posts, root: item.root,
                             omittedCount: item.omittedCount, firstUnreadPostID: item.firstUnreadPostID,
                             sentReplies: item.sentReplies, reasons: item.reasons)
        }
        snapshot = restored
        keywords = value.authors[value.userID]?.mentionKeys.joined(separator: ", ") ?? ""
        loadSettings(userID: value.userID)
        // Only migrate explicit old MFlow choices on an existing workspace.
        // Never turn a global desktop default or a notification mute into an Inbox override.
        if value.favorites == nil, settings.rules == nil, value.hasLoadedMemberships {
            var migrated = [String: InboxRule]()
            for (id, member) in value.memberships {
                let props = member.notifyProps
                if props["desktop"] == "all", props["channel_auto_follow_threads"] == "on" { migrated[id] = .all }
                if props["desktop"] == "mention", props["mark_unread"] == "mention",
                   props["ignore_channel_mentions"] == "on" { migrated[id] = .directMentions }
            }
            settings.rules = migrated
        }
    }
    /// Apply a confirmed read from another client only while the captured local boundary still matches.
    func confirmReadMembership(_ current: MMMembership, replacing captured: MMMembership, channel: MMChannel, userID: String) {
        guard snapshot.userID == userID, current.channelID == channel.id, snapshot.memberships[channel.id] == captured,
              current != captured, current.lastViewedAt >= captured.lastViewedAt,
              !mutations.contains(channel.id), !sendingUnreadItems.values.contains(where: { $0.id == channel.id }),
              snapshot.keptUnread?.contains(channel.id) != true else { return }
        snapshot.memberships[channel.id] = current
        snapshot.skim.removeAll { $0.id == channel.id }
        snapshot.items.removeAll { $0.id == channel.id && $0.posts.allSatisfy { $0.createdAt <= current.lastViewedAt } }
        revision += 1
        onChange?()
    }
    /// Reconcile a completed directory or a single verified membership without overwriting
    /// a read, follow, or Inbox refresh that changed the same thread while the request ran.
    func mergeThreadMemberships(_ threads: [String: MMFollowedThread], teamIDs: [String: String],
                                replacing ids: Set<String>, previous: [String: MMFollowedThread]) {
        var changed = false
        for id in ids where snapshot.threads[id] == previous[id] {
            guard snapshot.threads[id] != threads[id] || snapshot.threadTeams[id] != teamIDs[id] else { continue }
            snapshot.threads[id] = threads[id]
            snapshot.threadTeams[id] = teamIDs[id]
            changed = true
        }
        if changed {
            revision += 1
            onChange?()
        }
    }

    func removeThread(_ id: String) {
        mergeThreadMemberships([:], teamIDs: [:], replacing: [id], previous: snapshot.threads)
    }

    func setThreadsLoaded(_ date: Date?, team: String) {
        var loaded = snapshot.threadsLoaded ?? [:]
        loaded[team] = date
        snapshot.threadsLoaded = loaded
        onChange?()
    }

    private func loadSettings(userID: String) {
        let bytes = UserDefaults.standard.data(forKey: "inbox.settings." + accountPrefix + userID)
        settings = bytes.flatMap { try? JSONDecoder().decode(InboxSettings.self, from: $0) } ?? InboxSettings()
    }
    func prune(keeping channels: [MMChannel]) {
        let allowed = Set(channels.map(\.id))
        self.channels = channels
        let removedItems = snapshot.items.filter { !allowed.contains($0.channel.id) }.map(\.id)
        snapshot.items.removeAll { !allowed.contains($0.channel.id) }
        snapshot.skim.removeAll { !allowed.contains($0.id) }
        snapshot.memberships = snapshot.memberships.filter { allowed.contains($0.key) }
        snapshot.localThreadReads = snapshot.localThreadReads?.filter { allowed.contains($0.key) }
        snapshot.threads = snapshot.threads.filter { allowed.contains($0.value.post.channelID) }
        snapshot.threadTeams = snapshot.threadTeams.filter { snapshot.threads[$0.key] != nil }
        for id in removedItems {
            snapshot.snoozed.removeValue(forKey: id)
            snapshot.keptUnread?.remove(id)
        }
        if let lastRead, !allowed.contains(lastRead.item.channel.id) { self.lastRead = nil }
        revision += 1
    }

    func reset() {
        generation += 1
        finishWaiters()
        profileCheckedAt = .distantPast
        me = nil; client = nil; channels = []; snapshot = InboxSnapshot()
        cancelFavoriteLoads()
        refreshFavorites = true; favoritesIncomplete = false; savingNotifications = false
        manualMarks.removeAll()
        settings = InboxSettings(); keywords = ""; focusedItemID = nil
        clearMutations(); replyIDs = [:]; errorMessage = nil; loadIssue = nil
        sendingUnreadItems = [:]
        lastRead = nil
        loadProgress = nil
        busy = false; refreshInProgress = false; refreshAgain = false
    }
    func dismissError() { errorMessage = nil }

    func refresh(client: MattermostClient, user: MMUser, channels: [MMChannel]) async {
        if snapshot.userID != user.id {
            reset()
            snapshot.userID = user.id
            loadSettings(userID: user.id)
        } else if let existing = self.client, existing !== client {
            generation += 1
            finishWaiters()
            refreshInProgress = false
            profileCheckedAt = .distantPast
            cancelFavoriteLoads()
            refreshFavorites = true; savingNotifications = false
            clearMutations()
            sendingUnreadItems = [:]
            lastRead = nil
        }
        if me == nil {
            me = snapshot.authors[user.id] ?? user
            keywords = me?.mentionKeys.joined(separator: ", ") ?? ""
            if !snapshot.hasLoadedMemberships { profileCheckedAt = .now }
        }
        self.client = client; self.channels = channels
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            if refreshInProgress { refreshAgain = true; return }
            refreshInProgress = true; busy = true
            let account = generation
            Task { await runRefresh(client: client, user: user, account: account) }
        }
    }

    private func finishWaiters() {
        let finished = waiters
        waiters.removeAll()
        for waiter in finished { waiter.resume() }
    }

    private func runRefresh(client: MattermostClient, user: MMUser, account: Int) async {
        guard generation == account else { return }
        var covered: [CheckedContinuation<Void, Never>] = []
        defer {
            for waiter in covered { waiter.resume() }
            if generation == account {
                refreshInProgress = false; busy = false; loadProgress = nil
                finishWaiters()
            }
        }
        repeat {
            refreshAgain = false
            covered += waiters
            waiters.removeAll()
            favoriteUpdatesDuringLoad = [:]
            let before = snapshot
            let startedAt = ContinuousClock.now
            let loadRevision = revision
            do {
                if Date.now.timeIntervalSince(profileCheckedAt) > 300 {
                    if let current = try? await client.currentUser(), current.id == user.id {
                        guard account == generation else { return }
                        me = current
                        keywords = current.mentionKeys.joined(separator: ", ")
                        profileCheckedAt = .now
                    }
                }
                let fetchStars = refreshFavorites
                refreshFavorites = false
                let result = try await Self.load(client: client, user: me ?? user, channels: self.channels,
                                                 previous: before, keywords: keywords, rules: settings.rules ?? [:],
                                                 refreshFavorites: fetchStars) { partial, completed, total in
                    guard account == self.generation, self.client === client, loadRevision == self.revision,
                          !before.hasLoadedMemberships, self.favoriteUpdatesDuringLoad.isEmpty else { return }
                    self.loadProgress = (completed, total)
                    // A cold store can render completed rows immediately. Keep warm snapshots intact until commit.
                    if self.snapshot.items.isEmpty && !partial.items.isEmpty {
                        Self.log.info("First inbox row available after \(String(describing: startedAt.duration(to: .now)), privacy: .public)")
                    }
                    var visible = partial
                    visible.snoozed = self.snapshot.snoozed
                    visible.keptUnread = self.snapshot.keptUnread
                    visible.localThreadReads = self.snapshot.localThreadReads
                    self.snapshot = visible
                }
                try Task.checkCancellation()
                guard account == generation, self.client === client else { return }
                // A triage mutation which completed during loading takes precedence.
                if loadRevision != revision {
                    if fetchStars { refreshFavorites = true }
                    refreshAgain = true
                    continue
                }
                if fetchStars { favoritesIncomplete = result.partialFavorites }
                var updated = result.snapshot
                // Posting can advance the server's read cursor before the POST
                // returns. Keep the selected row mounted until its cursor is restored.
                for item in sendingUnreadItems.values where self.channels.contains(where: { $0.id == item.channel.id })
                    && !updated.items.contains(where: { $0.id == item.id }) {
                    updated.items.append(item)
                }
                updated.snoozed = snapshot.snoozed.filter { $0.value > .now }
                updated.localThreadReads = snapshot.localThreadReads
                updated.threadsLoaded = snapshot.threadsLoaded
                var unreadKeys = Set(updated.items.map(\.id))
                for channel in self.channels {
                    guard let member = updated.memberships[channel.id] else { continue }
                    // The directory and membership can still describe the read just before
                    // Mark Unread. Only a later read cursor can clear that local mark.
                    let previousRead = manualMarks[channel.id]?.previousChannelCursor
                    if member.unread(in: channel, collapsed: false) > 0 ||
                        previousRead.map({ member.lastViewedAt <= $0 }) == true {
                        unreadKeys.insert(channel.id)
                    }
                }
                for thread in updated.threads.values where thread.unreadReplies > 0 { unreadKeys.insert("thread-" + thread.id) }
                updated.keptUnread = snapshot.keptUnread?.intersection(unreadKeys)
                manualMarks = manualMarks.filter { updated.keptUnread?.contains($0.key) == true }
                // A category event or PUT can finish while this snapshot is in flight.
                // Reapply just those team changes against its fresh read boundaries.
                let changes = favoriteUpdatesDuringLoad
                cancelFavoriteLoads()
                snapshot = updated
                for (team, ids) in changes { acceptFavorites(ids, team: team) }
                favoriteUpdatesDuringLoad = [:]
                Self.log.info("Inbox refresh finished after \(String(describing: startedAt.duration(to: .now)), privacy: .public); partial error: \(result.issue != nil, privacy: .public)")
                updateLoadIssue(result.issue)
                onChange?()
                for waiter in covered { waiter.resume() }
                covered.removeAll()
            } catch {
                guard account == generation, !Task.isCancelled else { return }
                refreshFavorites = true
                if !Self.isCancellation(error) { updateLoadIssue(error.localizedDescription) }
                return
            }
        } while refreshAgain && !Task.isCancelled
    }

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private func report(_ error: Error) {
        guard !Task.isCancelled, !Self.isCancellation(error) else { return }
        errorMessage = error.localizedDescription
    }

    private func updateLoadIssue(_ issue: String?) {
        if issue != nil || errorMessage == loadIssue { errorMessage = issue }
        loadIssue = issue
    }

    private struct LoadResult: Sendable { var snapshot: InboxSnapshot; var issue: String?; var partialFavorites: Bool }
    private enum Job: Sendable {
        case channel(MMChannel, MMMembership), thread(MMChannel, MMFollowedThread)
        var channel: MMChannel {
            switch self { case let .channel(c, _), let .thread(c, _): c }
        }
        var id: String { if case let .thread(_, t) = self { return "thread-" + t.id }; return channel.id }
    }

    /// A favorite only changes the automatic channel card. DMs, explicit
    /// overrides and followed threads keep their own eligibility and cursors.
    func acceptFavorites(_ ids: Set<String>, team: String) {
        var directory = favorites
        guard directory.byTeam[team] != ids else { return }
        let changed = ids.symmetricDifference(directory.byTeam[team] ?? [])
        directory.byTeam[team] = ids
        snapshot.favorites = directory
        if refreshInProgress { favoriteUpdatesDuringLoad[team] = ids }
        for channel in channels where channel.teamID == team && changed.contains(channel.id) &&
            !channel.isDM && rule(for: channel) == .automatic {
            updateFavoriteCard(channel, adding: ids.contains(channel.id))
        }
        onChange?()
    }

    private func cancelFavoriteLoads() {
        favoriteUpdatesDuringLoad = [:]
        for load in favoriteLoads.values { load.cancel() }
        favoriteLoads = [:]
    }

    private func updateFavoriteCard(_ channel: MMChannel, adding: Bool) {
        let id = channel.id
        favoriteLoads.removeValue(forKey: id)?.cancel()
        guard let client, let me, let member = memberships[id] else { return }
        let old = snapshot.items.first { $0.id == id }
        if !adding {
            // The full card already contains the eligible mentions. Refilter
            // locally without touching thread cards or sending any receipts.
            if let old, old.kind == .following {
                var filtered = Self.channelItem(channel: channel, member: member, posts: old.posts, user: me,
                    keys: keywords, rule: .automatic, followedThreadIDs: [])
                filtered?.firstUnreadPostID = old.firstUnreadPostID
                replaceChannelCard(channel, item: filtered)
            }
            return
        }
        guard member.unread(in: channel, collapsed: false) > 0 || member.mentionCount > 0 else { return }
        let followed = Set(snapshot.threads.keys)
        favoriteLoads[id] = Task {
            defer { if !Task.isCancelled { favoriteLoads[id] = nil } }
            do {
                let item = try await Self.fetchChannelItem(client: client, channel: channel, member: member,
                    user: me, keywords: keywords, rule: .automatic, favorite: true, followed: followed)
                try Task.checkCancellation()
                let missing = Set(item?.posts.map(\.userID) ?? []).subtracting(snapshot.authors.keys)
                let authors = missing.isEmpty ? [:] : (try? await client.users(ids: Array(missing))) ?? [:]
                guard !Task.isCancelled, self.client === client, memberships[id]?.lastViewedAt == member.lastViewedAt,
                      rule(for: channel) == .automatic, favorites.byTeam[channel.teamID]?.contains(id) == true,
                      !mutations.contains(id), !sendingUnreadItems.values.contains(where: { $0.id == id }) else { return }
                snapshot.authors.merge(authors) { _, new in new }
                replaceChannelCard(channel, item: item)
                onChange?()
            } catch {
                if !Task.isCancelled, self.client === client { report(error) }
            }
        }
    }

    private func replaceChannelCard(_ channel: MMChannel, item: InboxItem?) {
        let id = channel.id
        let sent = snapshot.items.first { $0.id == id }?.sentReplies
        snapshot.items.removeAll { $0.id == id }
        snapshot.skim.removeAll { $0.id == id }
        if var item {
            item.sentReplies = sent?.filter { $0.createdAt >= item.since }
            snapshot.items.append(item)
        } else if effectiveRule(for: channel) == .mentions,
                  let member = memberships[id], member.unread(in: channel, collapsed: snapshot.collapsed) > 0 {
            snapshot.skim.append(channel)
            snapshot.skim.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        }
    }

    private nonisolated static func fetchChannelItem(client: MattermostClient, channel: MMChannel, member: MMMembership,
        user: MMUser, keywords: String, rule: InboxRule, favorite: Bool, followed: Set<String>,
        dmTeam: String? = nil, cachedFollows: Set<String> = []) async throws -> InboxItem? {
        let posts = try await client.unreadPosts(userID: user.id, channelID: channel.id, since: member.lastViewedAt, collapsed: false)
        func card(excluding roots: Set<String>) -> InboxItem? {
            channelItem(channel: channel, member: member, posts: posts, user: user, keys: keywords,
                        rule: rule, favorite: favorite, followedThreadIDs: roots)
        }
        let item = card(excluding: followed)
        // A followed thread read elsewhere can still have replies after the channel's
        // read boundary. Resolve only roots that would actually appear in this card.
        guard rule.resolved(favorite: favorite, direct: isDirect(channel)).includesThreads, let item else { return item }
        var hidden = followed
        let team = channel.teamID.isEmpty ? dmTeam : channel.teamID
        for root in Set(item.posts.map(\.rootID)).subtracting([""]) {
            try Task.checkCancellation()
            if let team {
                if try await client.followedThread(root, teamID: team, userID: user.id) != nil { hidden.insert(root) }
            } else if cachedFollows.contains(root) { hidden.insert(root) }
        }
        return hidden == followed ? item : card(excluding: hidden)
    }

    private nonisolated static func load(client: MattermostClient, user: MMUser, channels: [MMChannel],
                                          previous: InboxSnapshot, keywords: String, rules: [String: InboxRule], refreshFavorites: Bool,
                                          progress: @MainActor @Sendable (InboxSnapshot, Int, Int) -> Void) async throws -> LoadResult {
        // Log only slow stages, without channel names, account IDs or message content.
        var stageStart = ContinuousClock.now
        func finished(_ stage: String) {
            let now = ContinuousClock.now
            let elapsed = stageStart.duration(to: now)
            if elapsed >= .seconds(2) {
                log.info("Slow inbox stage \(stage, privacy: .public) took \(String(describing: elapsed), privacy: .public)")
            }
            stageStart = now
        }
        async let preferences = try? client.collapsedThreadsEnabled(userID: user.id)
        let members = try await client.memberships(userID: user.id)
        let collapsed = await preferences ?? previous.collapsed
        finished("memberships and preferences")
        let byID = Dictionary(channels.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var state = previous
        state.collapsed = collapsed
        state.authors[user.id] = user
        state.memberships = Dictionary(members.map { ($0.channelID, $0) }, uniquingKeysWith: { a, _ in a })
        state.items = []; state.skim = []
        var issue: String?
        var teams = Set(channels.map(\.teamID).filter { !$0.isEmpty })
        // Direct channels have no team ID, even though their thread API needs one.
        if teams.isEmpty && channels.contains(where: isDirect) {
            do { teams = Set(try await client.teamIDs(userID: user.id)) }
            catch {
                try Task.checkCancellation()
                if isCancellation(error) { throw error }
                issue = error.localizedDescription
                teams = Set(previous.threadTeams.values)
            }
        }
        let cached = previous.favorites ?? FavoriteDirectory()
        let knownTeams = teams
        async let stars = refreshFavorites ? cached.refreshed(client: client, userID: user.id, knownTeams: knownTeams) : (cached, false)
        // A read thread is useful in the Threads view, but it has no inbox work.
        // Ask only for unread threads here. Each team also includes the shared DMs.
        var unreadThreads: [String: MMFollowedThread] = [:]
        var successfulTeams = Set<String>()
        var deniedTeams = Set<String>()
        var directTeam: String?
        // With Swift 6.4.2 in Release, a (String, Result<[MMFollowedThread], Error>)
        // group element lost responses and could abort in AsyncTask::completeFuture.
        enum TeamResponse: Sendable {
            case loaded(String, [MMFollowedThread])
            case failed(String, Error)
        }
        try await withThrowingTaskGroup(of: TeamResponse.self) { group in
            var iterator = teams.sorted().makeIterator()
            func submit(_ team: String) {
                let excludeDirect = directTeam != nil
                group.addTask {
                    do {
                        let threads = try await client.followedThreads(userID: user.id, teamID: team,
                                                                       unreadOnly: true, excludeDirect: excludeDirect)
                        return .loaded(team, threads)
                    } catch { return .failed(team, error) }
                }
            }
            for _ in 0..<min(4, teams.count) { if let team = iterator.next() { submit(team) } }
            for try await result in group {
                try Task.checkCancellation()
                switch result {
                case let .loaded(team, threads):
                    successfulTeams.insert(team)
                    if directTeam == nil { directTeam = team }
                    for thread in threads where byID[thread.post.channelID] != nil {
                        unreadThreads[thread.id] = thread
                        state.threadTeams[thread.id] = team
                    }
                case let .failed(team, error):
                    if isCancellation(error) || (error as? MattermostError)?.isUnauthorized == true { throw error }
                    issue = error.localizedDescription
                    if case let MattermostError.http(status, _) = error, [403, 404].contains(status) { deniedTeams.insert(team) }
                }
                if let team = iterator.next() { submit(team) }
            }
        }
        for (id, var thread) in previous.threads where unreadThreads[id] == nil {
            guard let channel = byID[thread.post.channelID], let team = previous.threadTeams[id],
                  teams.contains(team) || (channel.teamID.isEmpty && directTeam != nil),
                  !deniedTeams.contains(team) || (channel.teamID.isEmpty && directTeam != nil) else {
                state.threads[id] = nil
                state.threadTeams[id] = nil
                continue
            }
            if channel.teamID.isEmpty ? directTeam != nil : successfulTeams.contains(team) {
                thread.unreadReplies = 0
                thread.unreadMentions = 0
                state.threads[id] = thread
                if channel.teamID.isEmpty { state.threadTeams[id] = directTeam }
            } else if thread.unreadReplies > 0 { unreadThreads[id] = thread }
        }
        state.threads.merge(unreadThreads) { _, fresh in fresh }

        finished("unread threads")
        let (directory, partialFavorites) = await stars
        finished("remaining favorites wait")
        state.favorites = directory
        @Sendable func favorite(_ channel: MMChannel) -> Bool {
            directory.byTeam[channel.teamID]?.contains(channel.id) == true
        }
        @Sendable func rule(_ channel: MMChannel) -> InboxRule {
            (rules[channel.id] ?? .automatic).resolved(favorite: favorite(channel), direct: isDirect(channel))
        }
        var jobs: [Job] = []
        for channel in channels {
            guard let m = state.memberships[channel.id] else { continue }
            let level = rule(channel)
            if level == .all && m.unread(in: channel, collapsed: false) > 0
                || (level != .off && m.mentionCount > 0) {
                jobs.append(.channel(channel, m))
            } else if level == .mentions && m.unread(in: channel, collapsed: collapsed) > 0 { state.skim.append(channel) }
        }
        for thread in unreadThreads.values where thread.unreadReplies > 0 {
            guard let c = byID[thread.post.channelID], state.memberships[c.id] != nil else { continue }
            if rule(c).includesThreads { jobs.append(.thread(c, thread)) }
        }
        let followed = Set(unreadThreads.keys)
        let dmTeam = directTeam
        let cachedFollows = Set(previous.threads.keys)
        if !previous.hasLoadedMemberships { await progress(state, 0, jobs.count) }
        let old = Dictionary(previous.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        try await withThrowingTaskGroup(of: (Job, InboxItem?, String?).self) { group in
            var iterator = jobs.makeIterator()
            func submit(_ job: Job) {
                group.addTask {
                    do {
                        switch job {
                        case let .channel(c, m):
                            let item = try await Self.fetchChannelItem(client: client, channel: c, member: m, user: user,
                                keywords: keywords, rule: rules[c.id] ?? .automatic, favorite: favorite(c),
                                followed: followed, dmTeam: dmTeam, cachedFollows: cachedFollows)
                            return (job, item, nil)
                        case let .thread(c, t):
                            let contents = try await client.thread(t.id, unreadAfter: t.lastViewedAt)
                            return (job, Self.threadItem(channel: c, thread: t, posts: contents, userID: user.id), nil)
                        }
                    } catch {
                        if isCancellation(error) { throw error }
                        if case let MattermostError.http(status, _) = error, [403, 404].contains(status) {
                            return (job, nil, error.localizedDescription)
                        }
                        guard let cached = old[job.id] else { return (job, nil, error.localizedDescription) }
                        var fallback: InboxItem?
                        let sameBoundary: Bool
                        switch job {
                        case let .channel(c, m):
                            sameBoundary = previous.memberships[c.id]?.lastViewedAt == m.lastViewedAt
                            fallback = Self.channelItem(channel: c, member: m, posts: cached.posts, user: user,
                                                        keys: keywords, rule: rules[c.id] ?? .automatic, favorite: favorite(c), followedThreadIDs: followed.union(cachedFollows))
                        case let .thread(c, t):
                            sameBoundary = previous.threads[t.id]?.lastViewedAt == t.lastViewedAt
                            fallback = Self.threadItem(channel: c, thread: t, posts: cached.posts, userID: user.id)
                        }
                        if sameBoundary, let first = cached.firstUnreadPostID { fallback?.firstUnreadPostID = first }
                        return (job, fallback, error.localizedDescription)
                    }
                }
            }
            for _ in 0..<min(6, jobs.count) { if let job = iterator.next() { submit(job) } }
            var completed = 0
            var lastPublished = ContinuousClock.now
            for try await (job, item, failure) in group {
                completed += 1
                if var item {
                    item.sentReplies = old[item.id]?.sentReplies?.filter { $0.createdAt >= item.since }
                    state.items.append(item)
                }
                else if failure == nil, case let .channel(c, m) = job, !Self.isDirect(c),
                        m.unread(in: c, collapsed: collapsed) > 0,
                        rule(c) == .mentions {
                    state.skim.append(c)
                }
                if let failure { issue = failure }
                if let job = iterator.next() { submit(job) }
                if !previous.hasLoadedMemberships,
                   (item != nil && state.items.count == 1) || completed == jobs.count || lastPublished.duration(to: .now) >= .milliseconds(100) {
                    await progress(state, completed, jobs.count)
                    lastPublished = .now
                }
            }
        }
        finished("unread conversations")
        state.skim.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        let missing = Set(state.items.flatMap { $0.posts.map(\.userID) } + state.items.compactMap { $0.root?.userID })
            .subtracting(state.authors.keys)
        if !missing.isEmpty, let names = try? await client.users(ids: Array(missing)) { state.authors.merge(names) { _, new in new } }
        finished("authors")
        state.hasLoadedMemberships = true
        return LoadResult(snapshot: state, issue: issue, partialFavorites: partialFavorites)
    }

    nonisolated static func isDirect(_ channel: MMChannel) -> Bool { ["D", "G"].contains(channel.type) }
    nonisolated static func channelItem(channel: MMChannel, member: MMMembership, posts: [MMPost], user: MMUser,
                                        keys: String, rule: InboxRule, favorite: Bool = false, followedThreadIDs: Set<String>) -> InboxItem? {
        let direct = isDirect(channel)
        let level = rule.resolved(favorite: favorite, direct: direct)
        guard level != .off else { return nil }
        let kind: InboxKind = direct ? .direct : (level == .all ? .following : .mentions)
        let match = InboxMentionMatcher(user: user, keywords: keys, directOnly: level == .directMentions,
                                        broadcast: member.notifyProps["ignore_channel_mentions"] != "on")
        let unread = posts.filter { p in
            p.channelID == channel.id && !p.isMembershipNotice && p.userID != user.id && p.createdAt > member.lastViewedAt
                && (p.rootID.isEmpty || !followedThreadIDs.contains(p.rootID) || (!direct && level == .directMentions))
        }
        var reasons: [InboxReason] = []
        if !direct {
            if rule != .automatic { reasons.append(.override(rule)) }
            else if favorite { reasons.append(.favorite) }
        }
        let selected = unread.filter { p in
            if direct { return true }
            let matches = match.reasons(in: p.message, username: user.username)
            for reason in matches where !reasons.contains(reason) { reasons.append(reason) }
            return kind != .mentions || !matches.isEmpty
        }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        guard !selected.isEmpty else { return nil }
        let first = posts.filter { $0.channelID == channel.id && $0.createdAt > member.lastViewedAt }
            .min { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        return InboxItem(channel: channel, kind: kind, posts: selected, root: nil,
                         omittedCount: unread.count - selected.count, firstUnreadPostID: first?.id, reasons: reasons)
    }

    nonisolated static func threadItem(channel: MMChannel, thread: MMFollowedThread, posts: [MMPost], userID: String) -> InboxItem? {
        let replies = posts.filter {
            $0.channelID == channel.id && $0.rootID == thread.id && !$0.isMembershipNotice
                && $0.userID != userID && $0.createdAt > thread.lastViewedAt
        }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        guard !replies.isEmpty else { return nil }
        let first = posts.filter { $0.channelID == channel.id && $0.rootID == thread.id && $0.createdAt > thread.lastViewedAt }
            .min { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        return InboxItem(channel: channel, kind: .thread, posts: replies, root: thread.post, omittedCount: 0,
                         firstUnreadPostID: first?.id)
    }

    func setDesktopAlerts(_ alerts: DesktopAlerts, for channel: MMChannel) async {
        guard let client, let me, !savingNotifications else { return }
        savingNotifications = true
        defer { if self.client === client { savingNotifications = false } }
        do {
            // A partial update leaves push, unread and thread settings alone.
            try await client.updateDesktopNotifications(alerts.rawValue, in: channel.id, userID: me.id)
            guard self.client === client else { return }
            snapshot.memberships[channel.id]?.notifyProps["desktop"] = alerts.rawValue
            revision += 1
            onChange?()
            if refreshInProgress { refreshAgain = true }
        } catch { if self.client === client { report(error) } }
    }

    func updateKeywords(_ text: String) async {
        guard let client, let me else { return }
        do {
            let updated = try await client.setMentionKeys(text, for: me)
            guard self.client === client else { return }
            profileCheckedAt = .now
            revision += 1
            self.me = updated; keywords = updated.mentionKeys.joined(separator: ", ")
            await refresh(client: client, user: updated, channels: channels)
        } catch { if self.client === client { report(error) } }
    }

    func markRead(_ item: InboxItem, allowUndo: Bool = true) async {
        guard let through = item.transcript().last?.createdAt else { return }
        await markRead(channel: item.channel, rootID: item.root?.id, through: through, recordUndo: allowUndo)
    }

    func markPast(_ item: InboxItem) async {
        guard settings.markOnScroll, snapshot.keptUnread?.contains(item.id) != true else { return }
        await markRead(item)
    }

    /// Older servers can include replies in the channel count. Once every unread reply
    /// in a contiguous latest page has been read in its thread, advance that cursor too.
    func latestReadPost(in channel: MMChannel, posts: [MMPost], hasOlder: Bool, fetchedLatestID: String?,
                        visit: InboxReadVisit = InboxReadVisit()) -> MMPost? {
        guard !holdsUnread(channel.id, for: visit), let member = memberships[channel.id], let latest = posts.last else { return nil }
        if latest.createdAt <= member.lastViewedAt {
            // The cached cursor can still include a post just marked unread on Mattermost.
            return snapshot.keptUnread?.contains(channel.id) == true ? latest : nil
        }
        let root = posts.last { $0.rootID.isEmpty }
        if let root, root.createdAt > member.lastViewedAt { return root }
        if let lastRoot = channel.lastRootPostAt, lastRoot > member.lastViewedAt { return nil }
        guard latest.id == fetchedLatestID, latest.createdAt >= channel.lastPostAt, let first = posts.first,
              !hasOlder || first.createdAt <= member.lastViewedAt,
              member.unread(in: channel, collapsed: snapshot.collapsed) > 0 else { return nil }
        for post in posts.reversed() {
            if post.createdAt <= member.lastViewedAt { break }
            let threadID = post.rootID
            guard !threadID.isEmpty, snapshot.keptUnread?.contains("thread-" + threadID) != true else { return nil }
            if post.userID != snapshot.userID, post.createdAt > snapshot.replyReadThrough(threadID, channelID: channel.id) { return nil }
        }
        return latest
    }

    private func needsReadReceipt(channelID: String, rootID: String?, through date: Date, visit: InboxReadVisit) -> Bool {
        let key = rootID.map { "thread-" + $0 } ?? channelID
        if snapshot.keptUnread?.contains(key) == true { return !holdsUnread(key, for: visit) }
        // A posted event can reach the visible transcript before the server's unread counters refresh.
        let viewed: Date?
        if let rootID { viewed = snapshot.threads[rootID]?.lastViewedAt }
        else { viewed = memberships[channelID]?.lastViewedAt }
        return viewed.map { $0 < date } ?? false
    }

    func viewedLatest(channel: MMChannel, rootID: String? = nil, through date: Date, visit: InboxReadVisit) async {
        await markRead(channel: channel, rootID: rootID, through: date, visit: visit)
    }

    func markThreadsRead(_ threads: [ChannelThreadActivity], in channel: MMChannel) async throws {
        guard let client else { throw TransferFailure("Read status is still loading.") }
        var firstFailure: Error?
        let visit = InboxReadVisit()
        for thread in threads {
            guard self.client === client, !Task.isCancelled else { throw CancellationError() }
            if let followed = snapshot.threads[thread.id] {
                guard followed.post.channelID == channel.id, snapshot.unreadReplyCount(followed) > 0,
                      followed.lastReplyAt <= thread.lastActivity, !holdsUnread("thread-" + thread.id, for: visit) else { continue }
                let result = await markRead(channel: channel, rootID: thread.id, through: thread.lastActivity)
                if case .failure(let error) = result, firstFailure == nil { firstFailure = error }
            } else if thread.latestReply?.channelID == channel.id {
                // Unfollowed replies share a channel cursor. Only advance it if every unread post is covered.
                await viewedThread(thread.id, in: channel, through: thread.lastActivity, visit: visit)
            }
        }
        if let firstFailure { throw firstFailure }
    }

    func viewedThread(_ rootID: String, in channel: MMChannel, through date: Date, visit: InboxReadVisit) async {
        guard !Task.isCancelled else { return }
        rememberThreadRead(rootID, in: channel.id, through: date, visit: visit)
        if isFollowing(thread: rootID) {
            await viewedLatest(channel: channel, rootID: rootID, through: date, visit: visit)
            return
        }
        // Mattermost uses the channel cursor for a manually marked reply in an
        // unfollowed thread. Only clear that cursor if all its unread posts were seen.
        guard snapshot.keptUnread?.contains(channel.id) == true, !holdsUnread(channel.id, for: visit),
              let client, let me, let member = memberships[channel.id] else { return }
        do {
            let unread = try await client.unreadPosts(userID: me.id, channelID: channel.id, since: member.lastViewedAt,
                                                       collapsed: false, fromLatestPage: true)
            guard self.client === client, !Task.isCancelled, memberships[channel.id] == member,
                  snapshot.keptUnread?.contains(channel.id) == true, !isFollowing(thread: rootID),
                  unread.contains(where: { $0.rootID == rootID && $0.createdAt <= date }),
                  unread.allSatisfy({ post in
                      if post.userID == me.id || (post.id == rootID && post.createdAt <= date) { return true }
                      return !post.rootID.isEmpty && snapshot.keptUnread?.contains("thread-" + post.rootID) != true &&
                          post.createdAt <= snapshot.replyReadThrough(post.rootID, channelID: channel.id)
                  }) else { return }
            await viewedLatest(channel: channel, through: unread.last?.createdAt ?? date, visit: visit)
        } catch {
            if self.client === client, !Task.isCancelled { report(error) }
        }
    }

    @discardableResult
    func markRead(channel: MMChannel, rootID: String? = nil, through date: Date, recordUndo: Bool = false,
                  visit: InboxReadVisit? = nil) async -> Result<Void, Error> {
        let key = rootID.map { "thread-" + $0 } ?? channel.id
        guard let client, let me else { return .failure(TransferFailure("Read status is still loading.")) }
        while mutations.contains(key) {
            await withCheckedContinuation { mutationWaiters[key, default: []].append($0) }
            guard self.client === client, !Task.isCancelled else { return .failure(CancellationError()) }
        }
        guard !Task.isCancelled else { return .failure(CancellationError()) }
        if let visit {
            guard needsReadReceipt(channelID: channel.id, rootID: rootID, through: date, visit: visit),
                  !sendingUnreadItems.values.contains(where: { $0.id == key }) else { return .success(()) }
        }
        mutations.insert(key)
        defer { if self.client === client { finishMutation(key) } }
        nextReadOrder += 1
        let undo = recordUndo ? snapshot.items.first(where: { $0.id == key }).map {
            ReadUndo(order: nextReadOrder, item: $0, member: memberships[channel.id], thread: rootID.flatMap { snapshot.threads[$0] },
                     wasKeptUnread: snapshot.keptUnread?.contains(key) == true)
        } : nil
        do {
            var through = date
            if let rootID {
                guard let team = snapshot.threadTeams[rootID] else { return .failure(TransferFailure("Thread read status is unavailable.")) }
                through = max(date, snapshot.threads[rootID]?.lastViewedAt ?? date)
                try await client.markThreadRead(rootID, teamID: team, userID: me.id, through: through)
            } else {
                through = try await client.viewChannel(channel.id, userID: me.id, collapsed: snapshot.collapsed) ?? date
            }
            guard self.client === client, channels.contains(where: { $0.id == channel.id }) else { return .failure(CancellationError()) }
            if let undo, undo.order > lastRecordedOrder {
                lastRecordedOrder = undo.order
                lastRead = undo
                Task { [weak self, order = undo.order] in
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard self?.lastRead?.order == order else { return }
                    self?.lastRead?.showsBanner = false
                }
            } else if !recordUndo, lastRead?.item.id == key {
                lastRead = nil
            }
            snapshot.keptUnread?.remove(key)
            manualMarks.removeValue(forKey: key)
            sendingUnreadItems = sendingUnreadItems.filter { $0.value.id != key }
            var remaining: [MMPost] = []
            if let index = snapshot.items.firstIndex(where: { $0.id == key }) {
                let item = snapshot.items[index]
                remaining = item.posts.filter { $0.createdAt > through }
                if remaining.isEmpty { snapshot.items.remove(at: index) }
                else {
                    snapshot.items[index] = InboxItem(channel: channel, kind: item.kind, posts: remaining, root: item.root, omittedCount: 0,
                                                      firstUnreadPostID: remaining.first?.id,
                                                      sentReplies: item.sentReplies?.filter { $0.createdAt > through }, reasons: item.reasons)
                }
            }
            if let rootID {
                snapshot.threads[rootID]?.unreadReplies = remaining.count
                if remaining.isEmpty { snapshot.threads[rootID]?.unreadMentions = 0 }
                snapshot.threads[rootID]?.lastViewedAt = through
            } else {
                snapshot.skim.removeAll { $0.id == channel.id }
                snapshot.memberships[channel.id]?.msgCount = channel.totalMsgCount
                snapshot.memberships[channel.id]?.msgCountRoot = channel.totalMsgCountRoot
                snapshot.memberships[channel.id]?.mentionCount = 0
                snapshot.memberships[channel.id]?.mentionCountRoot = 0
                snapshot.memberships[channel.id]?.lastViewedAt = through
            }
            revision += 1
            refreshAgain = true
            onChange?()
            return .success(())
        } catch {
            if self.client === client { report(error) }
            return .failure(error)
        }
    }

    func keepUnread(_ item: InboxItem) async {
        guard let first = item.posts.first else { return }
        _ = await markUnread(item, from: first.id)
    }

    private func finishMutation(_ key: String) {
        mutations.remove(key)
        mutationWaiters.removeValue(forKey: key)?.forEach { $0.resume() }
    }

    private func clearMutations() {
        mutations.removeAll()
        mutationWaiters.values.joined().forEach { $0.resume() }
        mutationWaiters.removeAll()
    }

    /// Use the channel marker for ordinary posts and a followed thread's independent marker for its replies.
    func markUnread(in channel: MMChannel, from post: MMPost? = nil) async throws {
        guard let client, let me else { throw TransferFailure("Read status is still loading.") }
        let requested = ContinuousClock.now
        let thread = post.flatMap { snapshot.threads[$0.rootID] }
        let key = thread.map { "thread-" + $0.id } ?? channel.id
        while mutations.contains(key) {
            await withCheckedContinuation { mutationWaiters[key, default: []].append($0) }
            guard self.client === client else { throw CancellationError() }
        }
        mutations.insert(key)
        defer { if self.client === client { finishMutation(key) } }
        let priorCursor = memberships[channel.id]?.lastViewedAt ?? channel.lastPostAt
        let mark = UnreadMark(requested: requested, previousChannelCursor: thread == nil ? priorCursor : nil)

        if let thread, let post, let team = snapshot.threadTeams[thread.id] {
            try await client.markThreadUnread(thread.id, teamID: team, userID: me.id, from: post.id)
        } else {
            var anchor = post?.id
            if anchor == nil, let member = memberships[channel.id], member.unread(in: channel, collapsed: snapshot.collapsed) > 0 {
                // The channel already has an unread boundary. Keep all of the existing backlog.
                anchor = snapshot.items.first { $0.id == channel.id }?.firstUnreadPostID
                if anchor == nil, member.lastViewedAt.timeIntervalSince1970 > 0 {
                    let context = try await client.unreadTimeline(userID: me.id, channelID: channel.id)
                    anchor = context.first { $0.createdAt > member.lastViewedAt }?.id
                }
                if anchor == nil, member.lastViewedAt.timeIntervalSince1970 <= 0 {
                    keepUnread(key, mark: mark)
                    return
                }
            }
            if anchor == nil { anchor = try await client.latestTimelinePost(channelID: channel.id)?.id }
            guard let anchor else { throw TransferFailure("This conversation has no messages to mark unread.") }
            try Task.checkCancellation()
            guard self.client === client else { throw CancellationError() }
            try await client.markChannelUnread(from: anchor, userID: me.id, collapsed: snapshot.collapsed)
        }
        guard self.client === client else { throw CancellationError() }
        if thread == nil, let post, !post.rootID.isEmpty {
            setThreadReadDate(post.createdAt.addingTimeInterval(-0.001), rootID: post.rootID, channelID: channel.id)
        }
        keepUnread(key, mark: mark)
        await refresh(client: client, user: me, channels: channels)
    }

    private func keepUnread(_ key: String, mark: UnreadMark) {
        sendingUnreadItems = sendingUnreadItems.filter { $0.value.id != key }
        manualMarks[key] = mark
        snapshot.keptUnread = (snapshot.keptUnread ?? []).union([key])
        revision += 1
        refreshAgain = true
        onChange?()
    }

    func undoLastRead() async -> InboxItem? {
        guard let undo = lastRead, let first = undo.item.firstUnreadPostID ?? undo.item.posts.first?.id else { return nil }
        return await markUnread(undo.item, from: first, restoring: undo) ? undo.item : nil
    }

    private func markUnread(_ item: InboxItem, from postID: String, restoring undo: ReadUndo? = nil,
                            keepOnScroll: Bool = true) async -> Bool {
        guard let client, let me, mutations.insert(item.id).inserted else { return false }
        let priorCursor = memberships[item.channel.id]?.lastViewedAt ?? item.channel.lastPostAt
        let mark = UnreadMark(requested: .now, previousChannelCursor: item.root == nil ? priorCursor : nil)
        defer { if self.client === client { finishMutation(item.id) } }
        do {
            if let root = item.root {
                guard let team = snapshot.threadTeams[root.id] else { return false }
                try await client.markThreadUnread(root.id, teamID: team, userID: me.id, from: postID)
            } else {
                try await client.markChannelUnread(from: postID, userID: me.id, collapsed: snapshot.collapsed)
            }
            guard self.client === client, channels.contains(where: { $0.id == item.channel.id }) else { return false }
            if let undo {
                if lastRead?.order == undo.order { lastRead = nil }
                if let index = snapshot.items.firstIndex(where: { $0.id == item.id }) {
                    let current = snapshot.items[index]
                    let posts = Dictionary((item.posts + current.posts).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                        .values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
                    let existingIDs = Set((current.sentReplies ?? []).map(\.id))
                    let replies = (item.sentReplies ?? []).filter { !existingIDs.contains($0.id) } + (current.sentReplies ?? [])
                    snapshot.items[index] = InboxItem(channel: current.channel, kind: current.kind, posts: posts, root: current.root,
                                                      omittedCount: item.omittedCount, firstUnreadPostID: postID,
                                                      sentReplies: replies.isEmpty ? nil : replies)
                } else { snapshot.items.append(item) }
                if let thread = undo.thread {
                    let restoredCount = snapshot.items.first { $0.id == item.id }?.unreadCount ?? thread.unreadReplies
                    snapshot.threads[thread.id]?.lastViewedAt = thread.lastViewedAt
                    snapshot.threads[thread.id]?.unreadReplies = restoredCount
                    snapshot.threads[thread.id]?.unreadMentions = thread.unreadMentions
                } else if var member = undo.member {
                    member.notifyProps = memberships[item.channel.id]?.notifyProps ?? member.notifyProps
                    snapshot.memberships[item.channel.id] = member
                }
            }
            if keepOnScroll, undo?.wasKeptUnread != false {
                manualMarks[item.id] = mark
                snapshot.keptUnread = (snapshot.keptUnread ?? []).union([item.id])
            }
            if keepOnScroll { sendingUnreadItems = sendingUnreadItems.filter { $0.value.id != item.id } }
            revision += 1
            refreshAgain = true
            onChange?()
            if undo != nil {
                await refresh(client: client, user: me, channels: channels)
            }
            return self.client === client
        } catch {
            if self.client === client { report(error) }
            return false
        }
    }

    func remind(_ item: InboxItem) async {
        guard let client, let me, let post = item.posts.first else { return }
        let date = Date.now.addingTimeInterval(3600)
        do {
            try await client.remindMe(postID: post.id, userID: me.id, at: date)
            guard self.client === client else { return }
            snapshot.snoozed[item.id] = date
            onChange?()
        } catch { if self.client === client { report(error) } }
    }

    /// Root posts advance the author's channel read cursor. Thread replies
    /// advance their own thread cursor when collapsed threads are enabled.
    func sendPreservingUnread(itemID: String?, rootID: String?,
                              send: () async throws -> MMPost) async throws -> MMPost {
        guard let itemID, let item = snapshot.items.first(where: { $0.id == itemID }) else { return try await send() }
        let token = UUID()
        sendingUnreadItems[token] = item
        defer { sendingUnreadItems[token] = nil }
        let post = try await send()
        guard sendingUnreadItems[token] != nil else { return post }
        recordSentReply(post, itemID: itemID)
        guard let first = item.firstUnreadPostID ?? item.posts.first?.id,
              item.root != nil || rootID == nil || !snapshot.collapsed else { return post }
        while sendingUnreadItems[token] != nil && mutations.contains(itemID) {
            await withCheckedContinuation { mutationWaiters[itemID, default: []].append($0) }
        }
        if sendingUnreadItems[token] != nil {
            let restored = await markUnread(item, from: first, keepOnScroll: false)
            if !restored, sendingUnreadItems[token] != nil {
                errorMessage = "Reply sent. Couldn’t restore the unread marker." + (errorMessage.map { " " + $0 } ?? "")
            }
        }
        return post
    }

    private func recordSentReply(_ post: MMPost, itemID: String) {
        guard post.id != post.pendingPostID, post.userID == snapshot.userID,
              let index = snapshot.items.firstIndex(where: { $0.id == itemID && $0.channel.id == post.channelID }),
              snapshot.items[index].sentReplies?.contains(where: { $0.id == post.id }) != true else { return }
        setSentReplies((snapshot.items[index].sentReplies ?? []) + [post], at: index)
    }

    func updateSentReply(_ post: MMPost, removed: Bool) {
        guard let index = snapshot.items.firstIndex(where: {
            $0.channel.id == post.channelID && $0.sentReplies?.contains(where: { $0.id == post.id }) == true
        }), var replies = snapshot.items[index].sentReplies,
              let position = replies.firstIndex(where: { $0.id == post.id }) else { return }
        if removed { replies.remove(at: position) } else { replies[position] = post }
        setSentReplies(replies, at: index)
    }

    private func setSentReplies(_ replies: [MMPost], at index: Int) {
        snapshot.items[index].sentReplies = replies
        // A refresh during cursor restoration can temporarily report this conversation as read.
        for token in sendingUnreadItems.keys where sendingUnreadItems[token]?.id == snapshot.items[index].id {
            sendingUnreadItems[token] = snapshot.items[index]
        }
        revision += 1
        onChange?()
    }

    func reply(_ text: String, to item: InboxItem, markRead: Bool, draftKey: String? = nil,
               threadRootID: String? = nil) async -> Bool {
        let client = self.client
        let account = generation
        let hasMessage = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard client != nil || sendReply != nil, hasMessage || (draftKey != nil && sendReply != nil),
              mutations.insert("reply:" + item.id).inserted else { return false }
        defer { if generation == account { mutations.remove("reply:" + item.id) } }
        do {
            let rootID = item.root?.id ?? threadRootID
            let destination = rootID.map { item.channel.id + ":" + $0 } ?? item.channel.id
            let stableID = replyIDs[destination].flatMap { $0.0 == text ? $0.1 : nil } ?? UUID().uuidString
            replyIDs[destination] = (text, stableID)
            let post: MMPost
            let preserveID = markRead ? nil : item.id
            if let sendReply { post = try await sendReply(text, item.channel.id, rootID, draftKey, preserveID) }
            else if let client {
                post = try await sendPreservingUnread(itemID: preserveID, rootID: rootID) {
                    try await client.send(text, in: item.channel.id, pendingPostID: stableID, rootID: rootID)
                }
            }
            else { return false }
            guard generation == account else { return false }
            replyIDs[destination] = nil
            if markRead && post.id != post.pendingPostID { await self.markRead(item, allowUndo: false) }
            return true
        } catch is BroadcastCancelled { return false }
        catch { if generation == account { report(error) }; return false }
    }

    func markAllRead() async {
        let original = items
        for item in original {
            guard !Task.isCancelled, self.snapshot.items.contains(where: { $0.id == item.id }) else { continue }
            await markRead(item, allowUndo: false)
        }
    }


}

struct InboxMentionMatcher {
    private let pattern: NSRegularExpression?
    init(user: MMUser, keywords: String, directOnly: Bool, broadcast: Bool) {
        var terms = ["@" + user.username]
        if !directOnly {
            terms += keywords.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if let name = user.mentionFirstName, !name.isEmpty { terms.append(name) }
            if broadcast && user.notifyProps?["channel"] != "false" { terms += ["@channel", "@here", "@all"] }
        }
        let alternatives = terms.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        pattern = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_@])(?:\(alternatives))(?![\\p{L}\\p{N}_-]|\\.[\\p{L}\\p{N}_])", options: [.caseInsensitive])
    }
    func reasons(in text: String, username: String) -> [InboxReason] {
        guard let pattern else { return [] }
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let term = String(text[range])
            if term.lowercased() == "@" + username.lowercased() { return .mention }
            if ["@channel", "@here", "@all"].contains(term.lowercased()) { return .broadcast(term) }
            return .keyword(term)
        }
    }

    func matches(_ text: String) -> Bool {
        pattern?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
