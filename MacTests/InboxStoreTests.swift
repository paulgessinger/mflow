import Foundation
import os
import XCTest
@testable import MFlow
@testable import MFlowCore

final class InboxStoreTests: XCTestCase {
    func testNotificationPreferencePreservesOlderInboxSettings() throws {
        var settings = InboxSettings()
        settings.focusMode = .directOnly
        settings.showBadge = false
        func roundTrip(_ value: InboxSettings) throws -> InboxSettings {
            try JSONDecoder().decode(InboxSettings.self, from: JSONEncoder().encode(value))
        }
        settings = try roundTrip(settings)
        XCTAssertTrue(settings.notificationsEnabled)
        settings.notificationsEnabled = false
        settings = try roundTrip(settings)
        XCTAssertFalse(settings.notificationsEnabled)
        XCTAssertEqual(settings.focusMode, .directOnly)
        XCTAssertFalse(settings.showBadge)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: Any) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(type, from: JSONSerialization.data(withJSONObject: json))
    }

    private func channel(_ id: String, type: String = "O") throws -> MMChannel {
        try decode(MMChannel.self, ["id": id, "name": id, "display_name": id, "type": type,
                                    "team_id": "team", "last_post_at": 9000, "total_msg_count": 14, "total_msg_count_root": 10])
    }
    private func membership(_ id: String, level: FollowLevel) throws -> MMMembership {
        try decode(MMMembership.self, Self.membershipJSON(id, level: level))
    }
    fileprivate static func membershipJSON(_ id: String, level: FollowLevel, mentions: Int = 1) -> [String: Any] {
        ["channel_id": id, "last_viewed_at": 2000, "msg_count": 4, "msg_count_root": 2,
         "mention_count": mentions, "mention_count_root": mentions, "notify_props": level.applying(to: ["email": "default"])]
    }
    private func post(_ id: String, text: String, time: Int, root: String = "", author: String = "peer") -> MMPost {
        MMPost(pendingID: id, channelID: "c", userID: author, message: text, rootID: root,
               createdAt: Date(timeIntervalSince1970: Double(time)))
    }
    private func user() throws -> MMUser {
        try decode(MMUser.self, ["id": "self", "username": "sam", "first_name": "Samuel",
                                 "notify_props": ["first_name": "true", "channel": "true"]])
    }

    func testThreadExpansionPersistsPerConversation() throws {
        var settings = InboxSettings()
        XCTAssertFalse(settings[expandThreads: "channel"])
        settings[expandThreads: "channel"] = true
        settings[expandThreads: "dm"] = true
        settings[expandThreads: "channel"] = false
        let restored = try JSONDecoder().decode(InboxSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(restored[expandThreads: "channel"])
        XCTAssertTrue(restored[expandThreads: "dm"])
        XCTAssertFalse(restored[expandThreads: "other"])
    }

    func testExpandedTimelineKeepsRepliesInOrderEvenWithoutLoadedParent() {
        let cache = ChannelTimelineCache()
        let posts = [post("root", text: "Root", time: 1), post("reply", text: "Reply", time: 2, root: "root"),
                     post("plain", text: "Plain", time: 3), post("orphan", text: "Older thread", time: 4, root: "older")]
        func rows(_ expanded: Bool) -> [ChannelTimelineRow] {
            cache.rows(in: posts, firstUnreadID: nil, expandedIDs: [], revealing: nil, expandThreads: expanded)
        }
        XCTAssertEqual(rows(false).map(\.id), ["root", "plain"])
        XCTAssertEqual(rows(true).map(\.id), posts.map(\.id))
        XCTAssertEqual(rows(true).map(\.index), Array(posts.indices))
        XCTAssertEqual(rows(false).map(\.index), [0, 1])
    }

    func testTimelineShowsThreadsAsOneRowWithASummary() {
        let posts = [post("root", text: "Slides", time: 1), post("r1", text: "First", time: 2, root: "root", author: "lena"),
                     post("plain", text: "Hello", time: 3), post("r2", text: "Second", time: 4, root: "root", author: "tomas"),
                     post("r3", text: "Third", time: 5, root: "root", author: "lena"),
                     post("orphan", text: "Reply to an older message", time: 6, root: "older")]
        XCTAssertEqual(ThreadSummary.roots(in: posts).map(\.id), ["root", "plain"])
        let summaries = ThreadSummary.summaries(in: posts) { $0 == "root" ? 2 : 0 }
        XCTAssertEqual(Array(summaries.keys), ["root"])
        let summary = summaries["root"]
        XCTAssertEqual(summary?.count, 3)
        XCTAssertEqual(summary?.unread, 2)
        XCTAssertEqual(summary?.participants, ["tomas", "lena"])
        XCTAssertEqual(summary?.latest?.id, "r3")
        // A freshly cached parent may lack a reply count even when the thread directory
        // already knows about unread replies that should make its chip visible.
        let sparse = ThreadSummary.summaries(in: [posts[0]]) { _ in 2 }
        XCTAssertEqual(sparse["root"]?.count, 2)
        XCTAssertEqual(sparse["root"]?.unread, 2)
    }

    func testOpeningWindowIncludesEarlierUnreadMessagesAndThreads() {
        let cache = ChannelTimelineCache()
        let posts = (1...100).map { post("p" + String($0), text: "Message", time: $0) }
        let rows = cache.rows(in: posts, firstUnreadID: nil, expandedIDs: [], revealing: nil)
        let recent = ChannelTimelineRow.openingRows(rows, unread: nil, threads: [:])
        XCTAssertEqual(recent.count, 40)
        XCTAssertEqual(recent.first?.index, 60)
        XCTAssertEqual(ChannelTimelineRow.openingRows(rows, unread: nil, threads: [:], keeping: "p5").first?.id, "p5")
        XCTAssertEqual(ChannelTimelineRow.openingRows(rows, unread: "p10", threads: [:]).count, 100)
        XCTAssertEqual(ChannelTimelineRow.openingRows(rows, unread: "p90", threads: ["p5": 1]).count, 100)
        XCTAssertTrue(ChannelTimelineRow.openingRows([], unread: nil, threads: [:]).isEmpty)
    }

    func testTimelineCacheInvalidatesOnEditsAndReadChanges() {
        let cache = ChannelTimelineCache()
        let root = post("root", text: "Original", time: 1)
        let reply = post("reply", text: "First", time: 2, root: "root")
        let posts = [root, reply]
        XCTAssertEqual(cache.threads(in: posts, unread: ["root": 1])["root"]?.unread, 1)
        XCTAssertEqual(cache.threads(in: posts, unread: [:])["root"]?.unread, 0)
        let edited = post("reply", text: "Edited", time: 2, root: "root")
        XCTAssertEqual(cache.threads(in: [root, edited], unread: [:])["root"]?.latest, edited)
        XCTAssertEqual(cache.roots(in: [root]), [root])
        XCTAssertTrue(cache.threads(in: [root], unread: [:]).isEmpty)
    }

    func testMembershipDisclosuresRespectDatesUnreadBoundariesAndMessageTargets() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let types = ["system_join_channel", "system_leave_team", "system_guest_join_channel", "system_join_leave",
                     "system_add_to_team", "system_header_change", "", "system_remove_from_team", "system_leave_channel"]
        let roots: [MMPost] = try types.enumerated().map { index, type in
            // A real message deliberately uses the same text as a system notice.
            try decode(MMPost.self, ["id": "p\(index)", "channel_id": "room", "user_id": "member",
                                     "message": "Sam left the team.", "type": type,
                                     "create_at": (index < 4 ? 0 : 86_400_000) + index * 1000])
        }
        func rows(expanded: Set<String> = [], target: String? = nil) -> [ChannelTimelineRow] {
            ChannelTimelineRow.rows(in: roots, firstUnreadID: "p2", expandedIDs: expanded,
                                    revealing: target, calendar: calendar)
        }
        XCTAssertEqual(rows().map(\.id), ["p0", "p2", "p4", "p5", "p6", "p7"])
        guard case let .membership(unread, expanded: false) = rows()[1].content else {
            return XCTFail("The unread divider should begin a separate collapsed group")
        }
        XCTAssertEqual(unread.map(\.id), ["p2", "p3"])
        XCTAssertEqual(rows(expanded: ["p0"]).map(\.id), ["p0", "p1", "p2", "p4", "p5", "p6", "p7"])
        let revealed = rows(target: "p8")
        XCTAssertEqual(revealed.map(\.id), ["p0", "p2", "p4", "p5", "p6", "p7", "p8"])
        guard case .membershipDetail = revealed.last?.content else { return XCTFail("The linked notice needs its own scroll target") }
        guard case .message = revealed[3].content, case .message = revealed[4].content else {
            return XCTFail("Other system events and ordinary posts should stay in the conversation")
        }
    }

    #if os(macOS)
    func testInboxListGroupsItemsByKindAndKeepsStoreOrderInsideAGroup() throws {
        let c = try channel("c")
        func item(_ id: String, _ kind: InboxKind) throws -> InboxItem {
            InboxItem(channel: try channel(id), kind: kind, posts: [post(id, text: id, time: 1)], root: nil, omittedCount: 0)
        }
        _ = c
        let items = [try item("f1", .following), try item("t", .thread), try item("d", .direct), try item("m", .mentions), try item("f2", .following)]
        XCTAssertEqual(InboxSelection().filtered(items).map(\.id), ["d", "m", "t", "f1", "f2"])
        XCTAssertEqual(InboxSelection(filter: .following).filtered(items).map(\.id), ["f1", "f2"])
        XCTAssertEqual(InboxSelection().active(items)?.id, "d")
    }

    @MainActor
    func testInboxPairsMentionsWithTheirExactThreadAndCountsEachPostOnce() throws {
        let channel = try channel("c")
        let root = post("root", text: "Please review @sam", time: 1)
        let reply = post("r1", text: "Another question for @sam", time: 2, root: root.id)
        let thread = InboxItem(channel: channel, kind: .thread, posts: [reply], root: root, omittedCount: 0)
        func mentions(_ posts: [MMPost]) -> InboxItem {
            InboxItem(channel: channel, kind: .mentions, posts: posts, root: nil, omittedCount: 0)
        }
        var snapshot = InboxSnapshot()
        snapshot.items = [mentions([root, reply]), thread]
        let inbox = InboxStore()
        inbox.restore(snapshot)
        let rows = InboxConversation.rows(for: InboxSelection().filtered(inbox.items))
        XCTAssertEqual(rows.map(\.id), [channel.id])
        XCTAssertEqual(rows.first?.relatedThread?.id, thread.id)
        XCTAssertEqual(inbox.conversationCount, 1)
        XCTAssertEqual(inbox.conversationCount(for: .mentions), 1)
        XCTAssertEqual(inbox.conversationCount(for: .thread), 1)
        XCTAssertEqual(inbox.totalUnread, 2)
        XCTAssertEqual(inbox.count(for: .mentions), 2)
        XCTAssertEqual(inbox.count(for: .thread), 1)
        XCTAssertEqual(InboxConversation.rows(for: InboxSelection(filter: .thread).filtered(inbox.items)).map(\.id), [thread.id])

        let unrelated = post("other", text: root.message, time: 3)
        XCTAssertEqual(InboxConversation.rows(for: [mentions([root, unrelated]), thread]).map(\.id), [channel.id, thread.id])
        snapshot.snoozed[channel.id] = .distantFuture
        inbox.restore(snapshot)
        XCTAssertEqual(InboxConversation.rows(for: inbox.items).map(\.id), [thread.id])
        XCTAssertEqual(inbox.totalUnread, 1)
    }
    #endif

    @MainActor
    private func favoriteStore(host: String, channels: [MMChannel]) async throws -> ChatStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let me = try user()
        let store = ChatStore()
        store.apply(WorkspaceSnapshot(user: me, channels: channels), client: client)
        InboxTransport.state.withLock { $0[host, default: .init()].favoriteIDs = [] }
        await store.inbox.refresh(client: client, user: me, channels: channels)
        XCTAssertNil(store.inbox.errorMessage)
        return store
    }

    @MainActor
    private func waitForFavorite(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < end else { throw TransferFailure("Timed out waiting for a favorite change") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    func testOptimisticStarAndEchoOnlyLoadOneChannel() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let room = try channel("following")
        let store = try await favoriteStore(host: host, channels: [room, channel("skim"), channel("direct", type: "D")])
        let before = store.inbox.memberships
        let gate = DispatchGroup()
        gate.enter()
        InboxTransport.state.withLock { $0[host]?.favoriteGate = gate }
        let write = Task { await store.changeFavorite(room, teams: ["team"], adding: true) }
        try await waitForFavorite { InboxTransport.state.withLock { $0[host]?.favoriteWrites.count == 1 } }
        XCTAssertEqual(store.visibleFavorites.teams(for: room.id), ["team"])
        XCTAssertTrue(store.inbox.favorites.teams(for: room.id).isEmpty, "Persisted snapshot waits for confirmation")
        XCTAssertTrue(store.inbox.skimChannels.contains(room))
        let echo = try decode(MMLiveEvent.self, ["event": "sidebar_category_updated",
            "data": ["updatedCategories": #"[{"type":"favorites","user_id":"self","team_id":"team","channel_ids":["following"]}]"#]])
        await store.receive(echo)
        try await waitForFavorite { store.inbox.items.contains { $0.id == room.id && $0.explanations == [.favorite] } }
        gate.leave()
        await write.value
        await store.receive(echo)
        XCTAssertFalse(store.inbox.skimChannels.contains(room))
        XCTAssertTrue(store.inbox.skimChannels.contains { $0.id == "skim" })
        XCTAssertTrue(store.inbox.items.contains { $0.id == "direct" })
        await store.changeFavorite(room, teams: ["team"], adding: false)
        XCTAssertTrue(store.inbox.skimChannels.contains(room))
        XCTAssertFalse(store.inbox.items.contains { $0.id == room.id })
        XCTAssertEqual(store.inbox.memberships, before)
        let state = try XCTUnwrap(InboxTransport.state.withLock { $0[host] })
        XCTAssertEqual(state.pages, 1)
        XCTAssertEqual(state.categoryReads, ["team", "team", "team"])
        XCTAssertEqual(state.unreadLoads.sorted(), ["direct", "following", "following"])
        XCTAssertTrue(state.actions.isEmpty)
    }

    @MainActor
    func testUnfavoriteDuringOlderRefreshPreservesMentionsAndThread() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let room = try channel("following")
        InboxTransport.state.withLock { $0[host, default: .init()].hasUndoFixture = true }
        let store = try await favoriteStore(host: host, channels: [room])
        let client = try XCTUnwrap(store.client)
        let me = try XCTUnwrap(store.user)
        await store.changeFavorite(room, teams: ["team"], adding: true)
        try await waitForFavorite { store.inbox.items.contains { $0.kind == .following } }
        let gate = DispatchGroup()
        gate.enter()
        InboxTransport.state.withLock { $0[host]?.followingGate = gate }
        let refresh = Task { await store.inbox.refresh(client: client, user: me, channels: [room]) }
        try await waitForFavorite { InboxTransport.state.withLock { $0[host]?.unreadLoads.count == 3 } }
        await store.changeFavorite(room, teams: ["team"], adding: false)
        XCTAssertEqual(store.inbox.items.first { $0.id == room.id }?.kind, .mentions)
        gate.leave()
        await refresh.value
        XCTAssertTrue(store.visibleFavorites.teams(for: room.id).isEmpty)
        XCTAssertEqual(store.inbox.items.first { $0.id == room.id }?.posts.map(\.id), ["p4000"])
        XCTAssertEqual(store.inbox.items.first { $0.kind == .thread }?.id, "thread-root")
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.pages }, 2, "The older refresh should not need a retry")
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.unreadLoads.count }, 3)
    }

    @MainActor
    func testFailedFavoriteRollsBackWithoutChangingInbox() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let room = try channel("skim")
        let store = try await favoriteStore(host: host, channels: [room])
        let gate = DispatchGroup()
        gate.enter()
        InboxTransport.state.withLock { $0[host]?.favoriteGate = gate; $0[host]?.failFavorite = true }
        let write = Task { await store.changeFavorite(room, teams: ["team"], adding: true) }
        try await waitForFavorite { store.visibleFavorites.teams(for: room.id) == ["team"] }
        gate.leave()
        await write.value
        XCTAssertNotNil(store.errorMessage)
        XCTAssertTrue(store.visibleFavorites.teams(for: room.id).isEmpty)
        XCTAssertTrue(store.inbox.skimChannels.contains(room))
        XCTAssertTrue(store.pendingFavorites.isEmpty)
        XCTAssertTrue(store.favoriteWrites.isEmpty)
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.pages }, 1)
    }

    @MainActor
    func testRapidFavoriteChangesSerializePerTeamAndKeepLatestIntent() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let dm = try channel("direct", type: "D")
        let other = try channel("group", type: "G")
        let store = try await favoriteStore(host: host, channels: [dm, other])
        let gate = DispatchGroup()
        gate.enter()
        InboxTransport.state.withLock { $0[host]?.favoriteGate = gate }
        let first = Task { await store.changeFavorite(dm, teams: ["team"], adding: true) }
        try await waitForFavorite { InboxTransport.state.withLock { $0[host]?.favoriteWrites.count == 1 } }
        let second = Task { await store.changeFavorite(other, teams: ["team"], adding: true) }
        try await waitForFavorite { store.visibleFavorites.teams(for: other.id) == ["team"] }
        let last = Task { await store.changeFavorite(dm, teams: ["team"], adding: false) }
        try await waitForFavorite { store.visibleFavorites.teams(for: dm.id).isEmpty }
        await store.changeFavorite(dm, teams: ["other"], adding: true)
        XCTAssertEqual(store.visibleFavorites.teams(for: dm.id), ["other"])
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.categoryReads }, ["team", "team", "other"])
        gate.leave()
        await first.value
        await second.value
        await last.value
        XCTAssertEqual(store.inbox.favorites.byTeam, ["team": ["group"], "other": ["direct"]])
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.favoriteWrites }, [["direct"], ["direct"], ["group", "direct"], ["group"]])
        XCTAssertTrue(store.pendingFavorites.isEmpty)
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testStarsAndInboxRulesAreIndependentOfNotifications() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let me = try decode(MMUser.self, ["id": host.filter(\.isLetter), "username": "sam"])
        defer {
            InboxTransport.state.withLock { $0[host] = nil }
            UserDefaults.standard.removeObject(forKey: "inbox.settings." + me.id)
        }
        let channel = try channel("following")
        let store = InboxStore()
        func load() async { await store.refresh(client: client, user: me, channels: [channel]) }
        await load()
        XCTAssertEqual(store.items.first?.explanations, [.favorite])
        let post = try XCTUnwrap(store.items.first?.posts.first)
        let before = store.memberships[channel.id]
        await store.setRule(.off, for: channel)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(store.shouldNotify(post, in: channel, user: me))
        XCTAssertEqual(store.memberships[channel.id], before)
        XCTAssertEqual(store.favorites.teams(for: channel.id), ["team"])
        let restored = InboxStore()
        restored.restore(store.snapshot)
        XCTAssertEqual(restored.rule(for: channel), .off)

        await store.setRule(.automatic, for: channel)
        XCTAssertEqual(store.items.first?.unreadCount, 2)
        InboxTransport.state.withLock { $0[host, default: .init()].favoriteIDs = [] }
        store.invalidateFavorites()
        await load()
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertGreaterThan(store.unread(in: channel), 0)
        XCTAssertEqual(store.memberships[channel.id]?.lastViewedAt, before?.lastViewedAt)
        await store.setRule(.all, for: channel)
        XCTAssertEqual(store.items.first?.explanations, [.override(.all)])
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.actions }, [])
    }

    @MainActor
    func testOldFollowChoicesMigrateOnceAndMuteDoesNotOptOutOfInbox() async throws {
        let account = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: "inbox.settings." + account) }
        let old = try InboxSnapshot(userID: account, memberships: [
            "all": membership("all", level: .everything), "silent": membership("silent", level: .muted),
            "quiet": membership("quiet", level: .quiet)], hasLoadedMemberships: true)
        let store = InboxStore()
        store.restore(old)
        XCTAssertEqual(store.settings.rules, ["all": .all, "quiet": .directMentions])
        await store.setRule(.automatic, for: try channel("all"))
        store.restore(old)
        XCTAssertEqual(store.settings.rules, ["quiet": .directMentions])
        store.reset()
        XCTAssertNil(store.settings.rules)
    }

    @MainActor
    func testMutedFavoriteIncludesMessagesAndExplainsMatchesWithoutBanners() throws {
        let me = try user()
        let room = try channel("c")
        let member = try membership(room.id, level: .muted)
        let posts = [post("ordinary", text: "Running", time: 3), post("important", text: "@sam Orion @here", time: 4)]
        let item = try XCTUnwrap(InboxStore.channelItem(channel: room, member: member, posts: posts, user: me,
                                                        keys: "Orion", rule: .automatic, favorite: true, followedThreadIDs: []))
        XCTAssertEqual(item.explanations, [.favorite, .mention, .keyword("Orion"), .broadcast("@here")])
        XCTAssertEqual(item.posts, posts)
        let store = InboxStore()
        store.restore(InboxSnapshot(userID: me.id, memberships: [room.id: member], items: [item],
                                    favorites: FavoriteDirectory(byTeam: ["team": [room.id]])))
        XCTAssertFalse(store.shouldNotify(posts[1], in: room, user: me))
        XCTAssertEqual(store.conversationCount, 1)
        XCTAssertEqual(store.totalUnread, 2)
    }

    func testSidebarCacheFollowsDirectoryFavoritesTeamAndOrdering() throws {
        let cache = SidebarRowsCache()
        var channels = try [channel("a"), channel("b"), channel("dm", type: "D")]
        var favorites = FavoriteDirectory()
        var preferences = SidebarPreferences()
        func rows(_ team: String? = nil) -> SidebarRows {
            cache.rows(channels: channels, favorites: favorites, team: team, preferences: preferences)
        }

        XCTAssertEqual(rows().channels.map(\.id), ["a", "b"])
        XCTAssertEqual(rows().direct.map(\.id), ["dm"])
        channels[0].displayName = "z"
        XCTAssertEqual(rows().channels.map(\.id), ["b", "a"])
        preferences.sorting[.channels] = .manual
        preferences.positions[.channels] = ["a", "b"]
        XCTAssertEqual(rows().channels.map(\.id), ["a", "b"])
        favorites.byTeam["team"] = ["a", "dm"]
        XCTAssertEqual(rows().channels.map(\.id), ["b"])
        XCTAssertEqual(rows().favorites.map(\.id), ["dm", "a"])
        XCTAssertTrue(rows("other").channels.isEmpty)
        XCTAssertEqual(rows("other").direct.map(\.id), ["dm"])
    }

    func testSidebarUnionAndManualOrderingKeepHiddenRowsInPlace() throws {
        let dm = try channel("dm", type: "D")
        let group = try channel("group", type: "G")
        let channels = try [channel("a"), channel("b"), channel("c"), dm, group]
        var stars = FavoriteDirectory(byTeam: ["team": ["dm", "a", "b", "c"], "other": ["dm", "group"]])
        var preferences = SidebarPreferences()
        func rows(_ team: String?) -> SidebarRows {
            SidebarRows(channels: channels, favorites: stars, team: team, preferences: preferences)
        }
        XCTAssertEqual(rows(nil).favorites.map(\.id), ["a", "b", "c", "dm", "group"])
        XCTAssertTrue(rows(nil).direct.isEmpty)
        XCTAssertTrue(rows(nil).channels.isEmpty)
        XCTAssertEqual(rows("team").direct.map(\.id), ["group"])
        stars.byTeam["team"]?.remove("dm")
        XCTAssertEqual(stars.teams(for: "dm"), ["other"])
        XCTAssertTrue(rows(nil).favorites.contains(dm))
        XCTAssertTrue(rows("team").direct.contains(dm))
        preferences.move(.favorites, visible: ["a", "c"], all: rows(nil).favorites.map(\.id), from: [1], to: 0)
        XCTAssertEqual(rows(nil).favorites.map(\.id), ["c", "b", "a", "dm", "group"])
        XCTAssertEqual(rows("team").favorites.map(\.id), ["c", "b", "a"])
        XCTAssertEqual(try JSONDecoder().decode(SidebarPreferences.self, from: JSONEncoder().encode(preferences)), preferences)
    }

    func testChannelFilterKeepsExactMentionsAndThreadOwnership() throws {
        let posts = [post("plain", text: "Unrelated", time: 7), post("old", text: "@sam", time: 2),
                     post("keyword", text: "Detector Orion is live.", time: 3),
                     post("similar", text: "Not @sam.smith or @samuel", time: 5),
                     post("direct", text: "Hi @Sam.", time: 4, root: "unfollowed"),
                     post("broadcast", text: "@here", time: 8), post("mine", text: "@sam", time: 9, author: "self"),
                     post("thread", text: "@sam please review", time: 6, root: "followed")]
        func item(_ level: InboxRule, _ type: String = "O") throws -> InboxItem? {
            try InboxStore.channelItem(channel: channel("c", type: type), member: membership("c", level: .mentions),
                                       posts: posts, user: user(), keys: "Orion", rule: level, followedThreadIDs: ["followed"])
        }
        let mentions = try XCTUnwrap(item(.mentions))
        XCTAssertEqual(mentions.posts.map(\.id), ["keyword", "direct", "broadcast"])
        XCTAssertEqual(mentions.omittedCount, 2)
        XCTAssertEqual(try item(.directMentions)?.posts.map(\.id), ["direct", "thread"])
        XCTAssertNil(try item(.off))
        XCTAssertEqual(try item(.all)?.posts.map(\.id), ["keyword", "direct", "similar", "plain", "broadcast"])
        for type in ["D", "G"] {
            XCTAssertEqual(try item(.off, type)?.kind, .direct)
            XCTAssertEqual(try item(.off, type)?.posts.count, 5)
        }
    }

    @MainActor func testInboxExcludesMembershipChangesFromLiveAndCachedCards() throws {
        let join = try decode(MMPost.self, ["id": "join", "channel_id": "c", "user_id": "peer",
            "type": "system_join_channel", "message": "@sam joined.", "create_at": 3000])
        let mention = post("mention", text: "@sam hello", time: 4)
        let plain = post("plain", text: "Lee joined.", time: 5)
        func item(_ level: InboxRule, _ posts: [MMPost]) throws -> InboxItem? {
            try InboxStore.channelItem(channel: channel("c"), member: membership("c", level: .mentions),
                                       posts: posts, user: user(), keys: "", rule: level, followedThreadIDs: [])
        }
        for level in InboxRule.allCases {
            XCTAssertNil(try item(level, [join]))
        }
        let card = try XCTUnwrap(item(.mentions, [plain, mention, join]))
        XCTAssertEqual(card.transcript().map(\.id), ["mention"])
        XCTAssertEqual(card.unreadCount, 1)
        XCTAssertEqual(card.omittedCount, 1)
        XCTAssertEqual(card.openRoute, .message(channelID: "c", postID: "mention"))
        XCTAssertEqual(try item(.directMentions, [join, mention])?.transcript(), [mention])
        XCTAssertEqual(try item(.all, [join, plain])?.transcript(), [plain])
        XCTAssertEqual(card.firstUnreadPostID, "join", "Undo preserves the server read boundary")

        var cached = InboxSnapshot()
        cached.items = [InboxItem(channel: try channel("c"), kind: .following, posts: [join], root: nil, omittedCount: 0)]
        let store = InboxStore()
        store.restore(cached)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(store.totalUnread, 0)
    }

    func testThreadUsesItsOwnReadBoundaryAndExcludesAuthor() throws {
        let thread = try decode(MMFollowedThread.self, ["id": "root", "last_viewed_at": 3000, "last_reply_at": 8000,
            "unread_replies": 1, "post": ["id": "root", "channel_id": "c", "user_id": "peer", "create_at": 1000, "message": "Root"]])
        let posts = [thread.post, post("old", text: "", time: 3, root: "root"), post("other", text: "", time: 7, root: "else"),
                     post("mine", text: "", time: 8, root: "root", author: "self"), post("reply", text: "", time: 4, root: "root")]
        let item = try XCTUnwrap(InboxStore.threadItem(channel: channel("c"), thread: thread, posts: posts, userID: "self"))
        XCTAssertEqual(item.posts.map(\.id), ["reply"])
        XCTAssertEqual(item.id, "thread-root")
        XCTAssertEqual(item.title, "Root")
        XCTAssertEqual(item.openRoute, .thread(channelID: "c", rootID: "root"))
    }

    @MainActor
    func testChannelUnreadRequestKeepsTheOpeningBoundaryAndPreviewTarget() throws {
        let room = try channel("c")
        let store = ChatStore()
        let client = try MattermostClient(server: URL(string: "https://fixture.invalid")!, token: "fixture")
        var state = InboxSnapshot()
        state.userID = "self"
        state.memberships["c"] = try membership("c", level: .mentions)
        state.threads["root"] = try decode(MMFollowedThread.self, ["id": "root", "last_viewed_at": 2000,
            "last_reply_at": 7000, "unread_replies": 3,
            "post": ["id": "root", "channel_id": "c", "user_id": "peer", "create_at": 1000, "message": "Root"]])
        let first = post("first", text: "Reply to open", time: 3, root: "root")
        let channelPost = post("channel", text: "Unread channel message", time: 4)
        store.apply(WorkspaceSnapshot(user: try user(), channels: [room], history: ["c": [first, channelPost]], inbox: state), client: client)
        let request = ChannelUnreadRequest(store: store, channel: room)
        let cache = ChannelTimelineCache()
        XCTAssertEqual(cache.unreadRows(request: request, posts: []).messages, [channelPost])
        let rows = cache.unreadRows(request: request, posts: [
            first, post("second", text: "Second reply", time: 7, root: "root"),
            post("later-reply", text: "After the captured thread membership", time: 8, root: "root"),
            post("mine", text: "My own", time: 9, author: "self"),
            post("already-here", text: "On server ahead of stale channel directory", time: 10),
            post("later", text: "Sent after opening", time: Int(request.upperBound.timeIntervalSince1970) + 2)])
        XCTAssertEqual(rows.messages.map(\.id), ["channel", "already-here"])
        let thread = try XCTUnwrap(rows.threads.first)
        XCTAssertEqual(thread.firstKnownUnreadReply, first)
        XCTAssertEqual(thread.unreadReplyIDs, ["first", "second"])
        XCTAssertNil(thread.firstUnreadReplyID)
    }

    @MainActor
    func testChannelUnreadLookupResolvesMissingReplyAndRechecksStaleMembershipWithoutSendingAReceipt() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let host = UUID().uuidString.lowercased() + ".invalid"
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let room = try channel("c")
        let store = ChatStore()
        var state = InboxSnapshot()
        state.userID = "self"
        let stale = try membership("c", level: .mentions)
        state.memberships["c"] = stale
        let followed = try decode(MMFollowedThread.self, ["id": "discover", "last_viewed_at": 2000,
            "last_reply_at": 7000, "unread_replies": 1,
            "post": ["id": "discover", "channel_id": "c", "user_id": "peer", "create_at": 1000, "message": "Root"]])
        state.threads[followed.id] = followed
        store.apply(WorkspaceSnapshot(user: try user(), channels: [room], inbox: state), client: client)
        let request = ChannelUnreadRequest(store: store, channel: room)
        XCTAssertNil(request.cachedRows.threads.first?.firstKnownUnreadReply)
        let rows = try await request.resolve(in: store, previewing: followed.id)
        XCTAssertEqual(rows.threads.first?.firstKnownUnreadReply?.message, "The missing reply")
        XCTAssertEqual(rows.threads.first?.unreadReplyIDs, ["discovered-reply"])
        XCTAssertEqual(rows.unlocatedCount, 0)
        XCTAssertEqual(store.inbox.unread(in: room), 0)
        XCTAssertEqual(store.inbox.unreadThreadReplies(in: room), 1)
        XCTAssertEqual(store.inbox.snapshot.threads[followed.id], followed)

        state.keptUnread = ["c"]
        store.inbox.restore(state)
        _ = try await ChannelUnreadRequest(store: store, channel: room).resolve(in: store)
        XCTAssertEqual(store.inbox.snapshot.memberships["c"], stale)
        XCTAssertTrue(store.inbox.snapshot.keptUnread?.contains("c") == true)
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.actions ?? [] }, [])
    }

    @MainActor
    func testUnreadLookupFindsMessagesBehindAnOlderServerMarker() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let host = UUID().uuidString.lowercased() + ".invalid"
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        InboxTransport.state.withLock { $0[host, default: .init()].earlierActivityMarker = true }
        let room = try channel("c")
        let store = ChatStore()
        var state = InboxSnapshot()
        state.userID = "self"
        var member = try membership("c", level: .mentions)
        member.lastViewedAt = Date(timeIntervalSince1970: 5)
        state.memberships["c"] = member
        store.apply(WorkspaceSnapshot(user: try user(), channels: [room], inbox: state), client: client)
        let rows = try await ChannelUnreadRequest(store: store, channel: room).resolve(in: store)
        XCTAssertEqual(rows.messages.map(\.id), ["p3000", "p4000"])
        XCTAssertEqual(rows.unlocatedCount, 0)
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.actions ?? [] }, [])
    }

    @MainActor
    func testSidebarCountsRepliesOnceAndSeparatesMentions() throws {
        let store = InboxStore()
        let dm = try channel("c", type: "D")
        var state = InboxSnapshot()
        state.userID = "self"
        state.hasLoadedMemberships = true
        let thread = try decode(MMFollowedThread.self, ["id": "root", "last_viewed_at": 2000,
            "last_reply_at": 7000, "unread_replies": 2, "unread_mentions": 1,
            "post": ["id": "root", "channel_id": "c", "user_id": "peer", "create_at": 1000, "message": "Root"]])
        state.threads[thread.id] = thread
        let replies = [post("a", text: "Hi", time: 3, root: thread.id), post("b", text: "@sam", time: 7, root: thread.id)]
        state.items = [InboxItem(channel: dm, kind: .thread, posts: replies, root: thread.post, omittedCount: 0)]
        store.restore(state)
        let activity = SidebarChannelActivity(channel: dm, inbox: store)
        XCTAssertEqual(activity.messages, 2)
        XCTAssertEqual(activity.countBadge, .reply)
        XCTAssertFalse(activity.showsMentionBadge)

        state.items.append(InboxItem(channel: dm, kind: .direct, posts: [post("c", text: "New", time: 8), replies[0]],
                                     root: nil, omittedCount: 0))
        store.restore(state)
        let mixed = SidebarChannelActivity(channel: dm, inbox: store)
        XCTAssertEqual(mixed.messages, 3)
        XCTAssertEqual(mixed.countBadge, .message)

        let room = try channel("c")
        state.items = []
        state.hasLoadedMemberships = false
        state.memberships["c"] = try membership("c", level: .mentions)
        store.restore(state)
        let collapsed = SidebarChannelActivity(channel: room, inbox: store)
        XCTAssertEqual(collapsed.messages, 10)
        XCTAssertEqual(collapsed.mentions, 2)
        XCTAssertEqual(collapsed.countBadge, .message)
        state.collapsed = false
        store.restore(state)
        XCTAssertEqual(SidebarChannelActivity(channel: room, inbox: store).messages, 10)
    }

    @MainActor
    func testChannelUnreadThreadsUseTheirOwnCursorsAndActualChannelReplies() throws {
        let room = try channel("c")
        let elsewhere = try channel("other")
        var snapshot = InboxSnapshot()
        snapshot.userID = "self"
        var member = try membership("c", level: .mentions)
        member.lastViewedAt = Date(timeIntervalSince1970: 8)
        snapshot.memberships["c"] = member
        var followed = try decode(MMFollowedThread.self, ["id": "followed", "last_viewed_at": 2000,
            "last_reply_at": 7000, "unread_replies": 2,
            "post": ["id": "followed", "channel_id": "c", "user_id": "peer", "create_at": 1000, "message": "Root"]])
        snapshot.threads[followed.id] = followed
        snapshot.threads["elsewhere"] = try decode(MMFollowedThread.self, ["id": "elsewhere", "last_viewed_at": 0,
            "last_reply_at": 9000, "unread_replies": 3,
            "post": ["id": "elsewhere", "channel_id": elsewhere.id, "user_id": "peer", "create_at": 1000, "message": "Other"]])
        let first = post("first", text: "Answer", time: 3, root: followed.id)
        let orphan = post("orphan", text: "Missing root", time: 9, root: "old-root")
        let mine = post("mine", text: "Own reply", time: 9, root: "own-root", author: "self")
        let posts = [first, orphan, mine, first]
        let threads = snapshot.channelThreadActivity(in: room, posts: posts)
        XCTAssertEqual(threads.map(\.id), [followed.id], "Root-only counters cannot establish that an unfollowed thread is unread")
        XCTAssertEqual(threads.first?.unreadCount, 2, "The channel cursor is later than these independently unread replies")
        XCTAssertNil(threads.first?.firstUnreadReplyID, "An incomplete window must defer positioning to the thread's unread cursor")
        let second = post("second", text: "Later answer", time: 7, root: followed.id)
        XCTAssertEqual(snapshot.channelThreadActivity(in: room, posts: posts + [second]).first?.firstUnreadReplyID, first.id)
        let neverViewed = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(UnreadMessagesDivider.firstUnread(in: [followed.post, first, second], after: neverViewed, excluding: followed.id)?.id, first.id)
        XCTAssertNil(UnreadMessagesDivider.firstUnread(in: [followed.post, first, second], after: neverViewed))
        XCTAssertEqual(threads.first?.root, followed.post)
        let store = InboxStore()
        store.restore(snapshot)
        XCTAssertEqual(store.unreadThreadReplies(in: room), 2)
        XCTAssertEqual(store.unreadThreadReplies(in: elsewhere), 3)

        snapshot.collapsed = false
        let legacy = snapshot.channelThreadActivity(in: room, posts: posts)
        XCTAssertEqual(legacy.map(\.id), ["old-root", followed.id])
        XCTAssertEqual(legacy.first?.latestReply, orphan)
        XCTAssertNil(legacy.first?.root)
        snapshot.localThreadReads = [room.id: ["old-root": orphan.createdAt]]
        XCTAssertEqual(snapshot.channelThreadActivity(in: room, posts: posts).map(\.id), [followed.id])
        followed.unreadReplies = 0
        snapshot.threads[followed.id] = followed
        store.restore(snapshot)
        XCTAssertEqual(store.unreadThreadReplies(in: room), 0)
        snapshot.keptUnread = ["thread-followed"]
        store.restore(snapshot)
        XCTAssertEqual(store.unreadThreadReplies(in: room), 1)
        XCTAssertEqual(store.snapshot.channelThreadActivity(in: room).first?.unreadCount, 1)
        XCTAssertEqual(store.threadReadDate(followed.id, in: room.id), followed.lastViewedAt)
    }

    @MainActor
    func testUnauthorizedThreadRequestDiscardsPartialRefreshAndAllowsRetry() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let store = InboxStore()
        let me = try user(), room = try channel("following")
        InboxTransport.state.withLock { $0[host, default: .init()].unauthorizedThreads = true }
        await store.refresh(client: client, user: me, channels: [room])
        XCTAssertNotNil(store.errorMessage)
        XCTAssertFalse(store.snapshot.hasLoadedMemberships)
        XCTAssertTrue(store.snapshot.memberships.isEmpty)

        InboxTransport.state.withLock { $0[host]?.unauthorizedThreads = false }
        await store.refresh(client: client, user: me, channels: [room])
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.snapshot.hasLoadedMemberships)
        XCTAssertNotNil(store.snapshot.memberships[room.id])
    }

    @MainActor
    func testWarmRefreshReconcilesCachedThreadsAndFavoritesAcrossTeams() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let channels = try (0..<8).map { i in
            try decode(MMChannel.self, ["id": "c\(i)", "name": "c\(i)", "display_name": "Room", "type": "O",
                                        "team_id": "t\(i)", "last_post_at": 9000, "total_msg_count": 14])
        }
        var snapshot = InboxSnapshot(userID: "self")
        for i in 0..<4096 {
            let id = "root\(i)"
            let room = channels[i % channels.count]
            snapshot.threads[id] = try decode(MMFollowedThread.self, ["id": id, "last_viewed_at": 2000,
                "last_reply_at": 7000, "unread_replies": 1,
                "post": ["id": id, "channel_id": room.id, "user_id": "peer", "create_at": 1000, "message": "Root"]])
            snapshot.threadTeams[id] = room.teamID
        }
        let store = InboxStore()
        store.restore(snapshot)
        await store.refresh(client: client, user: try user(), channels: channels)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.snapshot.threads.count, snapshot.threads.count)
        XCTAssertTrue(store.snapshot.threads.values.allSatisfy { $0.unreadReplies == 0 })
        XCTAssertEqual(store.favorites.byTeam["team"], ["following"])
        XCTAssertTrue(Set(channels.map(\.teamID)).isSubset(of: store.favorites.byTeam.keys))
    }

    @MainActor
    func testAlreadyReadFollowedThreadAndOwnReplyDoNotKeepChannelBold() throws {
        let room = try channel("c")
        let followed = try decode(MMFollowedThread.self, ["id": "root", "last_viewed_at": 2000,
            "last_reply_at": 7000, "unread_replies": 0,
            "post": ["id": "root", "channel_id": "c", "user_id": "peer", "create_at": 1000, "message": "Root"]])
        var snapshot = InboxSnapshot()
        snapshot.collapsed = false
        snapshot.userID = "self"
        snapshot.memberships[room.id] = try membership(room.id, level: .mentions)
        snapshot.threads[followed.id] = followed
        let read = post("reply", text: "Seen on another device", time: 7, root: followed.id)
        let newer = post("newer", text: "Read locally", time: 8, root: followed.id)
        let mine = post("mine", text: "Own reply", time: 9, root: "another", author: "self")
        let store = InboxStore()
        store.restore(snapshot)
        func candidate(_ posts: [MMPost]) -> String? {
            store.latestReadPost(in: room, posts: posts, hasOlder: false, fetchedLatestID: posts.last?.id)?.id
        }
        XCTAssertEqual(candidate([followed.post, read, mine]), mine.id)
        XCTAssertNil(candidate([followed.post, read, newer, mine]), "A new reply after the server-confirmed interval may be unread")
        store.rememberThreadRead(followed.id, in: room.id, through: newer.createdAt)
        XCTAssertEqual(candidate([followed.post, read, newer, mine]), mine.id)
        snapshot.localThreadReads = store.snapshot.localThreadReads
        snapshot.threads[followed.id]?.unreadReplies = 1
        store.restore(snapshot)
        XCTAssertNil(candidate([followed.post, read, newer, mine]), "A server unread cursor takes precedence over a previous local view")
        snapshot.threads[followed.id]?.unreadReplies = 0
        snapshot.keptUnread = ["thread-" + followed.id]
        store.restore(snapshot)
        XCTAssertNil(candidate([followed.post, read, mine]), "Keeping the thread unread protects its channel receipt")
    }

    @MainActor
    func testMarkUnreadThreadsLeavesChannelMessagesUnread() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        InboxTransport.state.withLock { $0[host, default: .init()].hasUndoFixture = true }
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let store = InboxStore()
        let room = try channel("following")
        await store.refresh(client: client, user: try user(), channels: [room])
        let member = try XCTUnwrap(store.memberships[room.id])
        let mention = try XCTUnwrap(store.items.first { $0.kind == .mentions })
        var snapshot = store.snapshot
        snapshot.collapsed = false
        store.restore(snapshot)
        let reply = MMPost(pendingID: "local", channelID: room.id, userID: "peer", message: "Reply",
                           rootID: "unfollowed", createdAt: Date(timeIntervalSince1970: 6))
        let threads = store.snapshot.channelThreadActivity(in: room, posts: [reply])
        XCTAssertEqual(threads.map(\.id), ["unfollowed", "root"])
        try await store.markThreadsRead(threads, in: room)
        XCTAssertTrue(store.snapshot.channelThreadActivity(in: room, posts: [reply]).isEmpty)
        XCTAssertEqual(store.snapshot.threads["root"]?.lastViewedAt, Date(timeIntervalSince1970: 5))
        XCTAssertEqual(store.memberships[room.id], member)
        XCTAssertTrue(store.items.contains { $0.id == mention.id })
    }

    @MainActor
    func testUndoRestoresOriginalChannelAndThreadBoundaries() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        InboxTransport.state.withLock { $0[host, default: .init()].hasUndoFixture = true }
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let store = InboxStore()
        let me = try user()
        await store.refresh(client: client, user: me, channels: [try channel("following")])

        let mention = try XCTUnwrap(store.items.first { $0.kind == .mentions })
        XCTAssertEqual(mention.openRoute, .message(channelID: "following", postID: "p4000"))
        XCTAssertEqual(mention.firstUnreadPostID, "p3000")
        await store.markPast(mention)
        XCTAssertFalse(store.items.contains { $0.id == mention.id })
        XCTAssertEqual(store.lastReadItem?.id, mention.id)
        InboxTransport.state.withLock { $0[host, default: .init()].failUnread = true }
        let failed = await store.undoLastRead()
        XCTAssertNil(failed)
        XCTAssertEqual(store.lastReadItem?.id, mention.id, "Retry should still be available")
        InboxTransport.state.withLock { $0[host, default: .init()].failUnread = false }
        let restored = await store.undoLastRead()
        XCTAssertEqual(restored?.id, mention.id)
        XCTAssertNil(store.lastReadItem)
        XCTAssertTrue(store.items.contains { $0.id == mention.id })
        XCTAssertFalse(store.snapshot.keptUnread?.contains(mention.id) == true, "Undo should preserve the previous scroll-to-read behavior")

        let thread = try XCTUnwrap(store.items.first { $0.kind == .thread })
        await store.keepUnread(thread)
        await store.markRead(thread)
        XCTAssertEqual(store.lastReadItem?.id, thread.id)
        XCTAssertEqual(store.readBannerItem?.id, thread.id)
        try await Task.sleep(for: .milliseconds(5200))
        XCTAssertNil(store.readBannerItem)
        XCTAssertEqual(store.lastReadItem?.id, thread.id)
        let restoredThread = await store.undoLastRead()
        XCTAssertEqual(restoredThread?.id, thread.id)
        XCTAssertTrue(store.snapshot.keptUnread?.contains(thread.id) == true)
        XCTAssertTrue(store.items.contains { $0.id == thread.id })
        let requests = InboxTransport.state.withLock { $0[host]?.unreadPaths ?? [] }
        XCTAssertEqual(requests.map { $0.components(separatedBy: "/api/v4/").last! },
                       ["users/self/posts/p3000/set_unread", "users/self/posts/p3000/set_unread",
                        "users/self/teams/team/threads/root/set_unread/reply", "users/self/teams/team/threads/root/set_unread/reply"])
        await store.markRead(mention)
        store.didMarkRead(in: WorkspaceReadScope(team: WorkspaceTeam(id: "elsewhere", name: "Elsewhere")), started: .now)
        XCTAssertNotNil(store.lastReadItem)
        store.didMarkRead(in: WorkspaceReadScope(channels: [], team: nil), started: .now)
        XCTAssertNotNil(store.lastReadItem)
        store.didMarkRead(in: WorkspaceReadScope(channels: [mention.channel], team: nil), started: .now)
        XCTAssertNil(store.lastReadItem)
    }

    #if os(macOS)
    func testQuickLookAlwaysUsesTheFocusedConversation() {
        let a = MMFile(id: "a", name: "a.pdf", size: 10, mimeType: "application/pdf", fileExtension: "pdf")
        let b = MMFile(id: "b", name: "b.pdf", size: 20, mimeType: "application/pdf", fileExtension: "pdf")
        XCTAssertEqual(InboxSelection.previewFile(in: [a, b], hovered: "previous", selected: "b")?.id, "b")
        XCTAssertEqual(InboxSelection.previewFile(in: [a, b], hovered: "a", selected: "b")?.id, "a")
        XCTAssertEqual(InboxSelection.previewFile(in: [a, b], hovered: nil, selected: "previous")?.id, "a")
        XCTAssertNil(InboxSelection.previewFile(in: [], hovered: "a", selected: "b"))
    }
    #endif

    @MainActor
    func testManualUnreadUsesMessageThreadAndExistingChannelBoundaries() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        InboxTransport.state.withLock { $0[host, default: .init()].hasUndoFixture = true }
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let store = InboxStore()
        let following = try channel("following")
        let skim = try channel("skim")
        await store.refresh(client: client, user: try user(), channels: [following, skim])

        let mention = try XCTUnwrap(store.items.first { $0.id == following.id }?.posts.last)
        let reply = try XCTUnwrap(store.items.first { $0.kind == .thread }?.posts.last)
        let openVisit = InboxReadVisit()
        try await store.markUnread(in: following, from: mention)
        try await store.markUnread(in: following, from: reply)
        try await store.markUnread(in: following)
        try await store.markUnread(in: skim)
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.unreadPaths }, [
            "/api/v4/users/self/posts/p4000/set_unread", "/api/v4/users/self/teams/team/threads/root/set_unread/reply",
            "/api/v4/users/self/posts/p3000/set_unread", "/api/v4/users/self/posts/p3000/set_unread"
        ])
        XCTAssertTrue(store.snapshot.keptUnread?.contains(skim.id) == true)
        await store.viewedLatest(channel: skim, through: .now, visit: openVisit)
        await store.viewedThread(reply.rootID, in: following, through: reply.createdAt, visit: openVisit)
        XCTAssertTrue(store.snapshot.keptUnread?.contains("thread-" + reply.rootID) == true)
        XCTAssertFalse(InboxTransport.state.withLock { $0[host]?.actions.contains("view") == true })
        let reopened = InboxReadVisit()
        await store.viewedLatest(channel: skim, through: .now, visit: reopened)
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.actions.filter { $0 == "view" }.count }, 1)
        XCTAssertFalse(store.snapshot.keptUnread?.contains(skim.id) == true)
        await store.viewedThread(reply.rootID, in: following, through: reply.createdAt, visit: reopened)
        XCTAssertFalse(store.snapshot.keptUnread?.contains("thread-" + reply.rootID) == true)
        XCTAssertEqual(store.snapshot.threads[reply.rootID]?.unreadReplies, 0)
        XCTAssertTrue(store.snapshot.keptUnread?.contains(following.id) == true)
    }

    @MainActor
    func testReadingAMarkedUnfollowedReplyPreservesUnseenChannelMessages() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let store = InboxStore()
        let room = try channel("skim")
        await store.refresh(client: client, user: try user(), channels: [room])
        let reply = MMPost(pendingID: "orphanreply", channelID: room.id, userID: "peer", message: "Update",
                           rootID: "oldroot", createdAt: Date(timeIntervalSince1970: 5))
        let active = InboxReadVisit()
        try await store.markUnread(in: room, from: reply)
        await store.viewedThread(reply.rootID, in: room, through: reply.createdAt, visit: active)
        XCTAssertTrue(store.snapshot.keptUnread?.contains(room.id) == true)
        XCTAssertLessThan(try XCTUnwrap(store.threadReadDate(reply.rootID, in: room.id)), reply.createdAt)
        let nextVisit = InboxReadVisit()
        InboxTransport.state.withLock { $0[host, default: .init()].unseenRoot = true }
        await store.viewedThread(reply.rootID, in: room, through: reply.createdAt, visit: nextVisit)
        XCTAssertEqual(store.threadReadDate(reply.rootID, in: room.id), reply.createdAt)
        XCTAssertTrue(store.snapshot.keptUnread?.contains(room.id) == true)
        InboxTransport.state.withLock { $0[host, default: .init()].unseenRoot = false }
        await store.viewedThread(reply.rootID, in: room, through: reply.createdAt, visit: nextVisit)
        XCTAssertFalse(store.snapshot.keptUnread?.contains(room.id) == true)
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.actions.filter { $0 == "view" }.count }, 1)
    }

    @MainActor
    func testExplicitChannelReadWaitsForAnInFlightUnreadMutationAndReturnsItsOwnResult() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let store = InboxStore()
        let channel = try channel("following")
        await store.refresh(client: client, user: try user(), channels: [channel])
        let item = try XCTUnwrap(store.items.first)
        let post = try XCTUnwrap(item.posts.first)
        InboxTransport.state.withLock { $0[host, default: .init()].failUnread = true }
        await store.keepUnread(item)
        XCTAssertNotNil(store.errorMessage)

        let gate = DispatchGroup()
        gate.enter()
        InboxTransport.state.withLock {
            $0[host, default: .init()].failUnread = false
            $0[host]?.followingGate = gate
        }
        let markUnread = Task { try await store.markUnread(in: channel, from: post) }
        for _ in 0..<200 {
            if store.snapshot.keptUnread?.contains(channel.id) == true { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(store.snapshot.keptUnread?.contains(channel.id) == true)
        let markRead = Task { await store.markRead(channel: channel, through: channel.lastPostAt) }
        await Task.yield()
        gate.leave()
        try await markUnread.value
        try await markRead.value.get()
        XCTAssertFalse(store.snapshot.keptUnread?.contains(channel.id) == true)
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.actions.filter { $0 == "view" }.count }, 1)
    }

    @MainActor
    func testQuietChannelClearsAfterReadingItsRootAndReplies() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let store = InboxStore()
        let me = try user()
        func room(last: Int, root: Int? = nil) throws -> MMChannel {
            var fields: [String: Any] = ["id": "skim", "type": "O", "team_id": "team", "name": "skim",
                                         "display_name": "Skim", "total_msg_count": 14, "last_post_at": last]
            if let root { fields["last_root_post_at"] = root }
            return try decode(MMChannel.self, fields)
        }
        let roomWithReplies = try room(last: 9_000)
        await store.refresh(client: client, user: me, channels: [roomWithReplies])
        XCTAssertEqual(store.skimChannels.map(\.id), ["skim"])
        let root = MMPost(pendingID: "root", channelID: "skim", userID: "peer", message: "Read root",
                          rootID: nil, createdAt: Date(timeIntervalSince1970: 1))
        func reply(_ id: String, in thread: String, at time: Double) -> MMPost {
            MMPost(pendingID: id, channelID: "skim", userID: "peer", message: "Reply",
                   rootID: thread, createdAt: Date(timeIntervalSince1970: time))
        }
        let first = reply("a", in: "older-root", at: 4), last = reply("b", in: root.id, at: 9)
        let posts = [root, first, last]
        func candidate(_ page: [MMPost], channel: MMChannel, fetched latestID: String) -> MMPost? {
            store.latestReadPost(in: channel, posts: page, hasOlder: true, fetchedLatestID: latestID)
        }
        XCTAssertNil(candidate(posts, channel: roomWithReplies, fetched: last.id), "Two replies are still unread")
        store.rememberThreadRead(root.id, in: "skim", through: last.createdAt)
        XCTAssertNil(candidate(posts, channel: roomWithReplies, fetched: last.id), "Another thread is still unread")
        store.rememberThreadRead("older-root", in: "skim", through: first.createdAt)
        XCTAssertNil(candidate([last], channel: roomWithReplies, fetched: last.id),
                     "A partial page cannot account for all activity since the channel cursor")
        XCTAssertNil(candidate(posts, channel: roomWithReplies, fetched: first.id),
                     "A live reply after reconnect can leave a gap until the latest page is fetched")
        let seenReply = reply("earlier", in: "older-root", at: 2)
        let replyOnlyPage = [seenReply, first, last]
        XCTAssertEqual(candidate(replyOnlyPage, channel: roomWithReplies, fetched: last.id)?.id, last.id,
                       "The root can have scrolled off the page if it is older than the covered read cursor")
        XCTAssertNil(candidate(replyOnlyPage, channel: try room(last: 9_000, root: 6_000), fetched: last.id),
                     "A newer root missing from the page is still unread")
        XCTAssertTrue(InboxTransport.state.withLock { $0[host]?.actions.isEmpty ?? true },
                      "Viewing threads alone leaves the channel cursor untouched")
        let latest = try XCTUnwrap(candidate(posts, channel: roomWithReplies, fetched: last.id))
        XCTAssertEqual(latest.id, last.id)
        await store.viewedLatest(channel: roomWithReplies, through: latest.createdAt, visit: InboxReadVisit())
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.actions }, ["view"])
        XCTAssertEqual(store.unread(in: roomWithReplies), 0)
        XCTAssertTrue(store.skimChannels.isEmpty)

        // Membership counters can lag a successful read. A fresh directory can also contain
        // a later reply while the latest top-level post is still covered by the read cursor.
        InboxTransport.state.withLock { $0[host, default: .init()].skimViewedAt = 11_000 }
        for channel in [roomWithReplies, try room(last: 12_000, root: 1_000)] {
            await store.refresh(client: client, user: me, channels: [channel])
            XCTAssertEqual(store.unread(in: channel), 0)
            XCTAssertTrue(store.skimChannels.isEmpty)
        }
        let newRoot = try room(last: 13_000, root: 13_000)
        await store.refresh(client: client, user: me, channels: [newRoot])
        XCTAssertGreaterThan(store.unread(in: newRoot), 0)
        XCTAssertEqual(store.skimChannels.map(\.id), ["skim"])
    }

    #if os(macOS)
    func testWindowHistoryPreservesThreadAndFileScopeAcrossBackAndForward() {
        let inbox = WorkspacePlace(route: .inbox)
        let channel = WorkspacePlace(route: .channel("a"))
        let thread = WorkspacePlace(route: .channel("a"), inspectedThread: "b")
        let files = WorkspacePlace(route: .files, filesChannelID: "a")
        var history = NavigationHistory()
        for place in [inbox, channel, thread, files] { history.visit(place) }
        XCTAssertEqual(history.back(), thread)
        history.visit(thread)
        XCTAssertEqual(history.forward(), files)
        XCTAssertEqual(history.back(), thread)
        XCTAssertEqual(history.back(), channel)
        history.visit(WorkspacePlace(route: .drafts))
        XCTAssertFalse(history.canGoForward)
        XCTAssertEqual(history.back(), channel)
        XCTAssertEqual(history.back(), inbox)
        XCTAssertNil(history.back())
    }
    #endif

    @MainActor
    func testLiveRefreshTriageOfflineSnapshotAndPartialFailure() async throws {
        let account = UUID().uuidString.lowercased()
        let host = account + ".invalid"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let store = InboxStore()
        let me = try decode(MMUser.self, ["id": account.replacingOccurrences(of: "-", with: ""), "username": "sam"])
        let direct = try channel("direct", type: "D")
        let following = try channel("following")
        let skim = try channel("skim")
        addTeardownBlock {
            InboxTransport.state.withLock { $0[host] = nil }
            UserDefaults.standard.removeObject(forKey: "inbox.settings." + me.id)
        }
        let load = { await store.refresh(client: client, user: me, channels: [direct, following, skim]) }
        await load()
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.items.map(\.id), ["direct", "following"])
        XCTAssertEqual(store.totalUnread, 3)
        XCTAssertEqual(store.skimChannels.map(\.id), ["skim"])
        #if os(macOS)
        var primary = InboxSelection(focusedID: "direct")
        let secondary = InboxSelection(focusedID: "following", filter: .following)
        XCTAssertEqual(secondary.filtered(store.items).map(\.id), ["following"])
        XCTAssertEqual(primary.active(store.items)?.id, "direct")
        primary.reconcile(previous: ["direct", "following"], current: ["following"])
        XCTAssertEqual(primary.focusedID, "following")
        XCTAssertNil(primary.filter)
        #endif
        store.settings.directFirst = false
        XCTAssertEqual(store.items.map(\.id), ["following", "direct"])

        let item = try XCTUnwrap(store.items.first)
        let visit = InboxReadVisit()
        await store.keepUnread(item)
        XCTAssertTrue(store.snapshot.keptUnread?.contains(item.id) == true)
        await store.markPast(item)
        await store.viewedLatest(channel: item.channel, through: Date(timeIntervalSince1970: 9), visit: visit)
        XCTAssertEqual(store.totalUnread, 3)
        InboxTransport.state.withLock { $0[host, default: .init()].failFollowing = true }
        await load()
        XCTAssertNotNil(store.errorMessage)
        XCTAssertTrue(store.lastRefreshFailed)
        XCTAssertEqual(store.count(for: .following), 2)

        let resumed = InboxStore()
        resumed.restore(try JSONDecoder().decode(InboxSnapshot.self, from: JSONEncoder().encode(store.snapshot)))
        XCTAssertEqual(resumed.totalUnread, 3)
        XCTAssertTrue(resumed.snapshot.keptUnread?.contains(item.id) == true)
        XCTAssertFalse(resumed.holdsUnread(item.id, for: InboxReadVisit()), "A restored mark can be read on the first visit after relaunch")
        XCTAssertFalse(resumed.settings.directFirst)

        InboxTransport.state.withLock { $0[host, default: .init()].failFollowing = false }
        await load()
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.lastRefreshFailed)
        let dm = try XCTUnwrap(store.items.first { $0.kind == .direct })
        // The sidebar count for a direct message is what the Inbox holds for it, not the server's counter.
        XCTAssertEqual(store.unread(in: dm.channel), dm.unreadCount)
        await store.remind(dm)
        XCTAssertEqual(store.totalUnread, 2)
        // A snoozed conversation leaves the Inbox but is still unread, and the Inbox can say so.
        XCTAssertEqual(store.unread(in: dm.channel), dm.unreadCount)
        XCTAssertEqual(store.snoozedCount, 1)
        store.showSnoozed()
        XCTAssertEqual(store.snoozedCount, 0)
        XCTAssertTrue(store.items.contains { $0.id == dm.id })
        await store.remind(dm)
        var sentIn: String?
        store.sendReply = { text, channel, root, key, unreadItem in
            XCTAssertNil(key)
            XCTAssertNil(unreadItem)
            sentIn = channel
            return MMPost(pendingID: "pending", channelID: channel, userID: me.id, message: text, rootID: root, createdAt: .now)
        }
        let sent = await store.reply("test", to: item, markRead: true)
        XCTAssertTrue(sent)
        XCTAssertEqual(sentIn, item.channel.id)
        XCTAssertEqual(store.totalUnread, 2, "A queued offline reply must leave read state intact.")
        await store.markAllRead()
        XCTAssertEqual(store.totalUnread, 0)
        XCTAssertEqual(store.memberships["following"]?.lastViewedAt, Date(timeIntervalSince1970: 12))
        await store.viewedLatest(channel: skim, through: Date(timeIntervalSince1970: 9), visit: visit)
        XCTAssertTrue(store.skimChannels.isEmpty)
        await store.viewedLatest(channel: skim, through: Date(timeIntervalSince1970: 9), visit: visit)
        let paths = InboxTransport.state.withLock { $0[host]?.actions ?? [] }
        XCTAssertEqual(paths, ["set_unread", "reminder", "reminder", "view", "view"])
        store.reset()
        XCTAssertTrue(store.memberships.isEmpty)
    }

    #if os(macOS)
    @MainActor
    func testInlineReplyKeepsItsRowWhileRestoringUnread() throws {
        let incoming: MMPost = try PresentationFixture.decode(PresentationFixture.post("first", "alex", "Hello", 0))
        let prior: MMPost = try PresentationFixture.decode(PresentationFixture.post("prior", "sam", "Hi", 1))
        var item = InboxItem(channel: try channel("tracking"), kind: .following, posts: [incoming],
                             root: nil, omittedCount: 0, sentReplies: [prior])
        var payload = PresentationFixture.post("server", "sam", "Another reply", 2)
        payload["pending_post_id"] = "draft"
        let sent: MMPost = try PresentationFixture.decode(payload)
        let entry = QueuedMessage(id: "draft", channelID: "tracking", rootID: nil, text: sent.message, files: [], uploadedIDs: [],
                                  unreadInboxItemID: item.id, queuedAt: sent.createdAt)
        let queued = InboxReplies(item: item, outbox: [entry])
        let before = item.transcript() + queued.queued.map { $0.pendingPost(userID: "sam") }
        XCTAssertTrue(try XCTUnwrap(before.last).groups(with: prior))
        let ids = queued.rows(in: before, expanded: []).map(\.id)
        XCTAssertEqual(ids, ["first", "prior", "draft"])
        item.sentReplies?.append(sent)
        for outbox in [[entry], []] {
            let confirmed = InboxReplies(item: item, outbox: outbox)
            XCTAssertTrue(confirmed.queued.isEmpty)
            XCTAssertEqual(confirmed.count, queued.count)
            XCTAssertEqual(confirmed.rows(in: item.transcript(), expanded: []).map(\.id), ids)
        }
    }
    #endif

    @MainActor
    func testInboxReplyRestoresReadBoundaryAndCanTargetAThread() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        InboxTransport.state.withLock { $0[host, default: .init()].hasUndoFixture = true }
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let store = InboxStore()
        let me = try user()
        let channels = [try channel("following")]
        await store.refresh(client: client, user: me, channels: channels)
        let mention = try XCTUnwrap(store.items.first { $0.kind == .mentions })
        let sent = await store.reply("Received", to: mention, markRead: false)
        XCTAssertTrue(sent)
        let replied = try XCTUnwrap(store.items.first { $0.id == mention.id })
        XCTAssertEqual(replied.transcript().map(\.id), mention.posts.map(\.id) + ["sent"])
        XCTAssertEqual(replied.unreadCount, mention.unreadCount)
        XCTAssertEqual(replied.firstUnreadPostID, mention.firstUnreadPostID)
        XCTAssertEqual(InboxTransport.state.withLock { $0[host]?.unreadPaths.last }, "/api/v4/users/self/posts/p3000/set_unread")
        XCTAssertFalse(store.snapshot.keptUnread?.contains(mention.id) == true)
        await store.refresh(client: client, user: me, channels: channels)
        let refreshed = try XCTUnwrap(store.items.first { $0.id == mention.id })
        XCTAssertEqual(refreshed.transcript(), replied.transcript())
        XCTAssertEqual(refreshed.unreadCount, mention.unreadCount)
        let restored = try JSONDecoder().decode(InboxSnapshot.self, from: JSONEncoder().encode(store.snapshot))
        XCTAssertEqual(restored.items.first { $0.id == mention.id }?.sentReplies, replied.sentReplies)

        let thread = try XCTUnwrap(store.items.first { $0.kind == .thread })
        let inThread = await store.reply("Reply to the thread", to: thread, markRead: false)
        XCTAssertTrue(inThread)
        let threadCard = try XCTUnwrap(store.items.first { $0.id == thread.id })
        XCTAssertEqual(threadCard.sentReplies?.map(\.message), ["Reply to the thread"])
        XCTAssertEqual(threadCard.sentReplies?.first?.rootID, thread.root?.id)
        XCTAssertEqual(threadCard.unreadCount, thread.unreadCount)
        XCTAssertEqual(store.items.first { $0.id == mention.id }?.sentReplies?.map(\.id), ["sent"])

        let inNewThread = await store.reply("Starting a thread here", to: mention, markRead: false, threadRootID: "p4000")
        XCTAssertTrue(inNewThread)
        let newThreadReply = try XCTUnwrap(store.items.first { $0.id == mention.id }?.sentReplies?.last)
        XCTAssertEqual(newThreadReply.rootID, "p4000")
        XCTAssertEqual(newThreadReply.message, "Starting a thread here")
        store.sendReply = { text, channel, root, key, unreadItem in
            XCTAssertEqual(root, "p4000")
            XCTAssertEqual(key, "following:p4000")
            XCTAssertEqual(unreadItem, mention.id)
            return MMPost(pendingID: "queued", channelID: channel, userID: me.id, message: text, rootID: root, createdAt: .now)
        }
        let threaded = await store.reply("Follow-up", to: mention, markRead: false,
                                         draftKey: "following:p4000", threadRootID: "p4000")
        XCTAssertTrue(threaded)
        XCTAssertEqual(store.items.first { $0.id == mention.id }?.sentReplies?.map(\.id), ["sent", newThreadReply.id])
        store.updateSentReply(try XCTUnwrap(replied.sentReplies?.first), removed: true)
        XCTAssertEqual(store.items.first { $0.id == mention.id }?.transcript(), mention.posts + [newThreadReply])
    }

    #if os(macOS)
    @MainActor
    func testCaughtUpInboxStaysVisibleDuringRefresh() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let gate = DispatchGroup()
        gate.enter()
        InboxTransport.state.withLock { $0[host, default: .init()].followingGate = gate }
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let chat = ChatStore()
        let view = InboxView(store: chat, open: { _ in })
        let me = try user()
        let channels = [try channel("following")]
        XCTAssertEqual(view.displayState, .loading)
        await chat.inbox.refresh(client: client, user: me, channels: [])
        XCTAssertEqual(view.displayState, .caughtUp)
        async let refresh: Void = chat.inbox.refresh(client: client, user: me, channels: channels)
        let deadline = ContinuousClock.now + .seconds(3)
        while !chat.inbox.busy, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(chat.inbox.busy)
        XCTAssertEqual(view.displayState, .caughtUp)
        gate.leave()
        await refresh
        XCTAssertEqual(view.displayState, .feed)
    }
    #endif

    @MainActor
    func testColdInboxShowsCompletedConversationWhileAnotherIsLoading() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let gate = DispatchGroup()
        gate.enter()
        InboxTransport.state.withLock { $0[host, default: .init()].followingGate = gate }
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let store = InboxStore()
        let me = try user()
        let channels = try [channel("direct", type: "D"), channel("following")]

        async let refresh: Void = store.refresh(client: client, user: me, channels: channels)
        let deadline = ContinuousClock.now + .seconds(3)
        while store.items.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.items.map(\.id), ["direct"])
        XCTAssertTrue(store.busy)
        XCTAssertFalse(store.snapshot.hasLoadedMemberships)
        XCTAssertEqual(store.loadProgress?.completed, 1)
        XCTAssertEqual(store.loadProgress?.total, 2)

        gate.leave()
        await refresh
        XCTAssertEqual(store.items.map(\.id), ["direct", "following"])
        XCTAssertTrue(store.snapshot.hasLoadedMemberships)
        XCTAssertFalse(store.busy)
        XCTAssertNil(store.loadProgress)
    }

    @MainActor
    func testOverlappingRefreshWaitsForNewMessages() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        InboxTransport.state.withLock { $0[host, default: .init()].delayFirstPage = true }
        defer { InboxTransport.state.withLock { $0[host] = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxTransport.self]
        let client = try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
        let store = InboxStore()
        let me = try user()
        let channels = [try channel("direct", type: "D")]
        async let first: Void = store.refresh(client: client, user: me, channels: [])
        for _ in 0..<200 {
            if InboxTransport.state.withLock({ $0[host]?.pages ?? 0 }) > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await store.refresh(client: client, user: me, channels: channels)
        XCTAssertEqual(store.items.map(\.id), ["direct"])
        XCTAssertGreaterThanOrEqual(InboxTransport.state.withLock { $0[host]?.pages ?? 0 }, 2)
        await first
    }
}

