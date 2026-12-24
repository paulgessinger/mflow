import Foundation

public enum FollowLevel: String, CaseIterable, Codable, Sendable {
    case everything, mentions, quiet, muted

    public init(notifications: [String: String], globalDesktop: String?) {
        let desktop = notifications["desktop"].flatMap { $0 == "default" ? nil : $0 } ?? globalDesktop
        if desktop == "all" { self = .everything }
        else if desktop == "none" { self = .muted }
        else if notifications["mark_unread"] == "mention" && notifications["ignore_channel_mentions"] == "on" { self = .quiet }
        else { self = .mentions }
    }

    public func applying(to original: [String: String]) -> [String: String] {
        var props = original
        props["desktop"] = self == .everything ? "all" : self == .muted ? "none" : "mention"
        props["mark_unread"] = self == .quiet || self == .muted ? "mention" : "all"
        props["channel_auto_follow_threads"] = self == .everything ? "on" : "off"
        props["ignore_channel_mentions"] = self == .quiet ? "on" : "default"
        if self == .muted { props["push"] = "none" }
        else if original["desktop"] == "none" && original["push"] == "none" { props["push"] = "default" }
        return props
    }
}

public struct MMMembership: Codable, Hashable, Sendable {
    public let channelID: String
    public var lastViewedAt: Date
    public var msgCount: Int
    public var msgCountRoot: Int?
    public var mentionCount: Int
    public var mentionCountRoot: Int?
    public var notifyProps: [String: String]
    enum CodingKeys: String, CodingKey {
        case channelID = "channel_id", lastViewedAt = "last_viewed_at", msgCount = "msg_count"
        case msgCountRoot = "msg_count_root", mentionCount = "mention_count", mentionCountRoot = "mention_count_root"
        case notifyProps = "notify_props"
    }
    public func unread(in channel: MMChannel, collapsed: Bool) -> Int {
        // The directory and membership counts are separate snapshots. A confirmed read
        // cursor covering the latest activity must win even if a counter is still behind.
        let latest = collapsed ? (channel.lastRootPostAt ?? channel.lastPostAt) : channel.lastPostAt
        if latest.timeIntervalSince1970 > 0, latest <= lastViewedAt { return 0 }
        if collapsed, let total = channel.totalMsgCountRoot, let count = msgCountRoot { return max(0, total - count) }
        return max(0, channel.totalMsgCount - msgCount)
    }
}

public struct MMFollowedThread: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let post: MMPost
    public var lastViewedAt: Date
    public let lastReplyAt: Date
    public var unreadReplies: Int
    public var unreadMentions: Int?
    /// The thread's own count. The embedded root post does not carry one in thread listings.
    public var replyCount: Int?
    public var participants: [Participant]?
    public struct Participant: Codable, Hashable, Sendable { public let id: String }
    enum CodingKeys: String, CodingKey {
        case id, post, lastViewedAt = "last_viewed_at", lastReplyAt = "last_reply_at", unreadReplies = "unread_replies"
        case unreadMentions = "unread_mentions"
        case replyCount = "reply_count", participants
    }
}

private struct InboxPostPage: Decodable {
    let order: [String]
    let posts: [String: MMPost]
    let prev_post_id: String?
    let next_post_id: String?
    let has_next: Bool?
    var ordered: [MMPost] {
        order.compactMap { posts[$0] }
            .filter { !$0.isDeleted }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }
}

public struct MMTeamReadPlan: Sendable {
    public let teamID: String
    public let userID: String
    fileprivate let channels: [String]
    fileprivate let threads: [MMFollowedThread]
    public var channelCount: Int { channels.count }
    public var threadCount: Int { threads.count }
    public var isEmpty: Bool { channels.isEmpty && threads.isEmpty }
}

extension MattermostClient {
    public func teamIDs(userID: String) async throws -> [String] {
        struct Team: Decodable { let id: String }
        let teams: [Team] = try await get(["users", userID, "teams"])
        return teams.map(\.id)
    }

