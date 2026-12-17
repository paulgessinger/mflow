import Foundation
import MFlowCore
import XCTest
@testable import MFlowChat

@MainActor
final class ChatModelTests: XCTestCase {
    private func ready(_ service: SampleService) async throws -> (ChatModel, Conversation) {
        let model = ChatModel(service: service)
        model.start()
        try await wait("the workspace") { !model.channels.isEmpty && model.connection == .live }
        return (model, model.makeConversation())
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for \(what)")
    }

    private func item(_ id: String, in model: ChatModel) -> SidebarItem? {
        model.sidebar().lazy.compactMap { if case .item(let item) = $0, item.id == id { item } else { nil } }.first
    }

    private func posts(_ rows: [TimelineRow]) -> [PostRow] { rows.compactMap { if case .post(let row) = $0 { row } else { nil } } }

    /// The message below the line that marks new ones.
    private func firstNew(_ pane: Conversation) -> String? { posts(Array(pane.timelineRows().drop { $0 != .unread })).first?.post.message }

    func testSidebarSectionsAndCounts() async throws {
        let (model, _) = try await ready(SampleService())
        defer { model.stop() }
        try await wait("favorites") { model.sidebar().contains(.header("Favorites")) }
        XCTAssertEqual(model.sidebar().map(\.id), ["inbox", "saved", "header-Unread", "lena", "general", "seminars", "header-Favorites", "marco", "tracking",
                                                   "header-Channels", "plots", "muted"])
        XCTAssertEqual(item("general", in: model)?.unread, 2)
        XCTAssertEqual(item("general", in: model)?.mentions, 1)
        XCTAssertEqual(item("muted", in: model)?.unread, 0, "Muted conversations only show mentions")
        XCTAssertEqual(model.sidebar(matching: "PLOT").map(\.id), ["plots", "search"])
    }

    func testSuggestingPeople() async throws {
        let (model, pane) = try await ready(SampleService())
        defer { model.stop() }
        pane.select("general")
        try await wait("messages") { !self.posts(pane.timelineRows()).isEmpty && model.users["aiko"] != nil }
        func names(_ query: String, in channel: String = "general", _ members: [MMUser] = []) -> [String] {
            model.mentions(matching: query, in: channel, members: members).map(\.name)
        }
        XCTAssertEqual(names(""), ["aiko", "marco", "lena", "alex"], "Whoever wrote here last, then direct messages, then oneself")
        XCTAssertEqual(names("rossi"), ["marco"], "Also by surname")
        XCTAssertEqual(names("ma"), ["marco", "lena"], "Then names that contain it")
        XCTAssertEqual(names("a"), ["aiko", "alex", "marco", "lena", "all"], "Names that begin with it come first")
        XCTAssertEqual(names("all"), ["all"])
        XCTAssertEqual(names("a", in: "lena").contains("all"), false, "Nobody else is in a direct message")
        XCTAssertEqual(names("", in: "lena").first, "lena")

        XCTAssertEqual(names("noor"), [])
        let found = await model.findPeople("noor", in: "general")
        XCTAssertEqual(names("noor", try XCTUnwrap(found)), ["noor.haddad"], "Somebody who has not written yet")
        let outside = await model.findPeople("paula", in: "general"), others = await model.findOthers("paula")
        XCTAssertEqual(outside, [])
        XCTAssertEqual(others.map(\.name), ["paula.k"])

        XCTAssertEqual(model.announcement(among: ["lena", "Here"], in: "general"), "here")
        XCTAssertEqual(model.announcement(among: ["here", "all"], in: "general"), "all")
        XCTAssertNil(model.announcement(among: ["all"], in: "lena"))
        XCTAssertTrue(model.mentionsMe("@Alex", in: "general"))
        XCTAssertFalse(model.mentionsMe("@alexa", in: "general"))
    }

