import Foundation
import MFlowCore

/// A new message worth pointing out while the person is looking elsewhere.
package struct Notice: Sendable {
    /// The conversation or thread it was written in. A newer notice from there replaces this one.
    package let place: String
    package let title: String
    package let post: MMPost
}

/// A thread the person follows that has new replies. Reading it needs the team it was listed in.
struct UnreadThread: Equatable {
    let thread: MMFollowedThread
    let teamID: String
    var channelID: String { thread.post.channelID }
}

package enum InboxKind: Hashable, Sendable { case direct, favorite, mentions, thread }

/// The title above the new messages of one conversation or thread in the Inbox.
package struct InboxHeading: Hashable, Sendable {
    package let kind: InboxKind
    package let title: String
    package let note: String
    package let source: MessageSource
    /// The conversation or thread, for marking it as read.
    package let place: String
}

/// A conversation or thread with something the person wants to read.
struct InboxItem {
    let place: String
    let kind: InboxKind
    let channel: MMChannel
    let rootID: String?
    let unread: Int
    let since: Date
    /// Changes when its messages have to be fetched again.
    var version: String { "\(unread) \(since.timeIntervalSince1970)" }
}

/// Finds a person's name, keywords and announcements in a message, by the rules of the Mac app.
struct MentionMatcher {
    private let pattern: NSRegularExpression?

    init(user: MMUser, includesAnnouncements: Bool) {
        var terms = ["@" + user.username] + user.mentionKeys
        if let name = user.mentionFirstName, !name.isEmpty { terms.append(name) }
        if includesAnnouncements, user.notifyProps?["channel"] != "false" { terms += ["@channel", "@here", "@all"] }
        let alternatives = terms.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        pattern = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_@])(?:\(alternatives))(?![\\p{L}\\p{N}_-]|\\.[\\p{L}\\p{N}_])", options: .caseInsensitive)
    }

    func matches(_ text: String) -> Bool { pattern?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
}

// MARK: - Followed threads

extension ChatModel {
    /// What is new in a conversation, including replies in threads the person follows. Muted ones only count mentions.
    func news(in channelID: String) -> (unread: Int, mentions: Int, isMuted: Bool) {
        let count = counts[channelID] ?? Counts(), replies = repliesByChannel[channelID] ?? (0, 0)
        let mentions = count.mentions + replies.mentions
        return (count.isMuted ? mentions : count.unread + replies.unread, mentions, count.isMuted)
    }

    func refreshThreads() async {
        pendingThreads = nil
        guard let me, collapsed, !isStopped else { return }
        let started = threadRevision
        var found: [String: UnreadThread] = [:]
        await withTaskGroup(of: (String, [MMFollowedThread]?).self) { group in
            // Every team also lists the threads of direct messages, so ask only the first for those.
            for (index, team) in teamIDs.enumerated() {
                group.addTask { [service] in (team, try? await service.followedThreads(userID: me.id, teamID: team, unreadOnly: true, excludeDirect: index > 0)) }
            }
            for await (team, threads) in group {
                // A team that does not answer keeps what is known.
                let known = unreadThreads.filter { $0.value.teamID == team }
                found.merge(threads.map { Dictionary($0.map { ($0.id, UnreadThread(thread: $0, teamID: team)) }, uniquingKeysWith: { $1 }) } ?? known) { $1 }
            }
        }
        guard !isStopped else { return }
        // Something was read in the meantime, so this answer may be out of date.
        guard threadRevision == started else { scheduleThreads(after: 1); return }
        found = found.filter { $0.value.thread.unreadReplies > 0 }
        if found != unreadThreads {
            for place in Set(unreadThreads.keys).subtracting(found.keys) { onNoticeSeen(place) }
            unreadThreads = found
            resolveUsers(found.values.map(\.thread.post.userID))
            for conversation in conversations { conversation.threadsChanged() }
            onChange(.sidebar)
        }
        decideNotices()
    }