final class InboxTransport: URLProtocol {
    struct State {
        var failFollowing = false; var actions: [String] = []; var delayFirstPage = false; var pages = 0
        var favoriteIDs: [String]?
        var favoriteGate: DispatchGroup?
        var failFavorite = false
        var categoryReads: [String] = []
        var favoriteWrites: [[String]] = []
        var unreadLoads: [String] = []
        var hasUndoFixture = false
        var unauthorizedThreads = false
        var failUnread = false
        var unreadPaths: [String] = []
        var viewedByPosting = false
        var followingGate: DispatchGroup?
        var skimViewedAt: Int?
        var earlierActivityMarker = false
        var unseenRoot = false
    }
    static let state = OSAllocatedUnfairLock(initialState: [String: State]())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let path = url.pathComponents
        let undoFixture = Self.state.withLock { $0[url.host!]?.hasUndoFixture == true }
        var status = 200
        var json: Any = ["status": "OK"]
        if request.httpMethod == "GET", url.path == "/api/v4/posts/discover/thread" {
            let reply: [String: Any] = ["id": "discovered-reply", "channel_id": "c", "user_id": "peer",
                                        "root_id": "discover", "create_at": 7000, "message": "The missing reply"]
            json = ["order": ["discovered-reply"], "posts": ["discovered-reply": reply]]
        } else if request.httpMethod == "GET", url.path == "/api/v4/channels/c/posts" {
            json = ["order": [], "posts": [:]]
        } else if request.httpMethod == "GET", url.path == "/api/v4/channels/skim/posts" {
            var posts = ["orphanreply": ["id": "orphanreply", "channel_id": "skim", "user_id": "peer",
                "root_id": "oldroot", "create_at": 5000, "message": "Update"] as [String: Any]]
            if Self.state.withLock({ $0[url.host!]?.unseenRoot == true }) {
                posts["other"] = ["id": "other", "channel_id": "skim", "user_id": "peer", "create_at": 5500, "message": "Another topic"]
            }
            json = ["order": Array(posts.keys), "posts": posts]
        } else if request.httpMethod == "GET", url.path == "/api/v4/channels/c/members/self" {
            var read = InboxStoreTests.membershipJSON("c", level: .mentions, mentions: 0)
            let earlier = Self.state.withLock { $0[url.host!]?.earlierActivityMarker == true }
            read["last_viewed_at"] = earlier ? 2000 : 9000
            read["msg_count"] = earlier ? 12 : 14
            read["msg_count_root"] = earlier ? 8 : 10
            json = read
        } else if request.httpMethod == "POST", url.lastPathComponent != "ids" {
            Self.state.withLock { $0[url.host!, default: .init()].actions.append(url.lastPathComponent) }
            if path.contains("set_unread") {
                let fail = Self.state.withLock { states in
                    states[url.host!, default: .init()].unreadPaths.append(url.path)
                    return states[url.host!]?.failUnread == true
                }
                if fail { status = 503; json = ["message": "Try again"] }
                else { Self.state.withLock { $0[url.host!, default: .init()].viewedByPosting = false } }
            }
            if url.lastPathComponent == "posts" {
                guard let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
                }
                stream.open()
                defer { stream.close() }
                guard var fields = try? JSONSerialization.jsonObject(with: stream) as? [String: Any] else {
                    client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse)); return
                }
                let root = fields["root_id"] as? String
                fields["id"] = root.map { "sent-" + $0 } ?? "sent"
                fields["user_id"] = "self"
                fields["create_at"] = 9000
                json = fields
                if root == nil { Self.state.withLock { $0[url.host!, default: .init()].viewedByPosting = true } }
            }
            if url.lastPathComponent == "view" {
                json = ["status": "OK", "last_viewed_at_times": ["following": 12000, "skim": 11000]]
            }
        } else if request.httpMethod == "PUT", path.contains("read") {
            json = ["status": "OK"]
        } else {
            switch url.lastPathComponent {
            case "channel_members":
                let delay = Self.state.withLock { states in
                    states[url.host!, default: .init()].pages += 1
                    return states[url.host!]?.delayFirstPage == true && states[url.host!]?.pages == 1
                }
                if delay { Thread.sleep(forTimeInterval: 0.1) }
                var skim = InboxStoreTests.membershipJSON("skim", level: .mentions, mentions: 0)
                if let viewed = Self.state.withLock({ $0[url.host!]?.skimViewedAt }) { skim["last_viewed_at"] = viewed }
                json = [InboxStoreTests.membershipJSON("direct", level: .muted),
                        InboxStoreTests.membershipJSON("following", level: undoFixture ? .mentions : .everything),
                        skim]
            case "teams": json = [["id": "team", "display_name": "Team"]]
            case "categories":
                let team = path[path.count - 3]
                let key = url.host!
                if request.httpMethod == "PUT" {
                    let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream!
                    stream.open()
                    defer { stream.close() }
                    let body = try! JSONSerialization.jsonObject(with: stream) as! [[String: Any]]
                    let ids = body.first { $0["type"] as? String == "favorites" }!["channel_ids"] as! [String]
                    let fail = Self.state.withLock { states in
                        states[key, default: .init()].favoriteWrites.append(ids)
                        if states[key]?.failFavorite == true { return true }
                        if team == "team" { states[key]?.favoriteIDs = ids }
                        return false
                    }
                    if fail { status = 503; json = ["message": "Try again"] } else { json = body }
                } else {
                    let favorites = Self.state.withLock { states -> [String] in
                        states[key, default: .init()].categoryReads.append(team)
                        return team == "team" ? states[key]?.favoriteIDs ?? (undoFixture ? [] : ["following"]) : []
                    }
                    func category(_ type: String, _ ids: [String]) -> [String: Any] {
                        ["type": type, "team_id": team, "user_id": "self", "channel_ids": ids]
                    }
                    json = ["categories": [
                        category("favorites", favorites),
                        category("channels", ["following", "skim"].filter { !favorites.contains($0) }),
                        category("direct_messages", ["direct", "group"].filter { !favorites.contains($0) })
                    ]]
                }
            case "preferences": json = []
            case "threads":
                if Self.state.withLock({ $0[url.host!]?.unauthorizedThreads == true }) {
                    status = 401
                    json = ["message": "Session expired"]
                    break
                }
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(query?.first { $0.name == "unread" }?.value, "true", "Inbox must not page through already-read followed threads")
                let root: [String: Any] = ["id": "root", "channel_id": "following", "user_id": "peer", "create_at": 1000, "message": "Root"]
                let threads: [[String: Any]] = undoFixture ? [["id": "root", "post": root, "last_viewed_at": 2000, "last_reply_at": 5000, "unread_replies": 1]] : []
                json = ["threads": threads]
            case "thread":
                let reply: [String: Any] = ["id": "reply", "channel_id": "following", "user_id": "peer", "root_id": "root",
                                            "create_at": 5000, "message": "Reply"]
                json = ["order": ["reply"], "posts": ["reply": reply]]
            case "ids": json = [["id": "peer", "username": "alex"]]
            case "unread":
                let channel = path[path.count - 3]
                Self.state.withLock { $0[url.host!, default: .init()].unreadLoads.append(channel) }
                if channel == "following", Self.state.withLock({ $0[url.host!]?.failFollowing ?? false }) {
                    status = 503; json = ["message": "Temporary disruption"]
                } else {
                    let viewed = Self.state.withLock { $0[url.host!]?.viewedByPosting == true }
                    let times = channel == "direct" ? [6000] : viewed ? [] : [3000, 4000]
                    let ids = times.map { "p" + String($0) }
                    let posts: [[String: Any]] = zip(times, ids).map { time, id in
                        ["channel_id": channel, "id": id, "create_at": time, "message": undoFixture && time == 4000 ? "Hi @sam" : "Message", "user_id": "peer"]
                    }
                    json = ["order": ids, "posts": Dictionary(uniqueKeysWithValues: zip(ids, posts))]
                }
            default: XCTFail("Unexpected request to " + url.path); status = 404
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        let data = try! JSONSerialization.data(withJSONObject: json)
        let finish = {
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if request.httpMethod == "PUT", url.lastPathComponent == "categories", path.contains("team"),
           let gate = Self.state.withLock({ $0[url.host!]?.favoriteGate }) {
            gate.notify(queue: .global(), work: DispatchWorkItem(block: finish))
        } else if path.contains("following"), url.lastPathComponent == "unread",
           let gate = Self.state.withLock({ $0[url.host!]?.followingGate }) {
            gate.notify(queue: .global(), work: DispatchWorkItem(block: finish))
        } else {
            finish()
        }
    }
}