    func testTeams() async throws {
        let service = SampleService()
        let (model, _) = try await ready(service)
        defer { model.stop() }
        try await wait("favorites") { model.sidebar().contains(.header("Favorites")) }
        XCTAssertEqual(model.teams.map(\.name), ["Experiment", "Physics Institute"])
        XCTAssertEqual(model.teams.map(\.unreadChannels), [1, 1], "Muted channels are not news")
        XCTAssertEqual(model.teams.map(\.mentions), [1, 0])
        XCTAssertEqual(model.teams.map(\.initials), ["EX", "PI"])
        XCTAssertEqual(item("general", in: model)?.teamName, "Experiment")
        XCTAssertNil(item("lena", in: model)?.teamName)

        model.teamID = "institute"
        XCTAssertEqual(model.sidebar().map(\.id), ["inbox", "saved", "header-Unread", "lena", "seminars", "header-Favorites", "marco", "header-Channels", "muted"])
        XCTAssertNil(item("seminars", in: model)?.teamName)
        XCTAssertEqual(model.sidebar(matching: "plots").map(\.id), ["plots", "search"], "Searching covers every team")
        try await service.simulate("hi", from: "tomas", in: "plots")
        try await wait("news elsewhere") { model.teams.first?.unreadChannels == 2 }

        model.teamID = "left-this-team"
        XCTAssertNil(model.selectedTeam)
        XCTAssertEqual(model.sidebar().count, 12, "An unknown team falls back to all teams")
    }