    func scheduleThreads(after seconds: Double) {
        guard collapsed, pendingThreads == nil else { return }
        pendingThreads = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await self?.refreshThreads()
        }
    }

    package func markThreadRead(_ rootID: String) {
        guard let me, let unread = unreadThreads.removeValue(forKey: rootID) else { return }
        threadRevision += 1
        for conversation in conversations where conversation.channelID == unread.channelID { conversation.onChange(.timeline) }
        onChange(.sidebar)
        onNoticeSeen(rootID)
        let replies = (timelines[unread.channelID]?.posts ?? []) + (threads[rootID] ?? [])
        let newest = replies.lazy.filter { $0.rootID == rootID }.map(\.createdAt).max() ?? .distantPast
        Task {
            do { try await service.markThreadRead(rootID, teamID: unread.teamID, userID: me.id, through: max(newest, unread.thread.lastReplyAt)) }
            catch { if !handle(error) { scheduleThreads(after: 5) } }
        }
    }
}

// MARK: - Notices

extension ChatModel {
    package func mentionsMe(_ text: String, in channelID: String) -> Bool {
        guard let me else { return false }
        let announcements = counts[channelID]?.props["ignore_channel_mentions"] != "on"
        let matcher = matchers[announcements] ?? MentionMatcher(user: me, includesAnnouncements: announcements)
        matchers[announcements] = matcher
        return matcher.matches(text)
    }

    /// Follows the person's Mattermost notification settings, as the Mac app does.
    func considerNotice(_ post: MMPost) {
        guard let me, post.userID != me.id, !post.isDeleted, !post.type.hasPrefix("system_"), presence != .dnd else { return }
        // A new conversation, which the next refresh brings.
        guard let channel = channel(post.channelID), let props = counts[post.channelID]?.props else { undecided.append(post); return }
        let isDirect = isDirect(channel.id), isMentioned = mentionsMe(post.message, in: channel.id)
        let isReply = collapsed && !post.rootID.isEmpty
        let follows = isReply && unreadThreads[post.rootID] != nil
        func setting(_ name: String, _ standard: String) -> String {
            if let own = props[name], !own.isEmpty, own != "default" { return own }
            return me.notifyProps?[name] ?? standard
        }
        let own = props["desktop"].flatMap { $0 == "default" || $0.isEmpty ? nil : $0 }
        if own == nil, props["mark_unread"] == "mention" { return }
        let level = own ?? me.notifyProps?["desktop"] ?? "mention"
        guard level != "none" else { return }
        // Only the server knows whether the person follows this thread.
        if isReply, !isDirect, !isMentioned, !follows {
            if setting("desktop_threads", "all") == "all" { undecided.append(post) }
            return
        }
        guard isDirect || isMentioned || follows && setting("desktop_threads", "all") == "all" || level == "all" else { return }
        guard !conversations.contains(where: { $0.isShowing(post) }) else { return }
        Task {
            if users[post.userID] == nil, let found = try? await service.users(ids: [post.userID]) { users.merge(found) { $1 } }
            let verb = isReply ? " replied" : ""
            onNotice(Notice(place: isReply ? post.rootID : channel.id,
                            title: author(of: post) + (channel.type == "D" ? verb : "\(verb) in \(channel.displayName)"), post: post))
        }
    }

    /// Messages that had to wait for the server's answer about their conversation or thread.
    func decideNotices() {
        let waiting = undecided
        undecided = []
        for post in waiting where channel(post.channelID) != nil && counts[post.channelID] != nil {
            if collapsed, !post.rootID.isEmpty, unreadThreads[post.rootID] == nil { continue }
            considerNotice(post)
        }
    }
}

// MARK: - Inbox

extension ChatModel {
    /// Direct messages, favorites, mentions and followed threads with something new.
    var inboxItems: [InboxItem] {
        var items: [InboxItem] = []
        for channel in channels {
            guard let count = counts[channel.id], count.unread > 0 else { continue }
            let kind: InboxKind
            if isDirect(channel.id) { kind = .direct }
            else if !count.isMuted, favorites[channel.teamID]?.contains(channel.id) == true { kind = .favorite }
            else if count.mentions > 0 { kind = .mentions }
            else { continue }
            items.append(InboxItem(place: channel.id, kind: kind, channel: channel, rootID: nil,
                                   unread: kind == .mentions ? count.mentions : count.unread, since: count.lastViewed))
        }
        for (rootID, unread) in unreadThreads {
            guard let channel = channel(unread.channelID) else { continue }
            if counts[channel.id]?.isMuted == true, unread.thread.unreadMentions ?? 0 == 0 { continue }
            items.append(InboxItem(place: rootID, kind: .thread, channel: channel, rootID: rootID,
                                   unread: unread.thread.unreadReplies, since: unread.thread.lastViewedAt))
        }
        return items
    }

