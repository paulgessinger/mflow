import Combine
import Foundation
import os
import XCTest
@testable import MFlow
@testable import MFlowCore

final class ChatStoreTests: XCTestCase {
    @MainActor
    func testQuickReactionRanking() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = ReactionState(userID: "me", defaults: defaults)
        XCTAssertEqual(state.quick(in: "new"), ["thumbsup", "heart", "eyes"])
        let now = Date.now
        for _ in 0..<3 { state.record("heart", in: "a", at: now.addingTimeInterval(-28 * 86400)) }
        state.record("party-parrot", in: "a", at: now.addingTimeInterval(-60))
        state.record("+1", in: "a", at: now)
        state.record("thumbsup", in: "a", at: now)
        XCTAssertEqual(state.quick(in: "new"), ["thumbsup", "party-parrot", "heart"])
        XCTAssertEqual(ReactionState(userID: "me", defaults: defaults).quick(in: "new"), state.quick(in: "new"))
        XCTAssertEqual(ReactionState(userID: "other", defaults: defaults).quick(in: "new"), ["thumbsup", "heart", "eyes"])
    }

    @MainActor
    func testChannelQuickReactions() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = ReactionState(userID: "me", defaults: defaults)
        for _ in 0..<4 { state.record("heart", in: "a") }
        state.record("thumbsup", in: "a")
        state.record("+1", in: "b")
        state.record("party-parrot", in: "b")
        state.record("party-parrot", in: "b")
        XCTAssertEqual(state.quick(in: "a"), ["heart", "thumbsup", "party-parrot"])
        XCTAssertEqual(state.quick(in: "b"), ["party-parrot", "+1", "heart"])
        XCTAssertEqual(state.quick(in: "new").first, "heart")

        let restored = ReactionState(userID: "me", defaults: defaults)
        XCTAssertEqual(restored.quick(in: "b"), state.quick(in: "b"))
        XCTAssertEqual(ReactionState(userID: "other", defaults: defaults).quick(in: "b"), ["thumbsup", "heart", "eyes"])
        let post: MMPost = try PresentationFixture.decode(PresentationFixture.post("p", "sam", "Hi", 0, in: "c"))
        let reacted = post.settingReaction("rocket", userID: "me", added: true)
        restored.seed(from: ["c": [reacted], "b": [reacted]])
        XCTAssertEqual(restored.quick(in: "c").first, "rocket")
        XCTAssertEqual(restored.quick(in: "b"), state.quick(in: "b"))
    }

    @MainActor
    func testOptimisticReactions() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = ReactionState(userID: "me", defaults: defaults)
        let post: MMPost = try PresentationFixture.decode(PresentationFixture.post("handbook", "sam", "Hi", 0))
        var rows = [post]
        let concurrent = post.settingReaction("heart", userID: "other", added: true)
        do {
            try await state.set("+1", on: post, added: true) { _ in
                XCTAssertEqual(state.overlay.displaying(post).reactions.count, 2)
                XCTAssertEqual(state.overlay.displaying(concurrent).reactions.count, 3)
                throw URLError(.notConnectedToInternet)
            } commit: { _ in XCTFail("Failed writes must not commit") }
            XCTFail("Expected a failed request")
        } catch is URLError {}
        XCTAssertEqual(state.overlay.displaying(concurrent), concurrent)
        XCTAssertNil(defaults.data(forKey: "quickReactions.me"))

        var writes: [Bool] = []
        try await state.set("eyes", on: post, added: true) { added in
            writes.append(added)
            if added {
                XCTAssertEqual(state.overlay.displaying(post).reactions.count, 2)
                try await state.set("eyes", on: post, added: false) { _ in XCTFail("Writes must serialize") }
                    commit: { _ in XCTFail("Only the original writer commits") }
                XCTAssertEqual(state.overlay.displaying(post), post)
            } else {
                XCTAssertEqual(state.overlay.displaying(rows[0]), post)
            }
        } commit: { $0.apply(to: &rows) }
        XCTAssertEqual(writes, [true, false])
        XCTAssertEqual(rows, [post])
        try await state.set("rocket", on: post, added: true) { _ in } commit: { $0.apply(to: &rows) }
        XCTAssertEqual(state.quick(in: post.channelID).first, "rocket")
        XCTAssertEqual(rows[0].reactions.count, 2)
    }

    @MainActor
    func testMessagePermalinkDetectionAndImageFallback() throws {
        let id = "abcdefghijklmnopqrstuvwxyz"
        let server = URL(string: "https://chat.example.org")!
        let link = server.absoluteString + "/ops/pl/" + id
        XCTAssertEqual(MessagePermalink.ids(in: "See [this](\(link)) or \(link).", server: server), [id])
        XCTAssertEqual(MessagePermalink.ids(in: "`\(link)`", server: server), [])
        XCTAssertEqual(MessagePermalink.ids(in: link.replacingOccurrences(of: ".org/", with: ".org.invalid/"), server: server), [])
        XCTAssertEqual(MessagePermalink.ids(in: link + "/more", server: server), [])
        XCTAssertEqual(MessagePermalink.ids(in: link.replacingOccurrences(of: "/ops/", with: "/_redirect/"), server: server), [id])
        let image = MessageInline.attributed("![Bird GIF](https://example.org/bird.gif)")
        XCTAssertEqual(image.runs.first?.link?.absoluteString, "https://example.org/bird.gif")
        XCTAssertTrue(InboxStore.isCancellation(URLError(.cancelled)))
        XCTAssertTrue(InboxStore.isCancellation(CancellationError()))
        XCTAssertFalse(InboxStore.isCancellation(URLError(.timedOut)))
    }

    @MainActor
    func testPresenceBatchAndLiveChange() async throws {
        let client = try client(steps: [
            Step("POST", "users/status/ids", [["user_id": "a", "status": "online"], ["user_id": "b", "status": "away"]])
        ])
        let store = ChatStore()
        let first = store.presence.entry(for: "a", using: client)
        let second = store.presence.entry(for: "b", using: client)
        let deadline = ContinuousClock.now + .seconds(2)
        while first.status == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(first.status, .online)
        XCTAssertEqual(second.status, .away)
        let packet = #"{"event":"status_change","data":{"user_id":"a","status":"dnd"}}"#
        await store.receive(try JSONDecoder().decode(MMLiveEvent.self, from: Data(packet.utf8)))
        XCTAssertEqual(first.status, .dnd)
        XCTAssertEqual(second.status, .away)
    }

    private func client(steps: [Step]) throws -> MattermostClient {
        let host = UUID().uuidString.lowercased() + ".invalid"
        ChatFixture.scenarios.withLock { $0[host] = steps }
        addTeardownBlock {
            let remaining = ChatFixture.scenarios.withLock { $0.removeValue(forKey: host) }
            XCTAssertEqual(remaining?.count, 0, "The expected requests did not all arrive")
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChatFixture.self]
        return try MattermostClient(server: URL(string: "https://" + host)!,
                                    token: "fixture", configuration: config)
    }

    @MainActor
    func testTeamActionsDisambiguateTeamsAndKeepTheCurrentConversation() throws {
        let decoder = JSONDecoder()
        let me = try decoder.decode(MMUser.self, from: Data(#"{"id":"me","username":"sam"}"#.utf8))
        func channel(_ id: String, team: String, slug: String, type: String = "O") throws -> MMChannel {
            let values: [String: Any] = ["id": id, "team_id": team, "teamDisplayName": "Engineering",
                                         "teamSlug": slug, "type": type, "name": id,
                                         "display_name": "General", "last_post_at": 0]
            return try decoder.decode(MMChannel.self, from: JSONSerialization.data(withJSONObject: values))
        }
        let store = ChatStore()
        let channels = try [channel("one", team: "a", slug: "alpha"), channel("two", team: "b", slug: "beta"),
                            channel("three", team: "a", slug: "alpha"), channel("dm", team: "", slug: "", type: "D")]
        store.apply(WorkspaceSnapshot(user: me, channels: channels), client: try client(steps: []))
        store.select("two")
        XCTAssertEqual(store.workspaceTeams, [WorkspaceTeam(id: "a", name: "Engineering (alpha)"),
                                               WorkspaceTeam(id: "b", name: "Engineering (beta)")])
        let team = try XCTUnwrap(store.workspaceTeams.first)
        store.requestTeamRead(team)
        XCTAssertEqual(store.teamReadRequest?.teamIDs, [team.id])
        XCTAssertNil(store.teamReadRequest?.channelIDs)

        store.requestRead(WorkspaceReadScope(channels: channels, team: team))
        XCTAssertEqual(store.teamReadRequest?.teamIDs, ["a"])
        XCTAssertEqual(store.teamReadRequest?.channelIDs, ["one", "three"])
        store.requestRead(WorkspaceReadScope(channels: channels, team: nil))
        XCTAssertEqual(store.teamReadRequest?.teamIDs, ["a", "b"])
        XCTAssertEqual(store.teamReadRequest?.channelIDs, ["one", "two", "three"])
        XCTAssertEqual(store.navigation, .channel("two"))
        XCTAssertFalse(store.markingTeamRead)
    }

    @MainActor
    func testBrowseSendReceiveAndExpire() async throws {
        let store = ChatStore()
        let me = ["id": "me", "username": "sam"]
        let peer = ["id": "peer", "username": "alex"]
        let initial = post("p1", by: "peer", text: "First message", time: 1)
        let mine = post("p2", by: "me", text: "My reply", time: 2)
        let reply = post("p3", by: "peer", text: "Received", time: 3)
        var deliveries: [MMPost] = []
        let observer = store.sentPosts.sink { deliveries.append($0) }
        defer { observer.cancel() }

        let client = try client(steps: [
            Step("GET", "users/me", me),
            Step("GET", "users/me/channels", [group("c1", time: 2), group("c2", time: 1)]),
            Step("POST", "users/group_channels", [:]),
            Step("GET", "channels/c1/posts", page([initial])),
            Step("POST", "users/ids", [peer]),
            Step("POST", "posts", ["message": "Unavailable"], status: 503),
            Step("POST", "posts", mine, status: 201),
            Step("GET", "channels/c1/posts", page([reply, mine, initial])),
            Step("GET", "channels/c1/posts", ["message": "Expired"], status: 401),
        ])
        try await store.connect(client)
        await store.reloadChannels()
        XCTAssertEqual(store.selectedID, "c1")
        await store.reloadPosts()
        XCTAssertEqual(store.posts.map(\.message), ["First message"])
        XCTAssertEqual(store.users["peer"]?.displayName, "alex")

        store.draft = "My reply"
        store.select("c2")
        XCTAssertEqual(store.draft, "")
        store.draft = "A different conversation"
        store.select("c1")
        XCTAssertEqual(store.draft, "My reply")
        var accepted: [ChatStore.Submission] = []
        await store.send { accepted.append($0) }
        XCTAssertTrue(accepted.isEmpty)
        XCTAssertNotNil(store.errorMessage)
        XCTAssertTrue(deliveries.isEmpty)
        XCTAssertEqual(store.draft, "My reply")
        await store.send { accepted.append($0) }
        XCTAssertEqual(accepted, [.delivered("p2")])
        XCTAssertEqual(store.draft, "")
        XCTAssertEqual(store.posts.map(\.id), ["p2"])
        XCTAssertEqual(deliveries, store.posts, "Other windows receive the confirmed post without a socket echo.")

        await store.reloadPosts()
        XCTAssertEqual(store.posts.map(\.id), ["p1", "p2", "p3"])
        XCTAssertEqual(store.posts.last?.message, "Received")
        await store.reloadPosts()
        XCTAssertNil(store.user)
        XCTAssertTrue(store.channels.isEmpty)
        XCTAssertTrue(store.posts.isEmpty)
        XCTAssertNotNil(store.errorMessage)
    }

    @MainActor
    func testOwnAvatarLoadsWithoutAPictureTimestamp() async throws {
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="))
        let connection = try client(steps: [
            Step("GET", "users/me", ["id": "me", "username": "sam"]),
            Step("GET", "users/me/image", data: png)
        ])
        let store = ChatStore()
        try await store.connect(connection)
        let deadline = ContinuousClock.now + .seconds(3)
        while store.avatars.userImage("me") == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(store.avatars.userImage("me"))
    }

    @MainActor
    func testPollingPreservesPagedHistoryAndResetsAfterAGap() async throws {
        let store = ChatStore()
        let first = post("p1", by: "me", text: "First", time: 1)
        let second = post("p2", by: "me", text: "Second", time: 2)
        let third = post("p3", by: "me", text: "Third", time: 3)
        let edited = post("p3", by: "me", text: "Edited", time: 3)
        let newest = post("p5", by: "me", text: "After a gap", time: 5)
        let client = try client(steps: [
            Step("GET", "users/me", ["id": "me", "username": "sam"]),
            Step("GET", "users/me/channels", [group("c1", time: 1)]),
            Step("POST", "users/group_channels", [:]),
            Step("GET", "channels/c1/posts", page([third, second], previous: "p1")),
            Step("GET", "channels/c1/posts", page([first])),
            Step("GET", "channels/c1/posts", page([edited, second], previous: "p1")),
            Step("GET", "channels/c1/posts", page([newest], previous: "p4")),
        ])
        try await store.connect(client)
        await store.refresh()
        XCTAssertTrue(store.canLoadOlder)
        await store.loadOlder()
        XCTAssertEqual(store.posts.map(\.id), ["p1", "p2", "p3"])
        XCTAssertFalse(store.canLoadOlder)
        await store.reloadPosts()
        XCTAssertEqual(store.posts.map(\.message), ["First", "Second", "Edited"])
        XCTAssertFalse(store.canLoadOlder)
        await store.reloadPosts()
        XCTAssertEqual(store.posts.map(\.id), ["p5"])
        XCTAssertTrue(store.canLoadOlder)
    }

    @MainActor
    func testOfflineReplySurvivesRelaunchAndDeliversOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WorkspaceDisk(root: root.appending(path: "workspace"))
        func newStore() -> ChatStore {
            ChatStore(disk: disk, attachments: AttachmentStore(cacheRoot: root.appending(path: "cache"),
                                                               supportRoot: root.appending(path: "attachments")))
        }
        let me = ["id": "me", "username": "sam"]
        let received = post("confirmed", by: "me", text: "Queued reply", time: 3)
        let connection = try client(steps: [
            Step("GET", "users/me", me),
            Step("GET", "users/me/channels", [group("c1", time: 1)]),
            Step("POST", "users/group_channels", [:]),
            Step("POST", "posts", [:], networkError: .notConnectedToInternet),
            Step("GET", "users/me/channels", [group("c1", time: 2)]),
            Step("POST", "users/group_channels", [:]),
            Step("POST", "posts", received, status: 201)
        ])
        let first = newStore()
        try await first.connect(connection)
        await first.reloadChannels()
        first.draft = "Still editing"
        var accepted: [ChatStore.Submission] = []
        _ = try await first.submit(text: "Queued reply", channelID: "c1", rootID: "thread", key: nil, id: "stable") {
            accepted.append($0)
        }
        XCTAssertEqual(accepted, [.queued("stable")])
        let saved = try XCTUnwrap(disk.load("me"))
        XCTAssertEqual(saved.drafts["c1"]?.text, "Still editing")
        XCTAssertEqual(saved.outbox.first?.rootID, "thread")
        XCTAssertEqual(saved.outbox.first?.id, "stable")
        let relaunched = newStore()
        relaunched.apply(saved, client: connection)
        XCTAssertTrue(relaunched.isOffline)
        XCTAssertEqual(relaunched.queuedCount, 1)
        await relaunched.reloadChannels()
        XCTAssertFalse(relaunched.isOffline)
        await relaunched.retryQueued("stable")
        XCTAssertEqual(relaunched.queuedCount, 0)
        try relaunched.saveNow()
        XCTAssertEqual(try disk.load("me")?.outbox.count, 0)
        XCTAssertEqual(relaunched.cachedPosts(in: "c1").map(\.id), ["confirmed"])
        XCTAssertThrowsError(try disk.load("../other"))
        try disk.remove("me")
        XCTAssertNil(try disk.load("me"))
    }

    @MainActor
    func testInterruptedOnlineSendSurvivesInOutboxWithOriginalDraftID() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WorkspaceDisk(root: root)
        let store = ChatStore(disk: disk)
        let connection = try client(steps: [
            Step("GET", "users/me", ["id": "me", "username": "sam"]),
            Step("GET", "users/me/channels", [group("c1", time: 1)]),
            Step("POST", "users/group_channels", [:]),
            Step("POST", "posts", [:], networkError: .networkConnectionLost)
        ])
        try await store.connect(connection)
        await store.reloadChannels()
        store.draft = "Review before retry"
        try store.saveNow()
        let draft = try XCTUnwrap(disk.load("me")?.drafts["c1"])
        await store.send()
        let saved = try XCTUnwrap(WorkspaceDisk(root: root).load("me"))
        XCTAssertEqual(saved.outbox.map(\.id), [draft.pendingID])
        XCTAssertEqual(saved.outbox.first?.text, draft.text)
        XCTAssertTrue(saved.outbox.first?.failure?.contains("unconfirmed") == true)
        XCTAssertTrue(saved.drafts["c1"]?.isEmpty == true)
    }

    @MainActor
    func testColdConversationSelectionDefersDiskReadsAndWarmRevisitsShowPostsImmediately() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WorkspaceDisk(root: root)
        let decoder = JSONDecoder()
        let me = try decoder.decode(MMUser.self, from: Data(#"{"id":"me","username":"sam"}"#.utf8))
        let channels = try ["c1", "c2"].map {
            try decoder.decode(MMChannel.self, from: JSONSerialization.data(withJSONObject: group($0, time: 1)))
        }
        let message = MMPost(pendingID: "p2", channelID: "c2", userID: "me", message: "Cached conversation",
                             rootID: nil, createdAt: Date(timeIntervalSince1970: 1))
        try disk.save(WorkspaceSnapshot(user: me, channels: channels, history: ["c2": [message]]))
        let store = ChatStore(disk: disk)
        let connection = try client(steps: [Step("GET", "channels/c2/posts", [:], networkError: .notConnectedToInternet)])
        store.apply(try XCTUnwrap(disk.load("me")), client: connection)

        store.select("c1")
        store.select("c2")
        XCTAssertNil(disk.warmHistory("me", channelID: "c1"))
        XCTAssertNil(disk.warmHistory("me", channelID: "c2"))
        let deadline = ContinuousClock.now + .seconds(2)
        while store.posts.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.posts, [message], "Selecting a cached channel starts its disk read before the view requests a refresh")
        await store.reloadPosts()
        XCTAssertEqual(store.posts, [message])
        XCTAssertNil(disk.warmHistory("me", channelID: "c1"))

        store.select("c1")
        XCTAssertTrue(store.posts.isEmpty)
        store.select("c2")
        XCTAssertEqual(store.posts, [message])
        XCTAssertFalse(store.isLoadingPosts)
    }

    @MainActor
    func testLatestRequestStartsWhileDiskIsBusyAndIsSharedAcrossWindows() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WorkspaceDisk(root: root)
        let decoder = JSONDecoder()
        let user = try decoder.decode(MMUser.self, from: Data(#"{"id":"me","username":"sam"}"#.utf8))
        let channel = try decoder.decode(MMChannel.self, from: JSONSerialization.data(withJSONObject: group("c1", time: 1)))
        let store = ChatStore(disk: disk)
        let started = expectation(description: "Network request started before disk was released")
        var step = try Step("GET", "channels/c1/posts", page([post("new", by: "me", text: "Latest", time: 2)]))
        step.started = started
        let connection = try client(steps: [step])
        store.apply(WorkspaceSnapshot(user: user, channels: [channel], historyHasOlder: ["c1": false]), client: connection)
        let release = DispatchSemaphore(value: 0)
        disk.enqueueWrite("me", { _ in
            _ = release.wait(timeout: .now() + 5)
        }, onError: { XCTFail($0.localizedDescription) })
        store.select("c1")
        let reload = Task { await store.reloadPosts() }
        await fulfillment(of: [started], timeout: 2)
        let shared = store.latestPageRequest(in: "c1", using: connection)
        release.signal()
        await reload.value
        let page = try await shared.value
        XCTAssertEqual(store.posts, page.posts)
        XCTAssertEqual(store.posts.map(\.id), ["new"])
    }

    @MainActor
    func testCanSwitchChatWhileThreadAndAttachmentWritesAreWaitingForDisk() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WorkspaceDisk(root: root)
        let decoder = JSONDecoder()
        let user = try decoder.decode(MMUser.self, from: Data(#"{"id":"me","username":"sam"}"#.utf8))
        let channels = try ["c1", "c2"].map {
            try decoder.decode(MMChannel.self, from: JSONSerialization.data(withJSONObject: group($0, time: 1)))
        }
        let store = ChatStore(disk: disk)
        store.apply(WorkspaceSnapshot(user: user, channels: channels), client: try client(steps: []))
        store.select("c1")
        var fields = post("root", by: "me", text: "Diagram", time: 1)
        fields["file_ids"] = ["plot"]
        fields["metadata"] = ["files": [["id": "plot", "name": "diagram.png", "size": 20, "mime_type": "image/png", "extension": "png"]]]
        let diagram = try decoder.decode(MMPost.self, from: JSONSerialization.data(withJSONObject: fields))
        fields["message"] = "Updated diagram"
        let edited = try decoder.decode(MMPost.self, from: JSONSerialization.data(withJSONObject: fields))
        let reply = MMPost(pendingID: "reply", channelID: "c1", userID: "me", message: "Reply", rootID: diagram.id, createdAt: Date.now)

        let locked = expectation(description: "Database queue is busy")
        let release = DispatchSemaphore(value: 0)
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        disk.enqueueWrite("me", { _ in
            locked.fulfill()
            if release.wait(timeout: .now() + 3) == .timedOut { timedOut.withLock { $0 = true } }
        }, onError: { XCTFail($0.localizedDescription) })
        await fulfillment(of: [locked], timeout: 3)
        let submitted = expectation(description: "Thread and attachment writes started")
        let write = Task { @MainActor in
            store.retainPosts([diagram], in: "c1", hasOlder: false)
            submitted.fulfill()
            try await store.retainThread([edited, reply], rootID: diagram.id, in: "c1")
        }
        await fulfillment(of: [submitted], timeout: 3)
        var incoming = post("live", by: "me", text: "New in a cold channel", time: 2)
        incoming["channel_id"] = "c2"
        let packet = ["event": "posted", "data": ["post": String(decoding: try JSONSerialization.data(withJSONObject: incoming), as: UTF8.self)]] as [String: Any]
        let liveEvent = try decoder.decode(MMLiveEvent.self, from: JSONSerialization.data(withJSONObject: packet))
        let received = expectation(description: "Live event delivered to a cold channel")
        let update = Task { @MainActor in
            received.fulfill()
            await store.receive(liveEvent)
        }
        await fulfillment(of: [received], timeout: 3)
        store.select("c2")
        XCTAssertEqual(store.selectedID, "c2")
        let timeline = store.cachedPosts(in: "c1")
        XCTAssertEqual(timeline, [edited])
        let later = MMPost(pendingID: "later", channelID: "c1", userID: "me", message: "Later", rootID: nil, createdAt: .now)
        store.retainPosts(timeline + [later], in: "c1")
        XCTAssertFalse(timedOut.withLock { $0 }, "The UI should switch before the database becomes available")
        release.signal()
        try await write.value
        await update.value
        try store.saveNow()
        XCTAssertEqual(store.posts.map(\.id), ["live"])
        XCTAssertEqual(try disk.history("me", channelID: "c2").map(\.id), ["live"])
        XCTAssertEqual(try disk.thread("me", channelID: "c1", rootID: diagram.id).map(\.id), ["root", "reply"])
        XCTAssertEqual(try disk.history("me", channelID: "c1"), [edited, later])
        XCTAssertNotNil(try disk.withDatabase("me") { try $0.loadAttachments().records["plot"] })
    }

    @MainActor
    func testReconnectedLivePostDoesNotBridgeGapInCachedTimeline() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WorkspaceDisk(root: root)
        let first = ChatStore(disk: disk)
        let live = post("p5", by: "me", text: "Live", time: 5)
        let connection = try client(steps: [
            Step("GET", "users/me", ["id": "me", "username": "sam"]),
            Step("GET", "users/me/channels", [group("c1", time: 1)]),
            Step("POST", "users/group_channels", [:]),
            Step("GET", "channels/c1/posts", page([post("p1", by: "me", text: "Old", time: 1)])),
            Step("GET", "channels/c1/posts", page([live, post("p4", by: "me", text: "New", time: 4)], previous: "p3"))
        ])
        try await first.connect(connection)
        await first.refresh()
        let json = try JSONSerialization.data(withJSONObject: live)
        let packet: [String: Any] = ["event": "posted", "data": ["post": String(decoding: json, as: UTF8.self)]]
        await first.receive(try JSONDecoder().decode(MMLiveEvent.self, from: JSONSerialization.data(withJSONObject: packet)))
        try first.saveNow()
        let relaunched = ChatStore(disk: disk)
        relaunched.apply(try XCTUnwrap(disk.load("me")), client: connection)
        relaunched.select("c1")
        XCTAssertEqual(relaunched.posts.map(\.id), ["p1", "p5"])
        await relaunched.reloadPosts()
        XCTAssertEqual(relaunched.posts.map(\.id), ["p4", "p5"])
        XCTAssertTrue(relaunched.canLoadOlder)
        try relaunched.saveNow()
        XCTAssertEqual(try disk.history("me", channelID: "c1").map(\.id), ["p4", "p5"])
    }

    @MainActor
    func testWebSocketPostEditDeleteAndTypingUpdateWithoutPolling() async throws {
        let store = ChatStore()
        let peer = ["id": "peer", "username": "alex"]
        let connection = try client(steps: [
            Step("GET", "users/me", ["id": "me", "username": "sam"]),
            Step("GET", "users/me/channels", [group("c1", time: 1)]),
            Step("POST", "users/group_channels", [:]),
            Step("GET", "channels/c1/posts", page([post("prior", by: "peer", text: "First", time: 1)])),
            Step("POST", "users/ids", [peer])
        ])
        try await store.connect(connection)
        await store.refresh()
        func event(_ name: String, _ values: [String: String]) throws -> MMLiveEvent {
            let packet: [String: Any] = ["event": name, "data": values, "broadcast": ["channel_id": "c1"]]
            return try JSONDecoder().decode(MMLiveEvent.self, from: JSONSerialization.data(withJSONObject: packet))
        }
        func deliver(_ type: String, _ message: String) async throws {
            let json = try JSONSerialization.data(withJSONObject: post("live", by: "peer", text: message, time: 2))
            await store.receive(try event(type, ["post": String(decoding: json, as: UTF8.self)]))
        }
        try await deliver("posted", "From another client")
        XCTAssertEqual(store.posts.last?.message, "From another client")
        try await deliver("post_edited", "Edited live")
        XCTAssertEqual(store.posts.map(\.message), ["First", "Edited live"])
        await store.receive(try event("typing", ["user_id": "peer"]))
        XCTAssertEqual(store.typingUsers(in: "c1"), ["alex"])
        XCTAssertEqual(store.typingUsers(in: "another"), [])
        try await deliver("post_deleted", "Edited live")
        XCTAssertEqual(store.posts.map(\.id), ["prior"])
        XCTAssertEqual(store.revision(in: "c1"), 3)
    }

    @MainActor
    func testExpiryPreservesUnsentWorkForSameAccountAndSignOutDiscardsIt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WorkspaceDisk(root: root.appending(path: "workspaces"))
        let store = ChatStore(disk: disk, attachments: AttachmentStore(cacheRoot: root.appending(path: "cache"), supportRoot: root.appending(path: "files")),
                              keychain: SessionKeychain(service: "com.paulgessinger.MFlow.tests." + UUID().uuidString))
        let me = ["id": "sam", "username": "sam"]
        let connection = try client(steps: [
            Step("GET", "users/me", me),
            Step("GET", "users/sam/channels", [group("c1", time: 1)]),
            Step("POST", "users/group_channels", [:]),
            Step("GET", "channels/c1/posts", ["message": "Expired"], status: 401),
            Step("GET", "users/me", me),
            Step("POST", "users/logout", [:])
        ])
        try await store.connect(connection)
        await store.reloadChannels()
        store.setDraftText("Channel draft", in: "c1")
        store.setDraftText("Thread draft", in: "c1:root")
        XCTAssertEqual(store.unsentSummary, "2 drafts")
        await store.reloadPosts()
        XCTAssertNil(store.user)
        XCTAssertEqual(try disk.load("sam")?.drafts.count, 2)
        XCTAssertNil(try disk.load("anotheruser"))
        try await store.connect(connection)
        XCTAssertEqual(store.draftText(in: "c1:root"), "Thread draft")
        await store.signOut()
        XCTAssertNil(try disk.load("sam"))
        XCTAssertNil(store.unsentSummary)
    }

    @MainActor
    func testSignOutPromptProtectsDraftsWithoutAWorkspaceWindow() async throws {
        let store = ChatStore()
        let connection = try client(steps: [
            Step("GET", "users/me", ["id": "sam", "username": "sam"]),
            Step("POST", "users/logout", [:])
        ])
        try await store.connect(connection)
        var prompt = SignOutPrompt()
        store.setDraftText("Unsent", in: "c1")
        prompt.request(in: store)
        XCTAssertTrue(prompt.isPresented)
        XCTAssertEqual(store.draftText(in: "c1"), "Unsent")
        XCTAssertNotNil(store.user)

        prompt.isPresented = false
        store.setDraftText("", in: "c1")
        prompt.request(in: store)
        XCTAssertFalse(prompt.isPresented)
        let host = try XCTUnwrap(connection.server.host)
        for _ in 0..<100 {
            if ChatFixture.scenarios.withLock({ $0[host]?.isEmpty == true }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(store.user)
    }

    @MainActor
    func testSameUserOnDifferentServersHasSeparateDraftsAndTransferIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let me = ["id": "sam", "username": "sam"]
        let first = try client(steps: [Step("GET", "users/me", me), Step("GET", "users/me", me)])
        let second = try client(steps: [Step("GET", "users/me", me)])
        func open(_ client: MattermostClient) async throws -> ChatStore {
            let store = ChatStore(disk: WorkspaceDisk(root: root),
                                  attachments: AttachmentStore(cacheRoot: root, supportRoot: root))
            store.selectWorkspace(for: client.server)
            try await store.connect(client)
            return store
        }
        let original = try await open(first)
        original.setDraftText("First server only", in: "c1")
        try original.saveNow()
        let other = try await open(second)
        XCTAssertNotEqual(original.localAccount, other.localAccount)
        XCTAssertEqual(other.draftText(in: "c1"), "")
        let restored = try await open(first)
        XCTAssertEqual(restored.localAccount, original.localAccount)
        XCTAssertEqual(restored.draftText(in: "c1"), "First server only")
    }

    @MainActor
    func testSignedHostReadsUpdatesAndClearsItsKeychainEntry() async throws {
        let keychain = SessionKeychain(service: "com.paulgessinger.MFlow.tests." + UUID().uuidString)
        addTeardownBlock { try await keychain.clear() }
        let initial = try await keychain.read()
        XCTAssertNil(initial)
        try await keychain.save(.init(server: URL(string: "https://chat.example.org")!, account: "fixture", token: "first"))
        try await keychain.save(.init(server: URL(string: "https://chat.example.org")!, account: "fixture", token: "updated"))
        let stored = try await keychain.read()
        XCTAssertEqual(stored?.token, "updated")
        XCTAssertEqual(stored?.server.host, "chat.example.org")
        try await keychain.clear()
        let cleared = try await keychain.read()
        XCTAssertNil(cleared)
    }

    func testTransferDestinationAcceptsChannelSlugsAndExplicitIDs() {
        let target = TransferDestination(id: "c1", name: "Tracking Performance", team: "Engineering", latestThread: nil,
                                         latestThreadTitle: nil, slug: "tracking-performance")
        XCTAssertTrue(target.matches("#tracking-performance"))
        XCTAssertTrue(target.matches("tracking performance"))
        XCTAssertTrue(target.matches("c1"))
        XCTAssertFalse(target.matches("c10"))
    }

    func testShareGroupRetainsOriginalFilenameAndReturnsDeliveryReceipt() throws {
        // A unique sibling keeps these test jobs outside the running app’s intake directory.
        let scratch = try TransferMailbox.root.deletingLastPathComponent().appending(path: "MFlowTest-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appending(path: "Z+jets.txt")
        let bytes = Data("Fixture payload".utf8)
        try bytes.write(to: source)
        let channel = TransferDestination(id: "c1", name: "Tracking", team: "Engineering", latestThread: "root", latestThreadTitle: "Fit")
        let directory = TransferDirectory(accountID: "fixture", unread: 1, destinations: [channel])
        let id = try TransferMailbox.submit(files: [source], directory: directory, channel: channel, thread: "root", message: "Plot", in: scratch)
        let folder = try TransferMailbox.jobFolder(id, in: scratch)
        let request = folder.appending(path: "request.json")
        let job = try JSONDecoder().decode(TransferJob.self, from: Data(contentsOf: request))
        XCTAssertEqual(job.accountID, "fixture")
        XCTAssertEqual(job.thread, "root")
        let files = try TransferMailbox.attachments(for: job, in: scratch)
        let staged = try XCTUnwrap(files.first)
        XCTAssertEqual(staged.lastPathComponent, "Z+jets.txt")
        XCTAssertEqual(try Data(contentsOf: staged), bytes)
        try TransferMailbox.finish(job, receipt: .init(success: true, message: "Queued for delivery"), in: scratch)
        let receipt = try JSONDecoder().decode(TransferReceipt.self, from: Data(contentsOf: folder.appending(path: "result.json")))
        XCTAssertTrue(receipt.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: request.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }

    private func group(_ id: String, time: Int) -> [String: Any] {
        ["id": id, "team_id": "", "name": id, "display_name": id, "type": "G", "last_post_at": time]
    }

    private func post(_ id: String, by author: String, text: String, time: Int) -> [String: Any] {
        ["id": id, "channel_id": "c1", "user_id": author, "message": text, "create_at": time]
    }

    private func page(_ posts: [[String: Any]], previous: String = "") -> [String: Any] {
        let ids = posts.map { $0["id"] as! String }
        return ["order": ids, "posts": Dictionary(uniqueKeysWithValues: zip(ids, posts)), "prev_post_id": previous]
    }
}

private struct Step: Sendable {
    var started: XCTestExpectation?
    /// Whether the request should ask only for changes since an earlier one.
    var since: Bool?
    let method: String
    let path: String
    let body: Data
    let status: Int
    let networkError: URLError.Code?

    init(_ method: String, _ path: String, _ json: Any, status: Int = 200, networkError: URLError.Code? = nil) throws {
        self.init(method, path, data: try JSONSerialization.data(withJSONObject: json), status: status, networkError: networkError)
    }

    init(_ method: String, _ path: String, data: Data, status: Int = 200, networkError: URLError.Code? = nil) {
        self.networkError = networkError
        self.method = method
        self.path = "/api/v4/" + path
        self.body = data
        self.status = status
    }
}

private final class ChatFixture: URLProtocol {
    static let scenarios = OSAllocatedUnfairLock(initialState: [String: [Step]]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let host = request.url?.host
        let step: Step? = Self.scenarios.withLock { scenarios in
            guard let host, scenarios[host]?.isEmpty == false else { return nil }
            return scenarios[host]?.removeFirst()
        }
        guard let step, let url = request.url else {
            XCTFail("Unexpected request")
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        step.started?.fulfill()
        XCTAssertEqual(request.httpMethod, step.method)
        XCTAssertEqual(url.path, step.path)
        if let since = step.since { XCTAssertEqual(url.query()?.contains("since=") == true, since, url.path) }
        if let error = step.networkError { client?.urlProtocol(self, didFailWithError: URLError(error)); return }
        let response = HTTPURLResponse(url: url, statusCode: step.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: step.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension ChatStoreTests {
    @MainActor
    func testThreadDirectoryKeepsFinishedTeamsAndThenAsksOnlyForChanges() async throws {
        func followed(_ id: String, in channel: String, replies: Int = 1) -> [String: Any] {
            ["id": id, "post": ["id": id, "channel_id": channel, "user_id": "me", "message": id, "create_at": 1],
             "last_viewed_at": 1, "last_reply_at": 1, "unread_replies": 0, "reply_count": replies]
        }
        func list(_ team: String, since: Bool, _ threads: [[String: Any]], status: Int = 200) throws -> Step {
            var step = try Step("GET", "users/me/teams/\(team)/threads", ["threads": threads], status: status)
            step.since = since
            return step
        }
        let connection = try client(steps: [
            // Leaving the screen, like an expired sign-in, cuts a refresh short.
            list("alpha", since: false, [followed("one", in: "a"), followed("two", in: "a"), followed("private", in: "dm")]),
            list("beta", since: false, [], status: 401),
            list("alpha", since: true, [followed("one", in: "a", replies: 2)]),
            list("beta", since: false, [followed("three", in: "b"), followed("four", in: "b")]),
            list("alpha", since: true, []), list("beta", since: true, [])
        ])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let me = try decoder.decode(MMUser.self, from: Data(#"{"id":"me","username":"me"}"#.utf8))
        let channels = try decoder.decode([MMChannel].self, from: JSONSerialization.data(withJSONObject:
            [("a", "O", "alpha"), ("b", "O", "beta"), ("dm", "D", "")].map { id, type, team in
                ["id": id, "name": id, "display_name": id, "type": type, "team_id": team, "last_post_at": 1, "total_msg_count": 1]
            }))
        let store = ChatStore()
        store.apply(WorkspaceSnapshot(user: me, channels: channels), client: connection)
        func ids() -> Set<String> { Set(store.inbox.snapshot.threads.keys) }

        do { try await store.refreshThreadDirectory(); XCTFail("The second team should fail") }
        catch MattermostError.http(status: 401, message: _) {}
        XCTAssertEqual(ids(), ["one", "two", "private"], "A refresh cut short keeps the teams it finished")
        try await store.refreshThreadDirectory()
        XCTAssertEqual(ids(), ["one", "two", "private", "three", "four"], "Unchanged threads stay listed")
        XCTAssertEqual(store.inbox.snapshot.threads["one"]?.replyCount, 2)
        try await store.refreshThreadDirectory()

        // Lists of changes leave these out, so the live events have to remove them.
        let root = #"{\"id\":\"three\",\"channel_id\":\"b\",\"user_id\":\"me\",\"message\":\"three\",\"create_at\":1}"#
        for packet in [#"{"event":"thread_follow_changed","data":{"thread_id":"two","state":false}}"#,
                       #"{"event":"thread_follow_changed","data":{"thread_id":"four","state":true}}"#,
                       #"{"event":"post_deleted","data":{"post":""# + root + #""}}"#] {
            await store.receive(try JSONDecoder().decode(MMLiveEvent.self, from: Data(packet.utf8)))
        }
        XCTAssertEqual(ids(), ["one", "private", "four"])
    }

    @MainActor
    func testDraftSyncPreservesOfflineEditAndResolvesAThreadConflict() async throws {
        let prefs = "users/me/preferences"
        let fetch = "users/me/teams/team/drafts"
        func remote(_ message: String, at time: Int) -> [String: Any] {
            ["user_id": "me", "channel_id": "c1", "root_id": "thread", "message": message,
             "file_ids": ["file"], "update_at": time]
        }
        let first = remote("Web draft", at: 1)
        let concurrent = remote("Edited on the web", at: 2)
        let mine = remote("Edited on my Mac", at: 3)
        let connection = try client(steps: [
            Step("GET", prefs, []), Step("GET", fetch, [first]),
            Step("GET", prefs, []), Step("GET", fetch, [concurrent]),
            Step("GET", prefs, []), Step("GET", fetch, [concurrent]), Step("POST", "drafts", mine),
            Step("GET", prefs, []), Step("GET", fetch, [mine]),
            Step("DELETE", "users/me/channels/c1/drafts/thread", ["status": "OK"])
        ])
        let store = try draftStore(connection)
        let key = "c1:thread"
        await store.synchronizeDrafts()
        XCTAssertEqual(store.draftChannelIDs, [key])
        XCTAssertEqual(store.draftText(in: key), "Web draft")
        XCTAssertEqual(store.draftFileIDs(in: key), ["file"])
        store.setDraftText("Edited on my Mac", in: key)
        await store.synchronizeDrafts()
        XCTAssertEqual(store.draftText(in: key), "Edited on my Mac")
        XCTAssertEqual(store.draftConflicts[key]?.remote?.message, "Edited on the web")
        store.resolveDraftConflict(in: key, keepLocal: true)
        await store.synchronizeDrafts()
        XCTAssertNil(store.draftConflicts[key])
        XCTAssertEqual(store.drafts[key]?.needsSync, false)
        store.clearSubmittedDraft(in: key, pendingID: try XCTUnwrap(store.drafts[key]?.pendingID))
        XCTAssertTrue(store.draftChannelIDs.isEmpty)
        await store.synchronizeDrafts()
        XCTAssertNil(store.drafts[key])
    }

    @MainActor
    func testPendingDraftDeletionKeepsReplacementFromAnotherDevice() async throws {
        let prefs = "users/me/preferences"
        let fetch = "users/me/teams/team/drafts"
        let first: [String: Any] = ["user_id": "me", "channel_id": "c1", "root_id": "",
                                    "message": "Sent from the Mac", "update_at": 1]
        let next = first.merging(["message": "My next web draft", "update_at": 2]) { _, new in new }
        let store = try draftStore(client(steps: [
            Step("GET", prefs, []), Step("GET", fetch, [first]),
            Step("GET", prefs, []), Step("GET", fetch, [next])
        ]))
        await store.synchronizeDrafts()
        let version = try XCTUnwrap(store.drafts["c1"]?.pendingID)
        store.clearSubmittedDraft(in: "c1", pendingID: version)
        XCTAssertTrue(store.draftChannelIDs.isEmpty)
        await store.synchronizeDrafts()
        XCTAssertEqual(store.draftText(in: "c1"), "My next web draft")
        XCTAssertEqual(store.drafts["c1"]?.needsSync, false)
    }

    @MainActor
    func testDraftSyncOptOutAndDisabledServerPreserveLocalDraft() async throws {
        let connection = try client(steps: [
            Step("GET", "users/me/preferences", [["category": "advanced_settings", "name": "sync_drafts", "value": "false"]]),
            Step("GET", "users/me/preferences", []),
            Step("GET", "users/me/teams/team/drafts", ["message": "Disabled"], status: 501)
        ])
        let store = try draftStore(connection)
        store.setDraftText("Private", in: "c1")
        await store.synchronizeDrafts()
        await store.synchronizeDrafts()
        XCTAssertEqual(store.draftText(in: "c1"), "Private")
        XCTAssertEqual(store.drafts["c1"]?.needsSync, true)
        XCTAssertNil(store.draftSyncError)
    }

    @MainActor
    private func draftStore(_ client: MattermostClient) throws -> ChatStore {
        let user = try JSONDecoder().decode(MMUser.self, from: Data(#"{"id":"me","username":"sam"}"#.utf8))
        let channel = try JSONDecoder().decode(MMChannel.self, from: Data(
            #"{"id":"c1","team_id":"team","name":"test","display_name":"Test","type":"O","last_post_at":1}"#.utf8))
        let store = ChatStore()
        store.apply(WorkspaceSnapshot(user: user, channels: [channel]), client: client)
        return store
    }
}

extension ChatStoreTests {
    @MainActor
    func testCancellingOfflineBroadcastKeepsDraftOutOfQueue() async throws {
        let connection = try client(steps: [])
        let source = try draftStore(connection)
        let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = ChatStore(disk: WorkspaceDisk(root: directory))
        store.apply(WorkspaceSnapshot(user: try XCTUnwrap(source.user), channels: source.channels), client: connection)
        store.drafts["c1"] = MessageDraft(text: "@all hello")
        var warned = false
        store.presentBroadcastWarning = { warning, channel in
            warned = true
            XCTAssertEqual(warning.mention, "@all")
            XCTAssertEqual(channel.id, "c1")
            XCTAssertNil(warning.members)
            return false
        }
        do {
            _ = try await store.post(text: "@all hello", channelID: "c1", stagingKey: "c1")
            XCTFail("A cancelled message must never be enqueued")
        } catch is BroadcastCancelled {}
        XCTAssertTrue(warned)
        XCTAssertEqual(store.draftText(in: "c1"), "@all hello")
        XCTAssertTrue(store.queuedMessages.isEmpty)
        XCTAssertNil(store.errorMessage)
    }
}

private struct InlineGIFTestCache: InlineGIFCache {
    private var entries: [URL: EmojiArtwork] = [:]

    func artwork(for url: URL) -> EmojiArtwork? {
        entries[url]
    }

    mutating func store(_ artwork: EmojiArtwork, for url: URL) {
        entries[url] = artwork
    }
}

private final class InlineGIFFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        if request.url?.host == "mattermost.web.cern.ch" {
            XCTAssertEqual(request.url?.path, "/api/v4/image")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems,
                           [URLQueryItem(name: "url", value: "https://media3.giphy.com/media/YnmEsq9ICSYQ8/200.gif?cid=abc&ep=v1_gifs_search&rid=200.gif&ct=g")])
        } else {
            XCTAssertEqual(request.url?.host, "media1.giphy.com")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        }
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        let gif = Data(base64Encoded: "R0lGODlhBAAEAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQABQAAACwAAAAABAAEAAAICQABCBxIsCCAgAAh+QQBDwABACwAAAAABAAEAIEAAP8AAAAAAAAAAAAICQABCBxIsCCAgAA7")!
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/gif"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: gif)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension ChatStoreTests {
    @MainActor
    func testMattermostGIFProxyPreview() async throws {
        let proxy = "https://mattermost.web.cern.ch/api/v4/image?url="
        let wrapped = proxy + "https%3A%2F%2Fmedia3.giphy.com%2Fmedia%2FYnmEsq9ICSYQ8%2F200.gif%3Fcid%3Dabc%26ep%3Dv1_gifs_search%26rid%3D200.gif%26ct%3Dg"
        let media = try XCTUnwrap(URL(string: "https://media3.giphy.com/media/YnmEsq9ICSYQ8/200.gif?cid=abc&ep=v1_gifs_search&rid=200.gif&ct=g"))
        let url = try XCTUnwrap(URL(string: wrapped))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InlineGIFFixture.self]
        let client = try MattermostClient(server: URL(string: "https://mattermost.web.cern.ch")!,
                                          token: "fixture", configuration: configuration)
        XCTAssertEqual(MessageInline.gifURLs(in: wrapped, client: client), [url])
        XCTAssertEqual(MessageInline.gifURLs(in: "![GIF](\(wrapped)) \(media)", client: client), [url])
        XCTAssertEqual(MessageInline.gifURLs(in: "\(media) \(wrapped)", client: client), [url])
        let loader = InlineGIFLoader(configuration: configuration, cache: InlineGIFTestCache())
        let artwork = try await loader.load(url, client: client)
        XCTAssertEqual(artwork.frames.count, 2)
        for server in ["https://other.invalid", "https://mattermost.web.cern.ch:8443", "https://mattermost.web.cern.ch/chat"] {
            let other = try MattermostClient(server: URL(string: server)!, token: "other", configuration: configuration)
            XCTAssertTrue(MessageInline.gifURLs(in: wrapped, client: other).isEmpty)
            do {
                _ = try await loader.load(url, client: other)
                XCTFail("A different server must not load even a cached proxy image")
            } catch URLError.unsupportedURL {}
        }
        XCTAssertTrue(MessageInline.gifURLs(in: "`\(wrapped)`").isEmpty)
        XCTAssertTrue(MessageInline.gifURLs(in: wrapped + "&url=other").isEmpty)
        XCTAssertTrue(MessageInline.gifURLs(in: wrapped.replacingOccurrences(of: "media3.giphy.com", with: "evil.invalid")).isEmpty)
        XCTAssertTrue(MessageInline.gifURLs(in: wrapped.replacingOccurrences(of: "https%3A", with: "http%3A")).isEmpty)
        XCTAssertTrue(MessageInline.gifURLs(in: wrapped.replacingOccurrences(of: "/image?", with: "/other?")).isEmpty)
        let post = MMPost(pendingID: "gif", channelID: "chat", userID: "alex", message: wrapped, rootID: nil, createdAt: .now)
        XCTAssertFalse(NativeMessageCell.supports(post))
    }

    @MainActor
    func testExternalGIFPreviewAndHostPolicy() async throws {
        let url = try XCTUnwrap(URL(string: "https://media1.giphy.com/media/birds/giphy.gif?x=1"))
        let markdown = "[![Bird GIF](\(url))](https://giphy.com/birds)"
        XCTAssertEqual(MessageInline.gifURLs(in: markdown), [url])
        XCTAssertEqual(MessageInline.gifURLs(in: "![Bird GIF](\(url))"), [url])
        XCTAssertEqual(MessageInline.gifURLs(in: "![](\(url))"), [url])
        XCTAssertTrue(MessageInline.gifURLs(in: "`\(markdown)`").isEmpty)
        XCTAssertEqual(MessageInline.gifURLs(in: "\(url)"), [url])
        XCTAssertTrue(MessageInline.gifURLs(in: "`\(url)`").isEmpty)
        XCTAssertTrue(MessageInline.gifURLs(in: "https://media.tenor.com.evil.invalid/birds.gif").isEmpty)
        XCTAssertTrue(MessageInline.gifURLs(in: "http://media.tenor.com/birds.gif").isEmpty)
        let post = MMPost(pendingID: "gif", channelID: "chat", userID: "alex", message: markdown, rootID: nil, createdAt: .now)
        XCTAssertFalse(NativeMessageCell.supports(post))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InlineGIFFixture.self]
        // NSCache can evict the artwork between loads under memory pressure.
        let loader = InlineGIFLoader(configuration: configuration, cache: InlineGIFTestCache())
        let artwork = try await loader.load(url)
        XCTAssertEqual(artwork.frames.count, 2)
        XCTAssertEqual(artwork.duration, 0.2, accuracy: 0.001)
        let cached = try await loader.load(url)
        XCTAssertTrue(artwork === cached)
    }

    @MainActor
    func testCustomStatusAndExpiration() throws {
        func person(_ raw: String) throws -> MMUser {
            let data = try JSONSerialization.data(withJSONObject: ["id": "alex", "username": "alex", "props": ["customStatus": raw]])
            return try JSONDecoder().decode(MMUser.self, from: data)
        }
        let user = try person(#"{"emoji":"coffee","text":"On break","expires_at":"2099-04-01T12:00:00.000Z"}"#)
        XCTAssertEqual(user.customStatus?.summary, "☕ On break")
        XCTAssertEqual(try JSONDecoder().decode(MMUser.self, from: JSONEncoder().encode(user)), user)
        XCTAssertNil(try person(#"{"emoji":"coffee","expires_at":"2020-04-01T12:00:00Z"}"#).customStatus)
        XCTAssertNil(try person("malformed").customStatus)
        XCTAssertEqual(try person(#"{"text":"Working","expires_at":"0001-01-01T00:00:00Z"}"#).customStatus?.text, "Working")
    }
}

extension ChatStoreTests {
    @MainActor
    func testAccountStatusChanges() async throws {
        let connection = try client(steps: [
            Step("POST", "users/status/ids", [["user_id": "me", "status": "online"]]),
            Step("PUT", "users/me/status", ["user_id": "me", "status": "away"]),
            Step("PUT", "users/me/status/custom", ["status": "OK"]),
            Step("DELETE", "users/me/status/custom", ["message": "Unavailable"], status: 503),
            Step("DELETE", "users/me/status/custom", ["status": "OK"])
        ])
        let store = try draftStore(connection)
        let entry = store.presence.entry(for: "me", using: connection)
        let deadline = ContinuousClock.now + .seconds(2)
        while entry.status == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(entry.status, .online)
        try await store.setPresence(.away)
        XCTAssertEqual(entry.status, .away)
        let status = MMCustomStatus(emoji: "coffee", text: " On break ", expiresAt: Date(timeIntervalSince1970: 4102444800))
        try await store.setCustomStatus(status)
        XCTAssertEqual(store.users["me"]?.customStatus?.summary, "☕ On break")
        let cached = try JSONDecoder().decode(MMUser.self, from: JSONEncoder().encode(store.user))
        XCTAssertEqual(cached.customStatus, status)
        do {
            try await store.setCustomStatus(nil)
            XCTFail("Expected a server error")
        } catch {
            XCTAssertEqual(store.user?.customStatus, status)
        }
        try await store.setCustomStatus(nil)
        XCTAssertNil(store.user?.customStatus)
        XCTAssertNil(store.users["me"]?.customStatus)
        XCTAssertEqual(entry.status, .away)
    }
}

extension ChatStoreTests {
    @MainActor
    func testStatusPresetsUseLocalMidnightOnSelection() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Zurich"))
        // The spring daylight saving transition makes this local day 23 hours long.
        let start = try Date("2026-03-28T23:00:00Z", strategy: .iso8601)
        let midnight = try Date("2026-03-29T22:00:00Z", strategy: .iso8601)
        let presets = StatusPreset.defaults
        XCTAssertEqual(presets.map(\.name), ["Telework today", "Vacation today"])
        XCTAssertEqual(presets.map(\.emoji), ["house", "palm_tree"])
        for preset in presets {
            let draft = preset.status(now: start, calendar: calendar)
            XCTAssertEqual(draft.text, preset.name)
            XCTAssertEqual(draft.expiresAt, midnight)
            XCTAssertEqual(preset.status(now: midnight, calendar: calendar).expiresAt, midnight.addingTimeInterval(86400))
        }
    }

    @MainActor
    func testCustomStatusPresetRoundTrip() throws {
        var preset = StatusPreset(name: "Break", emoji: "coffee", message: "Stepped out", duration: .oneHour)
        let data = try JSONEncoder().encode([preset])
        XCTAssertEqual(try JSONDecoder().decode([StatusPreset].self, from: data), [preset])
        let now = Date.now
        XCTAssertEqual(preset.status(now: now).expiresAt, now.addingTimeInterval(3600))
        preset.duration = .fourHours
        XCTAssertEqual(preset.status(now: now).expiresAt, now.addingTimeInterval(14400))
        preset.duration = .never
        XCTAssertNil(preset.status().expiresAt)
    }
}