    func testOpeningMarksReadOnlyWhileVisible() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        pane.isActive = true
        pane.select("marco")
        pane.select("lena")
        pane.isActive = false
        pane.select("general")
        try await wait("messages") { !pane.timelineRows().isEmpty }
        XCTAssertEqual(item("general", in: model)?.unread, 2, "A hidden window reads nothing")
        let before = await service.viewed
        XCTAssertEqual(before, [])
        pane.isActive = true
        XCTAssertEqual(item("general", in: model)?.unread, 2, "Passing by does not count as reading")
        try await wait("read") { item("general", in: model)?.unread == 0 }
        try await Task.sleep(for: .milliseconds(50))
        let after = await service.viewed
        XCTAssertEqual(after, ["general"])
        // The divider stays where it was when the conversation was opened.
        XCTAssertEqual(firstNew(pane), "@alex could you check the build?")
    }

    func testUnreadConversationsComeFirst() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        try await wait("favorites") { model.sidebar().contains(.header("Favorites")) }
        func unread() -> [String] {
            model.sidebar(open: pane).drop { $0 != .header("Unread") }.dropFirst().prefix { if case .item = $0 { true } else { false } }.map(\.id)
        }
        XCTAssertEqual(unread(), ["lena", "general", "seminars"])
        try await service.simulate("hi", from: "aiko", in: "tracking")
        try await wait("message") { unread() == ["tracking", "lena", "general", "seminars"] }
        XCTAssertEqual(model.sidebar(open: pane).filter { $0.id == "tracking" }.count, 1, "Favorites move there too")
        try await service.simulate("no mention", from: "aiko", in: "muted")
        try await service.simulate("@alex cake", from: "aiko", in: "muted")
        try await wait("mention") { unread().first == "muted" }
        XCTAssertEqual(item("muted", in: model)?.unread, 1, "Only the mention counts")

        // The open conversation keeps its place while it is being read.
        pane.isActive = true
        pane.select("general")
        try await wait("read") { item("general", in: model)?.unread == 0 }
        XCTAssertEqual(unread(), ["muted", "tracking", "lena", "general", "seminars"])
        pane.select("plots")
        XCTAssertEqual(unread(), ["muted", "tracking", "lena", "seminars"])

        // Messages read as they arrive never make it unread.
        try await wait("messages") { !pane.timelineRows().isEmpty }
        try await Task.sleep(for: .milliseconds(700))
        try await service.simulate("live", from: "aiko", in: "plots")
        try await wait("live message") { posts(pane.timelineRows()).last?.post.message == "live" }
        XCTAssertEqual(unread(), ["muted", "tracking", "lena", "seminars"])

        // One that arrived in the background stays listed after coming back, until moving on.
        pane.isActive = false
        try await service.simulate("later", from: "aiko", in: "plots")
        try await wait("background message") { unread().first == "plots" }
        pane.isActive = true
        XCTAssertEqual(item("plots", in: model)?.unread, 0)
        XCTAssertEqual(unread().first, "plots")
        pane.moveOn()
        XCTAssertEqual(unread(), ["muted", "tracking", "lena", "seminars"])
    }

    func testRepliesFollowTheirMessage() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        pane.select("tracking")
        try await wait("messages") { !pane.timelineRows().isEmpty }
        func ids() -> [String] { posts(pane.timelineRows()).map(\.post.id) }
        func slides() -> PostRow? { posts(pane.timelineRows()).first { $0.post.id == "slides" } }
        XCTAssertEqual(ids(), ["post1", "slides", "reply1", "reply2", "post5", "post6", "post7"])
        XCTAssertEqual(posts(pane.timelineRows()).filter(\.isReply).map(\.post.id), ["reply1", "reply2"])
        XCTAssertEqual(slides()?.replies, 2)
        model.toggleReplies(to: try XCTUnwrap(slides()?.post))
        XCTAssertEqual(ids(), ["post1", "slides", "post5", "post6", "post7"])
        XCTAssertEqual(slides()?.isFolded, true)
        model.toggleReplies(to: try XCTUnwrap(slides()?.post))
        XCTAssertEqual(ids().count, 7)
        pane.openThread("slides")
        try await wait("thread") { posts(pane.threadRows()).count == 3 }
        try await service.simulate("One more", from: "tomas", in: "tracking", rootID: "slides")
        try await wait("reply") { posts(pane.threadRows()).count == 4 }
        XCTAssertEqual(slides()?.replies, 3)
        XCTAssertEqual(posts(pane.timelineRows()).map(\.post.message)[4], "One more")
        XCTAssertEqual(item("tracking", in: model)?.unread, 0)

        // A reply being sent shows in both places, and a deleted one leaves both.
        pane.reply("On it")
        XCTAssertEqual(posts(pane.timelineRows())[5].delivery, .sending)
        XCTAssertEqual(posts(pane.threadRows()).last?.delivery, .sending)
        try await wait("delivery") { posts(pane.timelineRows()).allSatisfy { $0.delivery == .sent } }
        XCTAssertEqual(slides()?.replies, 4)
        try await service.simulateDeletion(of: "reply1", in: "tracking")
        try await wait("deletion") { slides()?.replies == 3 && posts(pane.threadRows()).count == 4 }
        try await service.simulateDeletion(of: "slides", in: "tracking")
        try await wait("deletion") { ids() == ["post1", "post5", "post6", "post7"] }
    }

    func testNewRepliesAreMarked() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        pane.select("general")
        try await wait("messages") { !pane.timelineRows().isEmpty }
        let first = try XCTUnwrap(posts(pane.timelineRows()).first?.post)
        XCTAssertEqual(first.message, "Release candidate is out.")
        for text in ["one", "two"] { try await service.simulate(text, from: "tomas", in: "general", rootID: first.id) }
        try await wait("replies") { posts(pane.timelineRows()).first?.replies == 2 }
        // The line for new messages stays with the messages, while the replies further up carry their own mark.
        XCTAssertEqual(firstNew(pane), "@alex could you check the build?")
        XCTAssertEqual(posts(pane.timelineRows()).map(\.isNew), [false, true, false, false, false])
        XCTAssertEqual(posts(pane.timelineRows()).map(\.startsGroup), [true, true, false, true, false])
    }

    func testLiveMessagesCountAndMention() async throws {
        let service = SampleService()
        let (model, _) = try await ready(service)
        defer { model.stop() }
        try await service.simulate("hello", from: "tomas", in: "plots")
        try await wait("message") { item("plots", in: model)?.unread == 1 }
        XCTAssertEqual(item("plots", in: model)?.mentions, 0)
        try await service.simulate("ping @Alex.", from: "tomas", in: "plots")
        try await wait("mention") { item("plots", in: model)?.mentions == 1 }
    }

    func testSendingShowsOnceInOrder() async throws {
        let (model, pane) = try await ready(SampleService())
        defer { model.stop() }
        pane.select("plots")
        try await wait("messages") { !pane.timelineRows().isEmpty }
        pane.send("first")
        pane.send("second")
        pane.send("  \n ")
        XCTAssertEqual(posts(pane.timelineRows()).suffix(2).map(\.delivery), [.sending, .sending])
        try await wait("delivery") { posts(pane.timelineRows()).allSatisfy { $0.delivery == .sent } }
        XCTAssertEqual(posts(pane.timelineRows()).map(\.post.message), ["New plots are up.", "The pull width as a single page:", "first", "second"])
    }

    func testFailedMessageCanBeRetriedOrDiscarded() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        pane.select("plots")
        try await wait("messages") { !pane.timelineRows().isEmpty }
        await service.setFailsToSend(true)
        pane.send("later")
        func failed() -> PostRow? { posts(pane.timelineRows()).first { if case .failed = $0.delivery { true } else { false } } }
        try await wait("failure") { failed() != nil }
        await service.setFailsToSend(false)
        model.retry(try XCTUnwrap(failed()).post.id)
        try await wait("delivery") { posts(pane.timelineRows()).last.map { $0.post.message == "later" && $0.delivery == .sent } ?? false }
        await service.setFailsToSend(true)
        pane.send("never")
        try await wait("failure") { failed() != nil }
        model.discard(try XCTUnwrap(failed()).post.id)
        XCTAssertEqual(posts(pane.timelineRows()).last?.post.message, "later")
    }

    func testFilesUploadOnceAndSendWithoutText() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".png")
        try Data("picture".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        pane.select("plots")
        try await wait("messages") { !pane.timelineRows().isEmpty }
        await service.setFailsToSend(true)
        pane.send(" ", files: [file])
        XCTAssertEqual(posts(pane.timelineRows()).last?.localFiles, [file])
        func failed() -> PostRow? { posts(pane.timelineRows()).first { if case .failed = $0.delivery { true } else { false } } }
        try await wait("failure") { failed() != nil }
        await service.setFailsToSend(false)
        model.retry(try XCTUnwrap(failed()).post.id)
        try await wait("delivery") { posts(pane.timelineRows()).allSatisfy { $0.delivery == .sent } }
        XCTAssertEqual(posts(pane.timelineRows()).last?.post.files.map(\.name), [file.lastPathComponent])
        XCTAssertEqual(posts(pane.timelineRows()).last?.post.message, "")
        let uploads = await service.uploadCount
        XCTAssertEqual(uploads, 1, "Trying again must not upload the file twice")
    }

    func testReactionsShowAtOnceAndRevertOnFailure() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        pane.select("tracking")
        try await wait("messages") { !pane.timelineRows().isEmpty }
        func slides() -> MMPost { posts(pane.timelineRows()).first { $0.post.id == "slides" }!.post }
        model.toggleReaction("eyes", on: slides())
        XCTAssertEqual(slides().reactions.map(\.emojiName), ["eyes"])
        try await Task.sleep(for: .milliseconds(50))
        let stored = try await service.messages(in: "tracking", before: nil).posts.first { $0.id == "slides" }
        XCTAssertEqual(stored?.reactions.map(\.userID), ["me"])
        model.toggleReaction("eyes", on: slides())
        XCTAssertEqual(slides().reactions, [])
        try await Task.sleep(for: .milliseconds(50))

        var problem: String?
        model.onProblem = { problem = $0 }
        await service.setFailsToSend(true)
        model.toggleReaction("heart", on: slides())
        XCTAssertEqual(slides().reactions.count, 1)
        try await wait("failure") { problem != nil }
        XCTAssertEqual(slides().reactions, [])
    }

    func testSavedMessages() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        pane.select("tracking")
        try await wait("messages") { posts(pane.timelineRows()).contains { $0.isSaved } }
        await model.reloadSaved()
        XCTAssertEqual(model.savedRows().map(\.id), ["source-slides", "slides"])
        guard case .source(let source) = model.savedRows()[0] else { return XCTFail("No source") }
        XCTAssertTrue(source.title.hasPrefix("# tracking-performance · "))
        let plot = try XCTUnwrap(posts(pane.timelineRows()).first { !$0.post.files.isEmpty && $0.post.id != "slides" })
        model.toggleSaved(plot.post)
        XCTAssertEqual(posts(model.savedRows()).map(\.post.id), [plot.post.id, "slides"], "Newest first")
        model.toggleSaved(posts(pane.timelineRows()).first { $0.post.id == "slides" }!.post)
        try await Task.sleep(for: .milliseconds(50))
        let stored = try await service.savedPostIDs(userID: "me")
        XCTAssertEqual(stored, [plot.post.id])
    }

    func testFavoritesChangeAfterConfirming() async throws {
        let (model, _) = try await ready(SampleService())
        defer { model.stop() }
        try await wait("favorites") { model.isFavorite("tracking") }
        let found = await model.favoriteChange("plots")
        let change = try XCTUnwrap(found)
        XCTAssertNotNil(change.note)
        XCTAssertFalse(model.isFavorite("plots"), "Nothing changes before it is applied")
        await change.apply()
        XCTAssertTrue(model.isFavorite("plots"))
        // Direct messages are listed in every team.
        let direct = await model.favoriteChange("lena")
        await direct?.apply()
        for team in ["team", "institute"] {
            model.teamID = team
            XCTAssertTrue(model.isFavorite("lena"), team)
        }
    }

    func testWindowsAreIndependentButShareMessages() async throws {
        let service = SampleService()
        let (model, main) = try await ready(service)
        defer { model.stop() }
        let second = model.makeConversation(), thread = model.makeConversation()
        main.select("general")
        second.select("tracking")
        thread.showOnly(thread: "slides", in: "tracking")
        try await wait("messages") { !main.timelineRows().isEmpty && !second.timelineRows().isEmpty && posts(thread.threadRows()).count == 3 }
        main.openThread("post10")
        main.closeThread()
        XCTAssertEqual(posts(thread.threadRows()).count, 3, "Closing a thread in one window leaves the others alone")

        thread.reply("From the thread window")
        second.send("From the second window")
        try await wait("delivery") { posts(second.timelineRows()).last.map { $0.post.message == "From the second window" && $0.delivery == .sent } ?? false }
        try await wait("reply") { posts(thread.threadRows()).last.map { $0.post.message == "From the thread window" && $0.delivery == .sent } ?? false }
        XCTAssertFalse(posts(main.timelineRows()).contains { $0.post.message.hasPrefix("From") })

        // A window that only shows a thread does not mark its channel as read.
        try await service.simulate("news", from: "tomas", in: "tracking")
        thread.isActive = true
        try await wait("message") { item("tracking", in: model)?.unread == 1 }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(item("tracking", in: model)?.unread, 1)
        second.isActive = true
        XCTAssertEqual(item("tracking", in: model)?.unread, 0)
        thread.close()
        XCTAssertNil(model.threads["slides"])
    }

    func testCustomEmojiReachMessages() async throws {
        let (model, pane) = try await ready(SampleService())
        defer { model.stop() }
        pane.select("tracking")
        try await wait("emoji") { posts(pane.timelineRows()).contains { $0.customEmoji == ["mflow_peaks": "peaks"] } }
        XCTAssertEqual(posts(pane.timelineRows()).filter { !$0.customEmoji.isEmpty }.count, 1)
    }

    func testOlderMessagesLoadWithoutGaps() async throws {
        let (model, pane) = try await ready(SampleService(history: 200))
        defer { model.stop() }
        pane.select("tracking")
        try await wait("messages") { !pane.timelineRows().isEmpty && !pane.isLoading }
        for _ in 0..<6 {
            pane.loadOlder()
            try await wait("older messages") { !pane.isLoading }
        }
        let numbers = posts(pane.timelineRows()).compactMap { $0.post.message.split(separator: " ").dropFirst(2).first.flatMap { Int($0.dropLast()) } }
        XCTAssertEqual(numbers, Array((1...200).reversed()))
    }

    func testNewRepliesInFollowedThreads() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        pane.isActive = true
        pane.select("plots")
        try await service.simulate("one more thing", from: "lena", in: "tracking", rootID: "slides")
        try await wait("the thread") { model.unreadThreads["slides"]?.thread.unreadReplies == 1 }
        XCTAssertTrue(model.isUnread("tracking"))

        pane.select("tracking")
        try await wait("messages") { pane.newReplies == 1 }
        XCTAssertNotNil(model.unreadThreads["slides"], "Opening the conversation does not read replies that are out of sight")
        let reply = posts(pane.timelineRows()).first { $0.isNew }
        XCTAssertEqual(reply?.post.message, "one more thing")
        XCTAssertEqual(pane.watchedReplies, ["slides": reply?.post.id])

        pane.sees(["slides"])
        XCTAssertNil(model.unreadThreads["slides"])
        XCTAssertEqual(pane.newReplies, 0)
        XCTAssertEqual(posts(pane.timelineRows()).filter(\.isNew).count, 1, "The mark stays while the conversation is open")
        for _ in 0..<100 { if await service.viewed.contains("slides") { break }; try await Task.sleep(for: .milliseconds(10)) }
        let viewed = await service.viewed
        XCTAssertTrue(viewed.contains("slides"))

        // What was on screen says nothing about replies that come later.
        try await service.simulate("and another", from: "lena", in: "tracking", rootID: "slides")
        try await wait("the next reply") { pane.newReplies == 1 }
        pane.openThread("slides")
        XCTAssertNil(model.unreadThreads["slides"], "An open thread is read")
    }

    func testOpeningGoesToRepliesWhenNothingElseIsNew() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        pane.isActive = true
        pane.select("plots")
        try await service.simulate("one more thing", from: "lena", in: "tracking", rootID: "slides")
        try await wait("the thread") { model.unreadThreads["slides"] != nil }
        XCTAssertEqual(item("tracking", in: model)?.news, "1 new reply in a thread")
        pane.select("tracking")
        try await wait("the reply") { pane.target != nil }
        XCTAssertEqual(posts(pane.timelineRows()).first { $0.post.id == pane.target }?.post.message, "one more thing")
        XCTAssertNil(pane.rootID)

        // Its first message is too far back to be loaded, so the thread opens, which reads it.
        pane.select("plots")
        model.markConversationRead("tracking")
        XCTAssertFalse(model.isUnread("tracking"))
        for index in 0..<70 { try await service.simulate("message \(index)", from: "marco", in: "tracking") }
        try await wait("the messages") { (self.item("tracking", in: model)?.unread ?? 0) >= 70 }
        model.markConversationRead("tracking")
        model.timelines["tracking"] = nil
        try await service.simulate("and another", from: "lena", in: "tracking", rootID: "slides")
        try await wait("the thread") { model.unreadThreads["slides"] != nil }
        pane.select("tracking")
        try await wait("the open thread") { pane.rootID == "slides" }
        XCTAssertFalse(model.isUnread("tracking"))
    }

    func testCountersOutOfStep() async throws {
        let service = SampleService()
        await service.miscount(1, in: "plots")
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        XCTAssertEqual(item("plots", in: model)?.unread, 0, "The server would never let go of this one")
        XCTAssertEqual(item("general", in: model)?.unread, 2)

        // Even a server that forgets what was read does not bring it back.
        await service.setIgnoresViews(true)
        pane.isActive = true
        pane.select("general")
        try await wait("reading") { !model.isUnread("general") }
        await model.refresh()
        XCTAssertFalse(model.isUnread("general"))
        pane.select("plots")
        try await service.simulate("something new", from: "marco", in: "general")
        try await wait("the message") { model.isUnread("general") }
        await model.refresh()
        XCTAssertEqual(item("general", in: model)?.unread, 1)
        XCTAssertEqual(item("general", in: model)?.news, "1 new message")

        // Marking as unread in another app still works.
        try await service.markUnread(5, in: "general")
        try await wait("the other app") { self.item("general", in: model)?.unread == 5 }
    }

    func testInbox() async throws {
        let service = SampleService()
        let (model, _) = try await ready(service)
        defer { model.stop() }
        func headings() -> [InboxHeading] { model.inboxRows().compactMap { if case .inbox(let heading) = $0 { heading } else { nil } } }
        XCTAssertEqual(model.inboxCount, 2)
        XCTAssertTrue(model.hasNews)
        await model.loadInbox()
        XCTAssertEqual(headings().map(\.kind), [.direct, .mentions])
        XCTAssertEqual(headings().map(\.title), ["Lena Hoffmann", "# general-software"])
        XCTAssertEqual(headings().map(\.note), ["1 new message", "You were mentioned · 1 other new message"])
        XCTAssertEqual(posts(model.inboxRows()).map(\.post.message), ["Do you have five minutes for the endcap plots?", "@alex could you check the build?"])

        try await service.simulate("see slide 9", from: "lena", in: "tracking", rootID: "slides")
        try await wait("the thread") { model.inboxCount == 3 }
        await model.loadInbox()
        XCTAssertEqual(headings().map(\.kind), [.direct, .mentions, .thread])
        XCTAssertEqual(posts(model.inboxRows()).suffix(2).map(\.post.message), ["Slides for today, comments welcome before 13:00.", "see slide 9"])
        XCTAssertEqual(headings().last?.source.rootID, "slides")

        model.markInboxRead("lena")
        XCTAssertEqual(headings().map(\.kind), [.mentions, .thread])
        model.markInboxRead()
        XCTAssertEqual(model.inboxCount, 0)
        XCTAssertTrue(model.inboxRows().isEmpty)
        XCTAssertTrue(model.hasNews, "Other channels still have news")
    }

    func testNotices() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        var notices: [String] = [], seen: [String] = []
        model.onNotice = { notices.append("\($0.place): \($0.title): \($0.post.message)") }
        model.onNoticeSeen = { seen.append($0) }
        try await service.simulate("hello", from: "lena", in: "lena")
        try await wait("a direct message") { notices == ["lena: Lena Hoffmann: hello"] }
        try await service.simulate("nothing for you", from: "aiko", in: "general")
        try await service.simulate("mail alex@example.com", from: "aiko", in: "general")
        try await service.simulate("@alex please look", from: "aiko", in: "general")
        try await wait("a mention") { notices.count == 2 }
        XCTAssertEqual(notices.last, "general: Aiko Tanaka in general-software: @alex please look")
        try await service.simulate("@alex cake", from: "aiko", in: "muted")
        try await service.simulate("a reply", from: "marco", in: "tracking", rootID: "slides")
        try await wait("a reply") { notices.count == 3 }
        XCTAssertEqual(notices.last, "slides: Marco Rossi replied in tracking-performance: a reply", "Muted channels stay quiet")

        // Nothing for what is on screen, and reading withdraws.
        pane.isActive = true
        pane.select("lena")
        try await wait("reading") { seen.contains("lena") }
        try await service.simulate("are you there?", from: "lena", in: "lena")
        try await wait("the message") { posts(pane.timelineRows()).last?.post.message == "are you there?" }
        try await service.setPresence(.dnd)
        try await wait("do not disturb") { model.presence == .dnd }
        try await service.simulate("@alex urgent", from: "aiko", in: "general")
        try await wait("the mention") { model.counts["general"]?.mentions == 3 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(notices.count, 3)
    }

    func testShowingOldMessages() async throws {
        let service = SampleService(history: 300)
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        pane.isActive = true
        pane.select("tracking")
        try await wait("messages") { !pane.timelineRows().isEmpty }
        func ids() -> [String] { posts(pane.timelineRows()).filter { !$0.isReply }.map(\.post.id) }
        let newest = ids().last

        pane.show("post100", in: "post100")
        try await wait("the old message") { pane.target == "post100" }
        XCTAssertNotNil(pane.excerpt)
        XCTAssertTrue(ids().contains("post100"))
        XCTAssertFalse(ids().contains(newest!))
        try await service.simulate("meanwhile", from: "aiko", in: "tracking")
        try await wait("the new message") { model.counts["tracking"]?.unread == 1 }
        XCTAssertFalse(posts(pane.timelineRows()).contains { $0.post.message == "meanwhile" })

        // Scrolling down reaches the newest messages without gaps or repeats.
        for _ in 0..<10 where pane.excerpt != nil {
            pane.loadNewer()
            try await wait("newer messages") { !pane.isLoading }
        }
        XCTAssertNil(pane.excerpt)
        let numbers = ids().compactMap { $0.hasPrefix("post") ? Int($0.dropFirst(4)) : nil }
        XCTAssertEqual(numbers, numbers.sorted())
        XCTAssertEqual(Set(numbers).count, numbers.count)
        XCTAssertEqual(Array(numbers.prefix { $0 <= 301 }), Array(numbers[0]...301))
        XCTAssertEqual(posts(pane.timelineRows()).last?.post.message, "meanwhile")
        try await wait("reading") { item("tracking", in: model)?.unread == 0 }

        pane.show("post20", in: "post20")
        try await wait("another old message") { pane.target == "post20" }
        pane.send("back here")
        XCTAssertNil(pane.excerpt, "Writing returns to the newest messages")
        XCTAssertEqual(posts(pane.timelineRows()).last?.post.message, "back here")
        pane.show("reply1", in: "slides")
        try await wait("a reply") { pane.target == "reply1" }
        XCTAssertNil(pane.excerpt)
    }

    func testSearch() async throws {
        let service = SampleService()
        let (model, _) = try await ready(service)
        defer { model.stop() }
        await model.search("pull")
        XCTAssertEqual(posts(model.searchRows()).map(\.post.id).first, "post5", "Newest first")
        XCTAssertTrue(posts(model.searchRows()).contains { $0.post.channelID == "plots" })
        await model.search("in:plots pull")
        XCTAssertEqual(posts(model.searchRows()).map(\.post.message), ["The pull width as a single page:"])
        await model.search("unicorn")
        XCTAssertTrue(model.searchRows().isEmpty)
        XCTAssertNil(model.searchFailure)
        await service.setFailsToSend(true)
        await model.search("pull")
        XCTAssertNotNil(model.searchFailure)
        await model.search("  ")
        XCTAssertNil(model.searchFailure)
    }

    func testEditingAndDeleting() async throws {
        let service = SampleService()
        let (model, pane) = try await ready(service)
        defer { model.stop() }
        var problems: [String] = []
        model.onProblem = { problems.append($0) }
        pane.isActive = true
        pane.select("tracking")
        try await wait("messages") { !pane.timelineRows().isEmpty }
        XCTAssertNil(pane.lastOwnPost(inThread: false))
        pane.send("frist")
        try await wait("sending") { pane.lastOwnPost(inThread: false) != nil }
        let post = pane.lastOwnPost(inThread: false)!
        XCTAssertFalse(posts(pane.timelineRows()).filter { $0.post.id != post.id }.contains { model.isOwn($0.post) })

        var saved = await model.edit(post, to: "first")
        XCTAssertTrue(saved)
        XCTAssertEqual(posts(pane.timelineRows()).last?.post.message, "first")
        XCTAssertNotNil(posts(pane.timelineRows()).last?.post.editedAt)
        await service.setFailsToSend(true)
        saved = await model.edit(post, to: "second")
        XCTAssertFalse(saved)
        await model.delete(post)
        XCTAssertEqual(posts(pane.timelineRows()).last?.post.message, "first")
        XCTAssertEqual(problems.count, 2)
        await service.setFailsToSend(false)
        await model.delete(post)
        XCTAssertNil(pane.lastOwnPost(inThread: false))
    }

    func testMentions() throws {
        let decoder = JSONDecoder()
        let user = try decoder.decode(MMUser.self, from: Data(#"{"id":"me","username":"alex","first_name":"Alex","last_name":"Meyer","notify_props":{"mention_keys":"tracking","channel":"true"}}"#.utf8))
        let matcher = MentionMatcher(user: user, includesAnnouncements: true), quiet = MentionMatcher(user: user, includesAnnouncements: false)
        for text in ["@alex hi", "ask @Alex.", "(@alex)", "the tracking group", "@here now"] { XCTAssertTrue(matcher.matches(text), text) }
        for text in ["alex", "@alexander", "me@alex", "@alex-b", "backtracking"] { XCTAssertFalse(matcher.matches(text), text) }
        XCTAssertFalse(quiet.matches("@here now"))
    }
}