    /// Unread messages in the Inbox.
    package var inboxCount: Int { inboxItems.reduce(0) { $0 + $1.unread } }
    /// Whether any conversation that is not muted has something new.
    package var hasNews: Bool { channels.contains { news(in: $0.id).unread > 0 } }

    /// Fetches the messages of everything in the Inbox that is not here yet.
    package func loadInbox() async {
        guard !isLoadingInbox else { reloadsInbox = true; return }
        isLoadingInbox = true
        defer { isLoadingInbox = false; onChange(.inbox) }
        repeat {
            reloadsInbox = false
            let items = inboxItems
            inbox = inbox.filter { place, _ in items.contains { $0.place == place } }
            for item in items where inbox[item.place]?.version != item.version {
                guard let me, !isStopped else { return }
                do {
                    let posts = if let rootID = item.rootID { try await service.thread(rootID, unreadAfter: item.since) }
                    else { try await service.unreadPosts(userID: me.id, channelID: item.channel.id, since: item.since, collapsed: collapsed, fromLatestPage: false) }
                    var new = posts.filter { $0.id != item.rootID && $0.createdAt > item.since && $0.userID != me.id && !$0.isDeleted && !$0.type.hasPrefix("system_") }
                    if item.kind == .mentions {
                        // The server may know of mentions this app does not, such as those of a group.
                        let mentions = new.filter { mentionsMe($0.message, in: item.channel.id) }
                        if !mentions.isEmpty { new = mentions }
                    }
                    inbox[item.place] = (item.version, posts.first { $0.id == item.rootID }, new)
                    resolveUsers(posts.map(\.userID))
                    onChange(.inbox)
                } catch {
                    if handle(error) { return }
                    inboxFailure = ErrorText.describe(error)
                    return
                }
            }
            inboxFailure = nil
        } while reloadsInbox
    }

    /// Direct messages first, then what has been waiting longest.
    package func inboxRows(now: Date = .now) -> [TimelineRow] {
        let shown = inboxItems.compactMap { item in inbox[item.place].flatMap { $0.posts.isEmpty ? nil : (item: item, root: $0.root, posts: $0.posts) } }
        return shown.sorted { a, b in
            if (a.item.kind == .direct) != (b.item.kind == .direct) { return a.item.kind == .direct }
            return (a.posts[0].createdAt, a.item.place) < (b.posts[0].createdAt, b.item.place)
        }.flatMap { item, root, posts -> [TimelineRow] in
            let limit = 10, count = item.unread
            var notes: [String]
            switch item.kind {
            case .direct, .favorite: notes = [count == 1 ? "1 new message" : "\(count) new messages"]
            case .mentions:
                let others = (counts[item.channel.id]?.unread ?? 0) - posts.count
                notes = [count == 1 ? "You were mentioned" : "You were mentioned \(count) times"]
                if others > 0 { notes.append(others == 1 ? "1 other new message" : "\(others) other new messages") }
            case .thread: notes = [count == 1 ? "1 new reply in a thread" : "\(count) new replies in a thread"]
            }
            if posts.count > limit { notes.append("the last \(limit) are shown") }
            let source = MessageSource(postID: posts[0].id, channelID: item.channel.id, rootID: item.rootID ?? (posts[0].rootID.isEmpty ? posts[0].id : posts[0].rootID),
                                       title: title(of: item.channel), canOpen: true)
            var rows: [TimelineRow] = [.inbox(InboxHeading(kind: item.kind, title: source.title, note: notes.joined(separator: " · "), source: source, place: item.place))]
            var above: MMPost?
            @MainActor func add(_ post: MMPost, isReply: Bool) {
                var row = row(post)
                row.startsGroup = !continues(above, post) || above?.id == item.rootID
                row.isReply = isReply
                let day = DayLabel.text(for: post.createdAt, now: now)
                row.day = day == "Today" ? nil : day
                rows.append(.post(row))
                above = post
            }
            if let root { add(root, isReply: false) }
            for post in posts.suffix(limit) { add(post, isReply: item.kind == .thread) }
            return rows
        }
    }

    package func markInboxRead(_ place: String) {
        if unreadThreads[place] != nil { markThreadRead(place) } else { readChannel(place) }
        onChange(.inbox)
    }

    package func markInboxRead() { for item in inboxItems { markInboxRead(item.place) } }
}