    public func membership(in channelID: String, userID: String) async throws -> MMMembership {
        let member: MMMembership = try await get(["channels", channelID, "members", userID])
        guard member.channelID == channelID else { throw MattermostError.invalidResponse }
        return member
    }

    public func memberships(userID: String) async throws -> [MMMembership] {
        let size = 200
        var members: [MMMembership] = []
        var page = 0
        while true {
            try Task.checkCancellation()
            let batch: [MMMembership] = try await get(["users", userID, "channel_members"], query: [
                URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "per_page", value: String(size))
            ])
            members.append(contentsOf: batch)
            if batch.count < size { return members }
            page += 1
        }
    }

    public func updateDesktopNotifications(_ value: String, in channelID: String, userID: String) async throws {
        try await updateFollowLevel(["desktop": value], in: channelID, userID: userID)
    }

    public func updateFollowLevel(_ props: [String: String], in channelID: String, userID: String) async throws {
        _ = try await request(["channels", channelID, "members", userID, "notify_props"], method: "PUT",
                              body: JSONEncoder().encode(props))
    }

    public func collapsedThreadsEnabled(userID: String) async throws -> Bool {
        struct Preference: Decodable { let category, name, value: String }
        let preferences: [Preference] = try await get(["users", userID, "preferences"])
        let preference = preferences.first { $0.category == "display_settings" && $0.name == "collapsed_reply_threads" }
        return preference.map { !["off", "false"].contains($0.value.lowercased()) } ?? true
    }

    public func setMentionKeys(_ keys: String, for user: MMUser) async throws -> MMUser {
        // Mattermost replaces the entire notify_props dictionary on a user patch.
        let current = try await currentUser()
        guard current.id == user.id else { throw MattermostError.invalidResponse }
        var props = current.notifyProps ?? [:]
        props["mention_keys"] = keys
        let data = try await request(["users", user.id, "patch"], method: "PUT",
                                     body: JSONEncoder().encode(["notify_props": props]))
        return try decode(MMUser.self, from: data)
    }

    /// A bounded window at the read marker, including top-level posts for the collapsed timeline.
    public func unreadTimeline(userID: String, channelID: String, collapsed: Bool = true) async throws -> [MMPost] {
        let page: InboxPostPage = try await get(["users", userID, "channels", channelID, "posts", "unread"], query: [
            .init(name: "limit_before", value: "1"), .init(name: "limit_after", value: String(Self.pageSize)),
            .init(name: "collapsedThreads", value: String(collapsed)), .init(name: "skipFetchThreads", value: "true")
        ])
        return page.ordered.filter { $0.channelID == channelID }
    }

    public func latestTimelinePost(channelID: String) async throws -> MMPost? {
        let page: InboxPostPage = try await get(["channels", channelID, "posts"], query: [
            .init(name: "per_page", value: "1"), .init(name: "collapsedThreads", value: "true")
        ])
        return page.ordered.last { $0.channelID == channelID && $0.rootID.isEmpty }
    }

    public func unreadPosts(userID: String, channelID: String, since lastViewed: Date, collapsed: Bool,
                            fromLatestPage: Bool = false) async throws -> [MMPost] {
        let size = 100
        let shared = [URLQueryItem(name: "skipFetchThreads", value: "true"),
                      URLQueryItem(name: "collapsedThreads", value: String(collapsed))]
        let path = ["channels", channelID, "posts"]
        // The activity popover captures a cursor when opened. Paging back to that timestamp
        // also works if another window has since advanced the server's unread marker.
        let backwards = fromLatestPage || lastViewed.timeIntervalSince1970 <= 0
        var page: InboxPostPage
        if backwards {
            page = try await get(path, query: shared + [.init(name: "per_page", value: String(size))])
        } else {
            page = try await get(["users", userID, "channels", channelID, "posts", "unread"],
                                 query: shared + [.init(name: "limit_before", value: "1"),
                                                  .init(name: "limit_after", value: String(size))])
        }
        var byID: [String: MMPost] = [:]
        var cursors: Set<String> = []
        while true {
            try Task.checkCancellation()
            let ordered = page.ordered.filter { $0.channelID == channelID }
            for post in ordered where post.createdAt > lastViewed { byID[post.id] = post }
            guard let anchor = backwards ? ordered.first : ordered.last,
                  !backwards || anchor.createdAt > lastViewed else { break }
            let cursor = backwards ? page.prev_post_id : page.next_post_id
            // Some unread responses omit cursor IDs even when the requested page is full.
            let hasMore = page.order.count >= size || !(cursor ?? "").isEmpty || (!backwards && page.has_next == true)
            guard hasMore, cursors.insert(anchor.id).inserted else { break }
            page = try await get(path, query: shared + [.init(name: backwards ? "before" : "after", value: anchor.id),
                                                       .init(name: "per_page", value: String(size))])
        }
        return byID.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    /// `since` leaves out threads without a new reply or a change to their read or follow state after that time.
    public func followedThreads(userID: String, teamID: String, unreadOnly: Bool = false, excludeDirect: Bool = false,
                                since: Date? = nil) async throws -> [MMFollowedThread] {
        struct Page: Decodable { let threads: [MMFollowedThread]? }
        let size = 100
        var threads: [MMFollowedThread] = []
        var cursors: Set<String> = []
        var cursor: String?
        while true {
            try Task.checkCancellation()
            var query = [URLQueryItem(name: "per_page", value: String(size)), .init(name: "unread", value: String(unreadOnly)),
                         .init(name: "threadsOnly", value: "true")]
            if let since { query.append(.init(name: "since", value: String(Int64(since.timeIntervalSince1970 * 1_000)))) }
            if excludeDirect { query.append(.init(name: "excludeDirect", value: "true")) }
            if let cursor { query.append(.init(name: "before", value: cursor)) }
            let page: Page = try await get(["users", userID, "teams", teamID, "threads"], query: query)
            let batch = page.threads ?? []
            threads += batch
            guard batch.count == size, let last = batch.last?.id, cursors.insert(last).inserted else { return threads }
            cursor = last
        }
    }

    public func followedThread(_ rootID: String, teamID: String, userID: String) async throws -> MMFollowedThread? {
        do {
            let thread: MMFollowedThread = try await get(["users", userID, "teams", teamID, "threads", rootID])
            guard thread.id == rootID, thread.post.id == rootID else { throw MattermostError.invalidResponse }
            return thread
        } catch MattermostError.http(status: 404, message: _) {
            return nil
        }
    }

    public func thread(_ rootID: String, unreadAfter: Date? = nil) async throws -> [MMPost] {
        let size = 100
        var byID: [String: MMPost] = [:]
        var cursor: MMPost?
        while true {
            try Task.checkCancellation()
            var query = [URLQueryItem(name: "perPage", value: String(size)), .init(name: "direction", value: "down"),
                         .init(name: "collapsedThreads", value: "true")]
            if let cursor {
                query += [.init(name: "fromPost", value: cursor.id),
                          .init(name: "fromCreateAt", value: String(Int64((cursor.createdAt.timeIntervalSince1970 * 1000).rounded())))]
            } else if let unreadAfter, unreadAfter.timeIntervalSince1970 > 0 {
                query.append(.init(name: "fromCreateAt", value: String(Int64((unreadAfter.timeIntervalSince1970 * 1000).rounded()))))
            }
            let page: InboxPostPage = try await get(["posts", rootID, "thread"], query: query)
            let ordered = page.ordered.filter { $0.id == rootID || $0.rootID == rootID }
            if let root = page.posts[rootID] { byID[rootID] = root }
            let unseen = ordered.filter { byID[$0.id] == nil }
            for post in unseen { byID[post.id] = post }
            guard page.has_next ?? (ordered.count >= size), let last = unseen.last else { break }
            cursor = last
        }
        return byID.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    public func setThreadFollowing(_ following: Bool, rootID: String, teamID: String, userID: String) async throws {
        _ = try await request(["users", userID, "teams", teamID, "threads", rootID, "following"], method: following ? "PUT" : "DELETE")
    }

    @discardableResult
    public func viewChannel(_ channelID: String, userID: String, collapsed: Bool) async throws -> Date? {
        struct Payload: Encodable { let channel_id: String; let collapsed_threads_supported: Bool }
        struct Receipt: Decodable { let last_viewed_at_times: [String: Date]? }
        let data = try await request(["channels", "members", userID, "view"], method: "POST",
                                     body: JSONEncoder().encode(Payload(channel_id: channelID, collapsed_threads_supported: collapsed)))
        return try decode(Receipt.self, from: data).last_viewed_at_times?[channelID]
    }

    public func markChannelUnread(from postID: String, userID: String, collapsed: Bool) async throws {
        _ = try await request(["users", userID, "posts", postID, "set_unread"], method: "POST",
                              body: JSONEncoder().encode(["collapsed_threads_supported": collapsed]))
    }

    public func markThreadRead(_ rootID: String, teamID: String, userID: String, through date: Date) async throws {
        let timestamp = String(Int64((date.timeIntervalSince1970 * 1000).rounded()))
        _ = try await request(["users", userID, "teams", teamID, "threads", rootID, "read", timestamp], method: "PUT")
    }

    public func prepareTeamRead(_ teamID: String, userID: String, channelIDs allowed: Set<String>? = nil) async throws -> MMTeamReadPlan {
        let path = ["users", userID, "teams", teamID, "channels"]
        async let joined: [MMChannel] = get(path)
        async let memberships: [MMMembership] = get(path + ["members"])
        async let followed = followedThreads(userID: userID, teamID: teamID, unreadOnly: true)
        let (channels, members, threads) = try await (joined, memberships, followed)

        // Mattermost includes shared direct and group conversations in team queries.
        let owned = channels.filter { $0.teamID == teamID && ($0.type == "O" || $0.type == "P") && allowed?.contains($0.id) != false }
        let channelIDs = Set(owned.map(\.id))
        let byChannel = Dictionary(members.map { ($0.channelID, $0) }, uniquingKeysWith: { first, _ in first })
        let unread = owned.filter { channel in
            guard let member = byChannel[channel.id] else { return false }
            return member.unread(in: channel, collapsed: false) > 0 || member.mentionCount > 0 ||
                member.unread(in: channel, collapsed: true) > 0 || (member.mentionCountRoot ?? 0) > 0
        }
        return MMTeamReadPlan(teamID: teamID, userID: userID, channels: unread.map(\.id),
                              threads: threads.filter { channelIDs.contains($0.post.channelID) })
    }

    public func markTeamRead(_ plan: MMTeamReadPlan, collapsed: Bool) async throws {
        for channelID in plan.channels {
            try Task.checkCancellation()
            try await viewChannel(channelID, userID: plan.userID, collapsed: collapsed)
        }
        for thread in plan.threads {
            try Task.checkCancellation()
            try await markThreadRead(thread.id, teamID: plan.teamID, userID: plan.userID, through: thread.lastReplyAt)
        }
    }

    public func markThreadUnread(_ rootID: String, teamID: String, userID: String, from postID: String) async throws {
        _ = try await request(["users", userID, "teams", teamID, "threads", rootID, "set_unread", postID], method: "POST")
    }

    public func remindMe(postID: String, userID: String, at date: Date) async throws {
        _ = try await request(["users", userID, "posts", postID, "reminder"], method: "POST",
                              body: JSONEncoder().encode(["target_time": Int64(date.timeIntervalSince1970 * 1000)]))
    }
}
