import AppKit
import CoreText
import Observation
import os
import ScreenCaptureKit
import SwiftUI
import Vision
import XCTest
@testable import MFlow
@testable import MFlowCore

/// A populated workspace without a network session. The same hosted view used by the app
/// draws each capture, including its AppKit views and the PDF renderer.
@MainActor
final class WorkspacePresentationTests: XCTestCase {
    func testSidebarExplainsOrdinaryUnreadMentionsThreadsAndManualMarks() {
        func activity(_ count: Int, mentions: Int = 0, replies: Int = 0, kept: Bool = false,
                      level: FollowLevel = .mentions, isDM: Bool = false) -> SidebarChannelActivity {
            SidebarChannelActivity(unread: count, mentions: mentions, threadReplies: replies,
                                   markedUnread: kept, level: level, isDM: isDM)
        }
        let ordinary = activity(3)
        XCTAssertTrue(ordinary.emphasized)
        XCTAssertEqual(ordinary.messages, 3)
        XCTAssertFalse(ordinary.showsMentionBadge)
        XCTAssertNotNil(ordinary.description)

        XCTAssertTrue(activity(3, mentions: 1).showsMentionBadge)
        XCTAssertTrue(activity(3, mentions: 1, level: .everything).showsMentionBadge)
        XCTAssertEqual(activity(3, mentions: 1).countBadge, .message)
        XCTAssertNil(activity(3, mentions: 3).countBadge)
        XCTAssertEqual(activity(3, mentions: 3, isDM: true).countBadge, .message)
        XCTAssertEqual(activity(2, mentions: 1, replies: 2).countBadge, .reply)
        XCTAssertNil(activity(2, mentions: 2, replies: 2).countBadge)
        XCTAssertFalse(activity(3, mentions: 1, isDM: true).showsMentionBadge)
        let replies = activity(0, replies: 2)
        XCTAssertTrue(replies.hasActivity)
        XCTAssertTrue(replies.emphasized)
        XCTAssertEqual(replies.threadReplies, 2)
        XCTAssertEqual(activity(3, replies: 2).messages, 3, "Legacy channel counters can already include replies")

        let manual = activity(1, kept: true)
        XCTAssertTrue(manual.markedUnread)
        XCTAssertTrue(manual.emphasized)
        XCTAssertEqual(manual.messages, activity(1).messages, "Manual and incoming unread activity share the same count pill")
        for level in [FollowLevel.quiet, .muted] {
            XCTAssertFalse(activity(3, replies: 2, level: level).hasActivity)
            XCTAssertTrue(activity(1, kept: true, level: level).emphasized)
        }
        XCTAssertTrue(activity(3, mentions: 1, level: .quiet).showsMentionBadge)
        XCTAssertFalse(activity(3, mentions: 1, level: .muted).showsMentionBadge)
        XCTAssertNil(activity(0).description)
    }

    func testUnreadBadgesDistinguishMessagesAndRepliesAtTheSameCount() throws {
        let kinds: [UnreadBadge.Kind] = [.mention, .message, .reply]
        XCTAssertEqual(Set(kinds.map(\.symbol)).count, kinds.count)
        for kind in kinds {
            XCTAssertNotNil(NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil), kind.symbol)
        }
        for scheme in [ColorScheme.light, .dark] {
            func render(_ kind: UnreadBadge.Kind, count: Int, compact: Bool = false) throws -> NSImage {
                let badge = UnreadBadge(kind, count: count, compact: compact).environment(\.colorScheme, scheme)
                return try XCTUnwrap(ImageRenderer(content: badge).nsImage)
            }
            let mention = try render(.mention, count: 1)
            let message = try render(.message, count: 1)
            let reply = try render(.reply, count: 1)
            XCTAssertEqual(message.size.height, mention.size.height, accuracy: 1)
            XCTAssertEqual(reply.size.height, mention.size.height, accuracy: 1)
            XCTAssertNotEqual(try XCTUnwrap(message.tiffRepresentation), try XCTUnwrap(reply.tiffRepresentation))
            XCTAssertGreaterThan(try render(.reply, count: 123).size.width, reply.size.width)
            let inline = try render(.reply, count: 1, compact: true)
            XCTAssertLessThan(inline.size.width, reply.size.width)
            XCTAssertLessThan(inline.size.height, reply.size.height)
        }
    }

    func testClickingAnUnreadSidebarBadgeOpensActivityWithoutSelectingTheChannel() async throws {
        let temporary = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let store = ChatStore(disk: WorkspaceDisk(root: temporary))
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: session)
        var snapshot = try PresentationFixture.snapshot()
        var fields = PresentationFixture.channel("software", "Software")
        fields["team_id"] = ""
        let channel: MMChannel = try PresentationFixture.decode(fields)
        snapshot.channels = [channel]
        snapshot.inbox?.items = []
        snapshot.inbox?.skim = [channel]
        snapshot.inbox?.memberships[channel.id]?.lastViewedAt = Date(timeIntervalSince1970: 1)
        snapshot.inbox?.hasLoadedMemberships = true
        store.apply(snapshot, client: client)
        XCTAssertEqual(store.inbox.unread(in: channel), 2)

        let controller = NSHostingController(rootView: ConversationView(store: store))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 980, height: 600))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func sidebar(_ view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap(sidebar).first
        }
        func wait(until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        }
        try await wait { (sidebar(controller.view)?.numberOfRows ?? 0) >= 4 }
        let table = try XCTUnwrap(sidebar(controller.view))
        // This workspace has a single channel and no team icon. Its count is the last row's trailing control.
        let row = table.rect(ofRow: table.numberOfRows - 1)
        let point = table.convert(NSPoint(x: row.maxX - 33, y: row.midY), to: nil)
        func activityPopover() -> NSWindow? {
            window.childWindows?.first { $0.isVisible && (310...385).contains($0.frame.width) }
        }
        XCTAssertNil(activityPopover())
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApp.postEvent(event, atStart: false)
        }
        try await wait { activityPopover() != nil }
        XCTAssertNotNil(activityPopover(), "Clicking the unread count should open the channel's activity popover")
        XCTAssertEqual(store.navigation, .inbox)
        XCTAssertEqual(store.inbox.unread(in: channel), 2)
    }

    func testSidebarSelectionSurvivesTransferOfFocusToComposer() async throws {
        let store = ChatStore()
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: session)
        store.apply(try PresentationFixture.snapshot(), client: client)
        store.select("dm")
        let controller = NSHostingController(rootView: ConversationView(store: store))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 950, height: 650))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            return view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while find(NSTableView.self, in: controller.view)?.selectedRow ?? -1 < 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let table = try XCTUnwrap(find(NSTableView.self, in: controller.view))
        let editor = try XCTUnwrap(find(NSTextView.self, in: controller.view))
        let selected = table.selectedRow
        XCTAssertGreaterThanOrEqual(selected, 0)
        XCTAssertTrue(window.makeFirstResponder(table))
        XCTAssertEqual(table.selectionHighlightStyle, .none)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertEqual(table.selectionHighlightStyle, .none)
        XCTAssertEqual(table.selectedRow, selected)
        XCTAssertEqual(store.navigation, .channel("dm"))
    }

    private func trailingToolbarFilter(in window: NSWindow) -> NSTextField? {
        func field(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(field).first
        }
        guard let trailing = window.toolbar?.visibleItems?.last?.view else { return nil }
        return field(trailing)
    }

    func testSavedSidebarShowsChannelAndDirectMessagesAcrossPages() async throws {
        let store = ChatStore()
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: session)
        var snapshot = try PresentationFixture.snapshot()
        snapshot.user = try PresentationFixture.decode(PresentationFixture.profiles["reader"]!)
        snapshot.inbox = nil
        snapshot.history = [:]
        store.apply(snapshot, client: client)
        store.navigate(.saved)

        let controller = NSHostingController(rootView: ConversationView(store: store))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 950, height: 650))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func sidebar(_ view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap(sidebar).first
        }
        // Locate the visible message rows by their author links, independent of the
        // filter bar and date headings above them.
        func authors(in view: NSView) -> [MessageLinkTrackingView] {
            if let link = view as? MessageLinkTrackingView, link.mode == .author,
               !link.visibleRect.isEmpty, link.regions.first?.url != MessageReference.author("reader").url { return [link] }
            return view.subviews.flatMap { authors(in: $0) }
        }
        func wait(until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        }
        try await wait { authors(in: controller.view).count == 2 }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(sidebar(controller.view)).selectedRow, 0)
        let links = authors(in: controller.view)
        XCTAssertEqual(Set(links.compactMap { $0.regions.first?.url }), [MessageReference.author("alex").url, MessageReference.author("lina").url])

        let field = try XCTUnwrap(trailingToolbarFilter(in: window))
        XCTAssertEqual(field.placeholderString, String(localized: "Filter saved messages"))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("saved dm", replacementRange: editor.selectedRange())
        try await wait { authors(in: controller.view).count == 1 }
        let filtered = authors(in: controller.view)
        XCTAssertEqual(filtered.compactMap { $0.regions.first?.url }, [MessageReference.author("lina").url])
        let author = try XCTUnwrap(filtered.first)
        let point = NSPoint(x: window.contentLayoutRect.midX, y: author.convert(author.bounds, to: nil).midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApp.postEvent(event, atStart: false)
        }
        try await wait { store.posts.contains { $0.id == "directone" } }
        XCTAssertEqual(store.navigation, .channel("direct"))
        XCTAssertEqual(store.jumpPostID, "directone")
        XCTAssertTrue(store.posts.contains { $0.id == "directone" })
    }

    func testThreadDirectoryPreservesFailedTeamsAndVerifiesAnOpenedThread() async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let store = ChatStore(attachments: AttachmentStore(cacheRoot: temporary.appending(path: "cache"),
                                                          supportRoot: temporary.appending(path: "support")))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        var workspace = try PresentationFixture.snapshot()
        var unavailable = PresentationFixture.channel("oldchannel", "Old channel")
        unavailable["team_id"] = "adown"
        workspace.channels.append(try PresentationFixture.decode(unavailable))
        let old: MMFollowedThread = try PresentationFixture.decode(PresentationFixture.followed("old", in: "oldchannel"))
        let stale: MMFollowedThread = try PresentationFixture.decode(PresentationFixture.followed("stale", in: "software"))
        workspace.inbox?.threads = [old.id: old, stale.id: stale]
        workspace.inbox?.threadTeams = [old.id: "adown", stale.id: "physics"]
        store.apply(workspace, client: client)

        let tracking = try XCTUnwrap(store.channels.first { $0.id == "tracking" })
        let scopedTeam = try await store.refreshThreadMembership("handbook", in: tracking)
        XCTAssertEqual(scopedTeam, "physics")
        XCTAssertTrue(store.inbox.isFollowing(thread: "handbook"))
        do {
            try await store.refreshThreadDirectory()
            XCTFail("The failing team should offer a retry")
        } catch MattermostError.http(status: 503, message: _) {}
        XCTAssertEqual(Set(store.inbox.snapshot.threads.keys), ["old", "handbook", "directroot"])
        XCTAssertEqual(store.inbox.snapshot.threadTeams, ["old": "adown", "handbook": "physics", "directroot": "physics"])
        XCTAssertEqual(store.inbox.snapshot.threads["directroot"]?.unreadReplies, 0)
    }

    func testVisibleThreadRowLoadsReplyCountBeforeSelection() async throws {
        let store = ChatStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        store.apply(try PresentationFixture.snapshot(), client: client)
        let initialRequests = PresentationProtocol.handbookDetailRequests.withLock { $0 }
        let view = InboxThreadsView(store: store, openThread: { _ in XCTFail("Unexpected navigation") })
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 720, height: 480))
        window.orderFront(nil)
        defer { window.close() }

        let deadline = ContinuousClock.now + .seconds(3)
        while PresentationProtocol.handbookDetailRequests.withLock({ $0 }) == initialRequests, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(PresentationProtocol.handbookDetailRequests.withLock { $0 }, initialRequests,
                             "The visible row should request its reply count before selection")
    }

    func testUpInEmptyComposerEditsLatestOwnMessageInItsConversation() async throws {
        let store = ChatStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        let fixture = try PresentationFixture.snapshot()
        store.apply(fixture, client: client)
        store.select("tracking")
        var posts = try XCTUnwrap(fixture.history["tracking"])
        let laterReply: MMPost = try PresentationFixture.decode(PresentationFixture.post(
            "myreply", fixture.user.id, "Reply elsewhere", 30, root: "handbook"))
        posts.append(laterReply)
        let composer = ChannelComposer(store: store, key: "tracking", channelID: "tracking", rootID: nil,
                                       placeholder: "Message", text: Binding(get: { store.draftText(in: "tracking") },
                                                                            set: { store.setDraftText($0, in: "tracking") }),
                                       isSending: false, send: { XCTFail("Editing must not send a new message") }, latestPosts: posts)
        let window = NSWindow(contentViewController: NSHostingController(rootView: composer))
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 540, height: 90))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        let ready = ContinuousClock.now + .seconds(3)
        while !(window.firstResponder is NSTextView), ContinuousClock.now < ready {
            try await Task.sleep(for: .milliseconds(20))
        }
        func press(_ key: UInt16, _ text: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil,
                                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: key))
            window.sendEvent(event)
        }
        func wait(line: UInt = #line, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
            XCTAssertTrue(condition(), line: line)
        }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let original = try XCTUnwrap(posts.first { $0.id == "ready" }?.message)
        for save in [false, true] {
            store.setDraftText("", in: "tracking")
            try await wait { editor.string.isEmpty }
            try press(126, "\u{f700}")
            try await wait { editor.string == original }
            XCTAssertNil(window.attachedSheet)
            XCTAssertTrue(window.firstResponder === editor)
            editor.insertText("Corrected message", replacementRange: NSRange(location: 0, length: (original as NSString).length))
            XCTAssertEqual(store.draftText(in: "tracking"), "")
            // A normal draft written in a second window must survive both Cancel and Save.
            store.setDraftText("Another draft", in: "tracking")
            if save { try press(36, "\r") } else { try press(53, "\u{1b}") }
            try await wait { editor.string == "Another draft" }
            XCTAssertEqual(store.posts.first { $0.id == "ready" }?.message, save ? "Corrected message" : original)
        }
    }

    func testInlineReplyKeepsItsHeightOnConfirmation() throws {
        let store = ChatStore()
        let fixture = try PresentationFixture.snapshot()
        let item = try XCTUnwrap(fixture.inbox?.items.first)
        let inbox = InboxView(store: store, open: { _ in })
        let text = String(repeating: "A reply that wraps across lines. ", count: 4)
        let entry = QueuedMessage(id: "draft", channelID: item.channel.id, rootID: nil, text: text, files: [], uploadedIDs: [])
        let pending = entry.pendingPost(userID: fixture.user.id)
        let sent: MMPost = try PresentationFixture.decode(PresentationFixture.post("sent", fixture.user.id, text, 3, in: item.channel.id))
        for grouped in [false, true] {
            func height(_ post: MMPost, pending: QueuedMessage?) -> CGFloat {
                let row = inbox.message(post, context: [], item: item, grouped: grouped, pending: pending, sending: pending != nil)
                return NSHostingView(rootView: row.frame(width: 285).fixedSize(horizontal: false, vertical: true)).fittingSize.height
            }
            let before = height(pending, pending: entry)
            XCTAssertGreaterThan(before, 32)
            XCTAssertEqual(before, height(sent, pending: nil), accuracy: 0.5)
        }
    }

    func testInboxReplyEditsInPlaceAndReturnsToTheUnreadItem() async throws {
        let store = ChatStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        var fixture = try PresentationFixture.snapshot()
        let channel = try XCTUnwrap(fixture.channels.first { $0.id == "software" })
        let mention: MMPost = try PresentationFixture.decode(PresentationFixture.post("mention", "alex", "Hello @sam", 3, in: channel.id))
        let item = InboxItem(channel: channel, kind: .mentions, posts: [mention], root: nil, omittedCount: 0)
        fixture.inbox?.items = [item]
        store.apply(fixture, client: client)
        let controller = NSHostingController(rootView: InboxView(store: store, open: { _ in }))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 800, height: 520))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func replyField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.placeholderString?.hasPrefix("Reply to") == true { return field }
            return view.subviews.lazy.compactMap { replyField(in: $0) }.first
        }
        func wait(line: UInt = #line, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
            XCTAssertTrue(condition(), "Responder \(String(describing: window.firstResponder)); reply field \(replyField(in: controller.view)?.stringValue ?? "missing")", line: line)
        }
        func press(_ code: UInt16, _ text: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(replyField(in: controller.view))
        try press(15, "r")
        try await wait { replyField(in: controller.view) != nil }
        XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(replyField(in: controller.view))))
        try press(126, "\u{f700}")
        try await wait { (window.firstResponder as? NSTextView)?.string == "Software support" }
        XCTAssertNil(window.attachedSheet)
        store.setDraftText("Reply in progress", in: channel.id)
        try press(53, "\u{1b}")
        try await wait { (window.firstResponder as? NSTextView)?.string == "Reply in progress" }
        XCTAssertEqual(store.inbox.items.map(\.id), [item.id])
    }

    func testPresentationProfileRequestsForHoveredAuthors() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        for id in PresentationFixture.profiles.keys {
            let users = try await client.users(ids: [id])
            XCTAssertEqual(Array(users.keys), [id])
            do {
                _ = try await client.profileImage(userID: id)
                XCTFail("Fixture authors have no profile image")
            } catch MattermostError.http(status: 404, message: _) {}
        }
    }

    func testSignedInWorkspacePresentation() async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let attachments = AttachmentStore(cacheRoot: temporary.appending(path: "cache"), supportRoot: temporary.appending(path: "support"))
        let store = ChatStore(attachments: attachments)
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: session)
        let snapshot = try PresentationFixture.snapshot()
        store.apply(snapshot, client: client)
        for entry in attachments.records.values {
            let source = temporary.appending(path: entry.file.name)
            if entry.file.isPDF {
                try Self.writeReport(source, pages: ["slides", "review"].contains(entry.id) ? 4 : 1)
            } else if entry.file.isImage {
                try Self.writeMap(source)
            } else {
                try "run,entries,mean_residual\n4200,1032,0.04\n4202,1005,0.09\n".write(to: source, atomically: true, encoding: .utf8)
            }
            try await attachments.importLocal(source, as: entry.file)
        }
        XCTAssertEqual(store.inbox.totalUnread, 5)
        XCTAssertEqual(attachments.info(for: try XCTUnwrap(attachments.records["slides"]?.file))?.pageCount, 4)

        let controller = NSHostingController(rootView: ConversationView(store: store))
        let window = NSWindow(contentViewController: controller)
        window.title = "MFlow"
        window.setContentSize(NSSize(width: 1330, height: 830))
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        try await capture("inbox", window: window)
        store.navigate(.saved)
        try await capture("saved", window: window)
        store.navigate(.threads)
        window.setContentSize(.init(width: 720, height: 520))
        try await capture("threads", window: window)
        XCTAssertEqual(trailingToolbarFilter(in: window)?.placeholderString, String(localized: "Filter threads"))
        store.select("tracking")
        // A new view hierarchy models restoring a window at a specific thread.
        window.contentViewController = NSHostingController(rootView: ConversationView(store: store, threadID: "handbook").id("thread"))
        window.setContentSize(NSSize(width: 1330, height: 830))
        try await capture("channel-thread", window: window)
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture("channel-dark", window: window)
        window.appearance = NSAppearance(named: .aqua)
        store.navigate(.files)
        window.contentViewController = NSHostingController(rootView: ConversationView(store: store, fileID: "plot").id("library"))
        window.setContentSize(NSSize(width: 1330, height: 830))
        try await capture("files", window: window)
        let info = try XCTUnwrap(window.childWindows?.first { $0.isVisible && (310...365).contains($0.frame.width) },
                                 "A file opened directly should display its details in a popover")
        try await capture("file-info", window: info)
        store.navigate(.inbox)
        NotificationCenter.default.post(name: .mflowShowJumpPalette, object: nil)
        try await capture("jump", window: window)

        window.contentViewController = NSHostingController(rootView: InboxSettingsView(workspace: store))
        window.title = "Inbox Settings"
        window.setContentSize(NSSize(width: 620, height: 540))
        try await capture("inbox-settings", window: window)

        // Use the same popover and content as the menu bar item, anchored on the test window.
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.contentViewController = NSHostingController(rootView: StatusInbox(store: store, integration: WorkspaceIntegration.shared))
        let anchor = try XCTUnwrap(window.contentView)
        popover.show(relativeTo: NSRect(x: 15, y: 20, width: 24, height: 22), of: anchor, preferredEdge: .maxY)
        defer { popover.close() }
        try await capture("menu-bar-inbox", window: try XCTUnwrap(popover.contentViewController?.view.window))
    }

    func testConversationAndThreadWindowsKeepTheirDestinationsAndShareMatchingDrafts() async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let store = ChatStore(attachments: AttachmentStore(cacheRoot: temporary.appending(path: "cache"),
                                                          supportRoot: temporary.appending(path: "support")))
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: session)
        var snapshot = try PresentationFixture.snapshot()
        snapshot.inbox?.items.removeAll { $0.kind != .direct }
        snapshot.history["software"] = try PresentationFixture.decode([PresentationFixture.post(
            "supportroot", "sam", "Software support", 1, in: "software"
        )])
        store.apply(snapshot, client: client)
        store.setDraftText("Main channel draft", in: "software")
        store.setDraftText("Original reply", in: "software:supportroot")

        var windows: [NSWindow] = []
        func host<V: View>(_ view: V) -> NSWindow {
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 1250, height: 640))
            window.orderFront(nil)
            windows.append(window)
            return window
        }
        defer { for window in windows { window.close() } }
        let integration = WorkspaceIntegration()
        let main = host(PrimaryWindowRouteHost(store: store, integration: integration))
        let channel = host(WorkspaceSecondaryView(store: store, route: .channel("software")))
        let dm = host(WorkspaceSecondaryView(store: store, route: .channel("dm")))
        let earlierReply = MMPost(pendingID: "reply", channelID: "software", userID: "sam", message: "Existing reply",
                                  rootID: "supportroot", createdAt: .now)
        let thread = host(WorkspaceSecondaryView(store: store, route: .thread(containing: earlierReply)))
        let scene = WindowRouteFixture(.thread(channelID: "software", rootID: "releasecheck"))
        let otherThread = host(WindowRouteHost(store: store, scene: scene))
        func composers(in window: NSWindow) -> [NSTextView] {
            func collect(_ view: NSView) -> [NSTextView] {
                if let editor = view as? NSTextView, editor.isEditable, !editor.isFieldEditor { return [editor] }
                return view.subviews.flatMap { collect($0) }
            }
            return window.contentView.map { collect($0) } ?? []
        }
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        }
        try await waitFor { windows.dropFirst().allSatisfy { !composers(in: $0).isEmpty } }
        XCTAssertEqual(store.navigation, .inbox)
        XCTAssertTrue(composers(in: main).isEmpty)
        integration.pendingRoute = PendingRoute(route: .thread(containing: earlierReply))
        try await waitFor { composers(in: main).count == 2 && windows.dropFirst().allSatisfy { !composers(in: $0).isEmpty } }
        XCTAssertNil(integration.pendingRoute, "The main window should consume the thread link after opening its inspector")
        XCTAssertEqual(store.jumpPostID, "supportroot")
        let channelLabel = "Message # software-support"
        let replyLabel = "Reply in thread…"
        try await waitFor {
            (main.firstResponder as? NSTextView)?.accessibilityLabel() == replyLabel &&
            (channel.firstResponder as? NSTextView)?.accessibilityLabel() == channelLabel &&
            (dm.firstResponder as? NSTextView)?.accessibilityLabel() == "Message Alex Chen"
        }
        XCTAssertEqual((main.firstResponder as? NSTextView)?.accessibilityLabel(), replyLabel)
        XCTAssertEqual((channel.firstResponder as? NSTextView)?.accessibilityLabel(), channelLabel)
        XCTAssertEqual((dm.firstResponder as? NSTextView)?.accessibilityLabel(), "Message Alex Chen",
                       "Unexpected DM first responder: \(String(describing: dm.firstResponder))")
        XCTAssertEqual(Set(composers(in: main).compactMap { $0.accessibilityLabel() }), [channelLabel, replyLabel])
        XCTAssertEqual(composers(in: channel).map { $0.accessibilityLabel() }, [channelLabel])
        XCTAssertEqual(composers(in: dm).map { $0.accessibilityLabel() }, ["Message Alex Chen"])
        // At this width a timeline with an inspector would have two editors in each window.
        XCTAssertEqual(composers(in: thread).map { $0.accessibilityLabel() }, [replyLabel])
        XCTAssertEqual(composers(in: otherThread).map { $0.accessibilityLabel() }, [replyLabel])

        func replaceText(in window: NSWindow, with value: String) throws {
            let editor = try XCTUnwrap(composers(in: window).first)
            editor.insertText(value, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        }
        XCTAssertEqual(composers(in: thread).first?.string, "Original reply")
        XCTAssertEqual(composers(in: channel).first?.string, "Main channel draft")
        try replaceText(in: dm, with: "Private reply")
        try replaceText(in: thread, with: "Thread draft from pop-out")
        try replaceText(in: otherThread, with: "Different root")
        try replaceText(in: channel, with: "Channel draft from pop-out")
        let expectedMain = Set(["Channel draft from pop-out", "Thread draft from pop-out"])
        try await waitFor { Set(composers(in: main).map(\.string)) == expectedMain }
        XCTAssertEqual(Set(composers(in: main).map(\.string)), expectedMain)
        XCTAssertEqual(store.draftText(in: "dm"), "Private reply")
        let replyEditor = try XCTUnwrap(composers(in: thread).first)
        let send = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: thread.windowNumber, context: nil, characters: "\r",
                                                  charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        replyEditor.keyDown(with: send)
        try await waitFor { store.posts.contains { $0.id == "postedreply" } }
        let posted = try XCTUnwrap(store.posts.first { $0.id == "postedreply" })
        XCTAssertEqual(posted.channelID, "software")
        XCTAssertEqual(posted.rootID, "supportroot")
        XCTAssertEqual(posted.message, "Thread draft from pop-out")
        XCTAssertEqual(store.draftText(in: "software:supportroot"), "")
        XCTAssertEqual(store.draftText(in: "software:releasecheck"), "Different root")
        XCTAssertEqual(store.draftText(in: "software"), "Channel draft from pop-out")

        // SwiftUI restores or retargets the scene value. A different thread in the same
        // channel must replace its transcript and composer even without another live event.
        store.setDraftText("Continue on the first root", in: "software:supportroot")
        scene.route = .thread(containing: earlierReply)
        try await waitFor { composers(in: otherThread).first?.string == "Continue on the first root" }
        XCTAssertEqual(composers(in: otherThread).first?.string, "Continue on the first root")
        scene.route = .inbox
        otherThread.makeKeyAndOrderFront(nil)
        // Removing the thread editor can precede installation of the selected Inbox item's key handler.
        try await waitFor {
            otherThread.title == "Inbox" && visibleText(in: otherThread).contains("Are you joining the tracking review this afternoon?")
                && composers(in: otherThread).isEmpty
        }
        XCTAssertTrue(visibleText(in: otherThread).contains("Are you joining the tracking review this afternoon?"))
        let openItem = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                      windowNumber: otherThread.windowNumber, context: nil, characters: "\u{f703}",
                                                      charactersIgnoringModifiers: "\u{f703}", isARepeat: false, keyCode: 124))
        otherThread.sendEvent(openItem)
        let firstDirectMessage = JumpRoute.message(channelID: "direct", postID: "directone")
        try await waitFor { scene.route == firstDirectMessage }
        XCTAssertEqual(scene.route, firstDirectMessage, "Navigation inside the pop-out must update the scene value")
        XCTAssertEqual(store.selectedID, "software")
        XCTAssertEqual(store.navigation, .channel("software"))

        integration.pendingRoute = PendingRoute(route: .channel("dm"))
        try await waitFor { composers(in: main).map { $0.accessibilityLabel() } == ["Message Alex Chen"] }
        XCTAssertNil(integration.pendingRoute)
        XCTAssertEqual(store.navigation, .channel("dm"))
        XCTAssertEqual(composers(in: main).first?.string, "Private reply")
        XCTAssertEqual(composers(in: dm).first?.string, "Private reply")
        XCTAssertEqual(composers(in: thread).first?.string, "Continue on the first root")
        XCTAssertEqual(scene.route, firstDirectMessage)
    }

    func testOpeningLongChannelUsesReadBoundaryOrLatest() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let disk = WorkspaceDisk(root: directory.appending(path: "workspace"))
        defer {
            try? disk.remove("sam")
            try? FileManager.default.removeItem(at: directory)
        }
        let store = ChatStore(disk: disk,
                              attachments: AttachmentStore(cacheRoot: directory.appending(path: "cache"),
                                                           supportRoot: directory.appending(path: "support")))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        var snapshot = try PresentationFixture.snapshot()
        let channel = try XCTUnwrap(snapshot.channels.first { $0.id == "dm" })
        snapshot.history[channel.id] = try PresentationFixture.decode((0..<80).map { i in
            var post = PresentationFixture.post("message-\(i)", i.isMultiple(of: 2) ? "sam" : "alex", "Message \(i)", i, in: channel.id)
            if (60...64).contains(i) { post["type"] = i.isMultiple(of: 2) ? "system_leave_team" : "system_join_channel" }
            return post
        })
        func transcript(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > 1000 { return scroll }
            return view.subviews.lazy.compactMap { transcript($0) }.first
        }
        func messageView(_ text: String, in view: NSView) -> NSView? {
            let value = view.accessibilityValue()
            if (value as? String) == text || (value as? NSAttributedString)?.string == text || view.accessibilityLabel() == text { return view }
            return view.subviews.lazy.compactMap { messageView(text, in: $0) }.first
        }
        for (minute, target) in [(32, nil), (77, nil), (0, nil), (59, nil), (32, 63), (80, nil)] as [(Int, Int?)] {
            if minute == 80 {
                // The channel is caught up, but a followed thread has an older cached root.
                var followed = PresentationFixture.followed("message-20", in: channel.id)
                followed["unread_replies"] = 1
                followed["last_reply_at"] = PresentationFixture.base + 81 * 60_000
                snapshot.inbox?.threads["message-20"] = try PresentationFixture.decode(followed)
            }
            let timestamp = minute == 0 ? 0 : PresentationFixture.base + minute * 60_000
            snapshot.inbox?.memberships[channel.id]?.lastViewedAt = Date(timeIntervalSince1970: Double(timestamp) / 1000)
            store.apply(snapshot, client: client)
            store.select(channel.id)
            let controller = NSHostingController(rootView: ChannelScreen(store: store, channel: channel, independent: false,
                                                                       targetPostID: target.map { "message-\($0)" })
                .environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            window.setContentSize(.init(width: 700, height: 440))
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(400))
            controller.view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let scroll = try XCTUnwrap(transcript(controller.view))
            let document = try XCTUnwrap(scroll.documentView)
            let visible = scroll.documentVisibleRect
            let fraction = visible.minY / (document.frame.height - visible.height)
            if minute == 59 {
                XCTAssertNil(messageView("Message 60", in: document))
                let next = try XCTUnwrap(messageView("Message 65", in: document))
                let dividerHeight = NSHostingView(rootView: UnreadMessagesDivider()).fittingSize.height
                let nextOffset = document.convert(next.bounds, from: next).minY - visible.minY
                XCTAssertGreaterThan(nextOffset, dividerHeight)
                XCTAssertLessThan(nextOffset, dividerHeight + 85)
                // The disclosure is the first control below the unread divider.
                let point = document.convert(CGPoint(x: visible.minX + 75, y: visible.minY + dividerHeight + 10), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                    NSApp.postEvent(event, atStart: false)
                }
                let deadline = ContinuousClock.now + .seconds(2)
                while messageView("Message 60", in: document) == nil, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
            } else if target != nil { XCTAssertGreaterThan(fraction, 0.65, "Expected the linked membership notice") }
            else if minute == 32 { XCTAssertTrue((0.3...0.6).contains(fraction), "Expected the unread boundary, got \(fraction)") }
            else if minute != 80 { XCTAssertGreaterThan(fraction, 0.95) }
            let index = target ?? (minute == 80 ? 20 : minute == 0 ? 79 : minute + 1)
            let row = try XCTUnwrap(messageView("Message \(index)", in: document), "Missing message \(index) after opening at \(minute)")
            let frame = document.convert(row.bounds, from: row)
            XCTAssertTrue(visible.intersects(frame), "Expected message \(index) on screen")
            if minute == 0 {
                // Reaching the top of the initial window should reveal older cached
                // messages without waiting for the network or a second click.
                let initialHeight = document.frame.height
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
                let deadline = ContinuousClock.now + .seconds(2)
                while document.frame.height <= initialHeight * 1.3, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertGreaterThan(document.frame.height, initialHeight * 1.3)
                // Let the anchor move to its new position before scrolling again.
                while scroll.documentVisibleRect.minY < 100, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 100)
                while messageView("Message 0", in: document) == nil, ContinuousClock.now < deadline {
                    scroll.contentView.scroll(to: .zero)
                    scroll.reflectScrolledClipView(scroll.contentView)
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertNotNil(messageView("Message 0", in: document), "The oldest cached row should be reachable")
            }
            if minute == 32 && target == nil {
                XCTAssertLessThan(frame.minY - visible.minY, 100, "The first unread row should start just below the marker at the top")
                // This restored workspace is offline. The pending send still belongs at the visible end.
                let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
                let text = "Sent while reading older messages"
                editor.insertText(text, replacementRange: editor.selectedRange())
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
                editor.keyDown(with: event)
                let deadline = ContinuousClock.now + .seconds(2)
                func queuedVisible() -> Bool {
                    guard let view = messageView(text, in: document) else { return false }
                    return scroll.documentVisibleRect.intersects(document.convert(view.bounds, from: view))
                        && scroll.documentVisibleRect.maxY >= document.frame.height - 12
                }
                while !queuedVisible(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
                XCTAssertEqual(store.queuedMessages.last?.text, text)
                XCTAssertTrue(queuedVisible())
            }
        }
    }

    func testConsecutiveAuthorsGroupAcrossTimeGapsWithinTheSameDayAndConversation() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        func post(_ hour: Int, by author: String = "alex", root: String? = nil) -> MMPost {
            MMPost(pendingID: UUID().uuidString, channelID: "channel", userID: author, message: "Post", rootID: root,
                   createdAt: Date(timeIntervalSince1970: Double(hour) * 3600))
        }
        let earlier = post(3)
        XCTAssertTrue(post(7).groups(with: earlier, calendar: calendar))
        XCTAssertFalse(post(25).groups(with: earlier, calendar: calendar))
        XCTAssertFalse(post(7, by: "sam").groups(with: earlier, calendar: calendar))
        XCTAssertFalse(post(7, root: earlier.id).groups(with: earlier, calendar: calendar))
        XCTAssertTrue(post(8, root: earlier.id).groups(with: post(7, root: earlier.id), calendar: calendar))
    }

    func testConversationToolbarReplacesActionsWhenSwitchingDestinations() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldTranscriptProtocol.self, PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        let store = ChatStore()
        store.apply(try PresentationFixture.snapshot(directName: "sam__lina"), client: client)
        HeldTranscriptProtocol.hold()
        let root = ConversationView(store: store)
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.styleMask.insert(.fullSizeContentView)
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 1320, height: 610))
        window.makeKeyAndOrderFront(nil)
        defer { HeldTranscriptProtocol.finish(); window.close() }
        func hoverSurface(in view: NSView) -> ConversationHoverSurface? {
            if let surface = view as? ConversationHoverSurface { return surface }
            return view.subviews.lazy.compactMap { hoverSurface(in: $0) }.first
        }
        let chatActions = ["Inbox", "Thread Layout", "Pinned Messages", "Search", "Files", "Read Status", "Open in New Window"]
        for route: WorkspaceDestination in [.inbox, .channel("direct"), .channel("software"), .channel("dm"), .inbox, .channel("direct")] {
            store.navigate(route)
            let reload = Task { if case .channel = route { await store.reloadPosts() } }
            defer { reload.cancel() }
            let inbox = route == .inbox
            // Inspect intermediate display frames while the latest page for "software" is suspended.
            for _ in 0..<16 {
                try await Task.sleep(for: .milliseconds(16))
                let labels = window.toolbar?.items.map(\.label) ?? []
                let actions = labels.filter { chatActions.contains($0) || $0 == "Mark Inbox as Read" }
                XCTAssertEqual(actions.count, Set(actions).count, "Repeated actions while switching to \(route): \(actions)")
                XCTAssertFalse(actions.contains("Pinned Messages") && actions.contains("Mark Inbox as Read"))
            }
            let labels = window.toolbar?.items.map(\.label) ?? []
            XCTAssertEqual(labels.filter { $0 == "Mark Inbox as Read" }.count, inbox ? 1 : 0)
            if case let .channel(id) = route, let channel = store.channel(withID: id) {
                XCTAssertEqual(window.title, (channel.isDM ? "" : "# ") + channel.workspaceTitle)
                let inboxView = try XCTUnwrap(window.toolbar?.items.first { $0.label == "Inbox" }?.view)
                let surface = try XCTUnwrap(hoverSurface(in: inboxView))
                XCTAssertEqual(surface.enabled, !channel.isDM, "Inbox rules should be editable only for channels")
                let open = try XCTUnwrap(window.toolbar?.visibleItems?.first { $0.label == "Open in New Window" }?.view)
                let trailingGap = window.frame.width - open.convert(open.bounds, to: nil).maxX
                XCTAssertLessThan(trailingGap, 40, "Actions should stay at the trailing edge on \(route)")
            }
            for action in chatActions {
                XCTAssertEqual(labels.filter { $0 == action }.count, inbox ? 0 : 1, "Unexpected toolbar on \(route): \(labels)")
            }
        }
        XCTAssertGreaterThan(HeldTranscriptProtocol.state.withLock { $0.count }, 0)
    }

    func testToolbarHighlightsOnlyTheItemUnderThePointer() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        let store = ChatStore()
        store.apply(try PresentationFixture.snapshot(), client: client)
        store.select("direct")
        let window = NSWindow(contentViewController: NSHostingController(rootView: ConversationView(store: store)))
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.setContentSize(.init(width: 1200, height: 420))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        let deadline = ContinuousClock.now + .seconds(2)
        while window.toolbar?.items.first(where: { $0.label == "Search" })?.view == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        func surfaces(in view: NSView) -> [ConversationHoverSurface] {
            (view as? ConversationHoverSurface).map { [$0] } ?? view.subviews.flatMap { surfaces(in: $0) }
        }
        func surface(for label: String) throws -> ConversationHoverSurface {
            let item = try XCTUnwrap(window.toolbar?.items.first { $0.label == label })
            let view = try XCTUnwrap(item.view)
            return try XCTUnwrap(surfaces(in: view).first, "Missing hover surface on \(label) (\(item.itemIdentifier.rawValue))")
        }
        window.layoutIfNeeded()
        let search = try surface(for: "Search"), pins = try surface(for: "Pinned Messages"), menu = try surface(for: "Read Status")
        func drawnAlpha(_ surface: ConversationHoverSurface, at point: CGPoint) throws -> CGFloat {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(surface.bounds.width)),
                pixelsHigh: Int(ceil(surface.bounds.height)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            NSColor.clear.setFill()
            surface.bounds.fill(using: .copy)
            surface.draw(surface.bounds)
            return try XCTUnwrap(bitmap.colorAt(x: Int(point.x), y: Int(point.y))).alphaComponent
        }
        let searchPoint = CGPoint(x: search.bounds.midX, y: search.bounds.midY)
        let menuItem = try XCTUnwrap(window.toolbar?.items.first { $0.label == "Read Status" }?.view)
        let menuPoint = menu.convert(CGPoint(x: menuItem.bounds.maxX - 9, y: menuItem.bounds.midY), from: menuItem)
        func move(to point: CGPoint) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
            // Exercise the app's local monitor without yielding to unrelated pointer events.
            NSApp.sendEvent(event)
        }
        try move(to: search.convert(searchPoint, to: nil))
        XCTAssertTrue(search.hovered, "Movement should reach the Search control inside the window toolbar")
        XCTAssertFalse(pins.hovered)
        XCTAssertGreaterThan(try drawnAlpha(search, at: searchPoint), 0.05)
        XCTAssertEqual(try drawnAlpha(search, at: .zero), 0)
        XCTAssertNil(search.hitTest(try XCTUnwrap(search.superview).convert(searchPoint, from: search)))
        try move(to: menu.convert(menuPoint, to: nil))
        XCTAssertTrue(menu.hovered, "Moving onto the menu disclosure arrow should highlight it")
        XCTAssertFalse(search.hovered)
        XCTAssertGreaterThan(try drawnAlpha(menu, at: menuPoint), 0.05)
        XCTAssertEqual(try drawnAlpha(search, at: searchPoint), 0)
    }

    func testPinsInspectorKeepsComposerAtBottomAcrossToolbarToggles() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        let store = ChatStore()
        let snapshot = try PresentationFixture.snapshot()
        store.apply(snapshot, client: client)
        store.select("direct")
        let controller = NSHostingController(rootView: ConversationView(store: store).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 1320, height: 610))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        func click(_ point: NSPoint) -> Bool {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return false }
                NSApp.postEvent(event, atStart: false)
            }
            return true
        }
        func pressPins() -> Bool {
            guard let view = window.toolbar?.items.first(where: { $0.label == "Pinned Messages" })?.view else { return false }
            return click(view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil))
        }
        func composerFrame(_ name: String = "Message Lina Rossi") -> CGRect? {
            guard let editor = descendants(controller.view).compactMap({ $0 as? NSTextView })
                .first(where: { $0.isEditable && $0.accessibilityLabel() == name }) else { return nil }
            return editor.convert(editor.bounds, to: nil)
        }
        func hasVisible(_ string: String) -> Bool {
            descendants(controller.view).contains {
                !$0.isHiddenOrHasHiddenAncestor && ($0.accessibilityLabel() == string || $0.accessibilityValue() as? String == string
                    || ($0.accessibilityValue() as? NSAttributedString)?.string == string)
            }
        }
        func wait(for condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        }
        try await wait { composerFrame() != nil }
        let wide = try XCTUnwrap(composerFrame()).width
        var openedWidth: CGFloat?
        for open in [true, false, true, false] {
            XCTAssertTrue(pressPins(), "Missing Pins action in \(window.toolbar?.items.map(\.label) ?? [])")
            try await wait { composerFrame().map { open ? wide - $0.width > 270 : abs(wide - $0.width) < 3 } == true }
            let frame = try XCTUnwrap(composerFrame())
            if open {
                XCTAssertTrue((270...525).contains(wide - frame.width), "Expected a visible inspector, channel width is \(frame.width) of \(wide)")
                if let openedWidth { XCTAssertEqual(frame.width, openedWidth, accuracy: 2) }
                openedWidth = frame.width
            } else { XCTAssertEqual(frame.width, wide, accuracy: 2) }
            XCTAssertGreaterThan(frame.minY, 0)
            XCTAssertLessThan(frame.minY, 80, "The composer should stay next to the bottom edge")
            XCTAssertTrue(hasVisible("Are you joining the tracking review this afternoon?"), "The channel transcript should stay visible")
        }
        store.select("dm")
        await store.reloadPosts()
        let prompt = "Message Alex Chen"
        try await wait { composerFrame(prompt) != nil }
        XCTAssertTrue(pressPins())
        try await wait { composerFrame(prompt).map { wide - $0.width > 270 } == true }
        XCTAssertGreaterThan(wide - (try XCTUnwrap(composerFrame(prompt))).width, 270)
        try await capture("empty-pins", window: window)
        // The empty inspector's close button stays in its top trailing corner.
        let bounds = window.contentLayoutRect
        XCTAssertTrue(click(NSPoint(x: bounds.maxX - 21, y: bounds.maxY - 18)))
        try await wait { composerFrame(prompt).map { abs(wide - $0.width) < 3 } == true }
        XCTAssertEqual((try XCTUnwrap(composerFrame(prompt))).width, wide, accuracy: 3)
    }

    private func visibleReplyViewport(_ text: String, in view: NSView) -> CGRect? {
        let value = view.accessibilityValue()
        if (value as? String ?? (value as? NSAttributedString)?.string) == text,
           let scroll = view.enclosingScrollView, let document = scroll.documentView,
           scroll.documentVisibleRect.intersects(document.convert(view.bounds, from: view)) {
            return scroll.convert(scroll.bounds, to: nil)
        }
        return view.subviews.lazy.compactMap { self.visibleReplyViewport(text, in: $0) }.first
    }

    func testOpeningUnreadChannelsIdentifiesThePostAndJumpsToAnOlderThreadReply() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        let store = ChatStore()
        var snapshot = try PresentationFixture.snapshot()
        let direct = try XCTUnwrap(snapshot.channels.first { $0.id == "direct" })
        let post: MMPost = try PresentationFixture.decode(PresentationFixture.post("privatehello", "lina", "Hello", 2, in: direct.id))
        snapshot.history[direct.id] = [post]
        snapshot.inbox?.hasLoadedMemberships = true
        snapshot.inbox?.items = [InboxItem(channel: direct, kind: .direct, posts: [post], root: nil, omittedCount: 0)]
        var followed = PresentationFixture.followed(post.id, in: direct.id)
        followed["post"] = PresentationFixture.post(post.id, "lina", "Hello", 2, in: direct.id)
        followed["last_reply_at"] = PresentationFixture.base + 3 * 60_000
        followed["unread_replies"] = 1
        snapshot.inbox?.threads[post.id] = try PresentationFixture.decode(followed)
        snapshot.inbox?.memberships[direct.id]?.lastViewedAt = post.createdAt.addingTimeInterval(-60)
        snapshot.inbox?.memberships["software"]?.lastViewedAt = Date(timeIntervalSince1970: Double(PresentationFixture.base) / 1000 - 69 * 60)
        store.apply(snapshot, client: client)
        let controller = NSHostingController(rootView: ConversationView(store: store).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 1250, height: 560))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        // SwiftUI draws the small badges into its hosting view. Read the rendered text and
        // use its real position for the click, just as someone looking at the channel would.
        func renderedLines() async throws -> [(text: String, frame: CGRect)] {
            try await Task.sleep(for: .milliseconds(100))
            let view = try XCTUnwrap(window.contentView?.superview)
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let image = try XCTUnwrap(bitmap.cgImage)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0.005
            try VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { observation in
                guard let line = observation.topCandidates(1).first else { return nil }
                let box = observation.boundingBox
                return (line.string, CGRect(x: box.minX * view.bounds.width, y: box.minY * view.bounds.height,
                                            width: box.width * view.bounds.width, height: box.height * view.bounds.height))
            }
        }
        func lines(containing expected: String) async throws -> [(text: String, frame: CGRect)] {
            let end = ContinuousClock.now + .seconds(4)
            var lines = try await renderedLines()
            while !lines.contains(where: { $0.text.contains(expected) }), ContinuousClock.now < end {
                lines = try await renderedLines()
            }
            return lines
        }
        store.navigate(.channel(direct.id))
        await store.reloadPosts()
        let directLines = try await lines(containing: "New messages").filter { $0.frame.midX > 260 }
        XCTAssertTrue(directLines.contains { $0.text.contains("New messages") })
        XCTAssertTrue(directLines.contains { $0.text.contains("Hello") })
        XCTAssertTrue(directLines.contains { $0.text.contains("1 reply") }, "A loaded thread stays accessible on its parent message")
        XCTAssertFalse(directLines.contains { $0.text.contains("Unread") }, "The divider and thread chip already identify the new activity")

        store.navigate(.channel("software"))
        await store.reloadPosts()
        XCTAssertFalse(store.posts.contains { $0.id == "longroot" || $0.id == "early-2" })
        let before = try await lines(containing: "Earlier reply 2")
        XCTAssertTrue(before.contains { $0.text.contains("Unread reply") }, "Missing unread reply heading: " + before.map(\.text).joined(separator: " / "))
        let preview = try XCTUnwrap(before.first { $0.text.contains("Earlier reply 2") }, "Missing the unread reply preview: " + before.map(\.text).joined(separator: " / "))
        // OCR can group the clickable author and message together. Aim at the end of the message.
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: preview.frame.maxX - 10, y: preview.frame.midY),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApp.postEvent(event, atStart: false)
        }
        // The pane can resize as the thread opens. Check the exact message in its
        // scroll view and use that viewport for the rendered SwiftUI divider.
        let end = ContinuousClock.now + .seconds(4)
        var after = try await renderedLines()
        func showsDivider() -> Bool {
            guard let viewport = visibleReplyViewport("Earlier reply 2", in: controller.view) else { return false }
            return after.contains { $0.text.contains("New messages") && viewport.intersects($0.frame) }
        }
        while !showsDivider(), ContinuousClock.now < end {
            after = try await renderedLines()
        }
        XCTAssertNotNil(visibleReplyViewport("Earlier reply 2", in: controller.view),
                        "The jump should reveal the unread reply: " + after.map(\.text).joined(separator: " / "))
        XCTAssertTrue(showsDivider(), "The first unread reply should have a divider")
        XCTAssertFalse(after.contains { $0.frame.midX > 260 && $0.text.contains("Unread") },
                       "An open thread needs neither a jump banner nor a label on each reply")
    }

    func testUnreadActivityOpensAnOlderUnfollowedThreadAtItsFirstUnreadReply() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        let store = ChatStore()
        var snapshot = try PresentationFixture.snapshot()
        let channel = try XCTUnwrap(snapshot.channels.first { $0.id == "software" })
        snapshot.inbox?.items = []
        snapshot.inbox?.memberships[channel.id]?.lastViewedAt = Date(timeIntervalSince1970: Double(PresentationFixture.base) / 1000 - 69 * 60)
        store.apply(snapshot, client: client)
        XCTAssertNil(store.inbox.snapshot.threads["longroot"])
        var picked: JumpRoute?
        let activity = ChannelUnreadActivity(store: store, request: ChannelUnreadRequest(store: store, channel: channel)) { picked = $0 }
        let window = NSWindow(contentViewController: NSHostingController(rootView: activity))
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 340, height: 210))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func find(_ view: NSView?, matching: (NSView) -> Bool) -> NSView? {
            guard let view else { return nil }
            if matching(view) { return view }
            for subview in view.subviews { if let found = find(subview, matching: matching) { return found } }
            return nil
        }
        func wait(until condition: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        }
        // The latest channel page contains only replies to the old thread. Wait for the server
        // lookup to populate the list, then click the first result below its section heading.
        func list() -> NSScrollView? { find(window.contentView) { $0 is NSScrollView } as? NSScrollView }
        try await wait { (list()?.documentVisibleRect.height ?? 0) > 30 }
        let scroll = try XCTUnwrap(list())
        let document = try XCTUnwrap(scroll.documentView)
        let visible = scroll.documentVisibleRect
        let point = document.convert(.init(x: visible.midX, y: document.isFlipped ? visible.minY + 32 : visible.maxY - 32), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApp.postEvent(event, atStart: false)
        }
        try await wait { picked != nil }
        let route = try XCTUnwrap(picked)
        XCTAssertEqual(route, .thread(channelID: channel.id, rootID: "longroot", replyID: "early-2"))
        let view = WorkspaceSecondaryView(store: store, route: route).environment(\.accessibilityEnabled, true)
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(.init(width: 520, height: 360))
        func showsTarget() -> Bool {
            guard let content = window.contentView else { return false }
            return visibleReplyViewport("Earlier reply 2", in: content) != nil
        }
        try await wait { showsTarget() }
        XCTAssertTrue(showsTarget(), "The selected unread reply must appear in the long thread's viewport")
    }

    func testThreadComposerRevealsSentReplyOnlyInTheSendingWindow() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        let store = ChatStore()
        let snapshot = try PresentationFixture.snapshot()
        store.apply(snapshot, client: client)
        let channel = try XCTUnwrap(snapshot.channels.first { $0.id == "software" })
        func host() -> NSWindow {
            let thread = ChannelThread(store: store, channel: channel, rootID: "longroot", targetReplyID: "early-2")
            let controller = NSHostingController(rootView: thread.environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 480, height: 360))
            window.makeKeyAndOrderFront(nil)
            return window
        }
        let observing = host()
        let sending = host()
        defer { sending.close(); observing.close() }
        func find<T: NSView>(_ type: T.Type, in view: NSView?, matching: (T) -> Bool) -> T? {
            guard let view else { return nil }
            if let target = view as? T, matching(target) { return target }
            for child in view.subviews { if let found = find(type, in: child, matching: matching) { return found } }
            return nil
        }
        func transcript(_ window: NSWindow) -> NSScrollView? {
            find(NSScrollView.self, in: window.contentView) { ($0.documentView?.frame.height ?? 0) > 1000 }
        }
        func wait(for condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        }
        func isNearStart(_ window: NSWindow) -> Bool {
            guard let scroll = transcript(window) else { return false }
            return scroll.documentVisibleRect.minY < 200
        }
        try await wait { isNearStart(observing) && isNearStart(sending) }
        XCTAssertTrue(isNearStart(observing) && isNearStart(sending))
        let editor = try XCTUnwrap(find(NSTextView.self, in: sending.contentView) { $0.isEditable && !$0.isFieldEditor })
        let text = "Latest reply sent while reading earlier messages"
        editor.insertText(text, replacementRange: editor.selectedRange())
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: sending.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        editor.keyDown(with: event)
        func sentRowIsVisible() -> Bool {
            guard let scroll = transcript(sending), let document = scroll.documentView,
                  let row = find(NSView.self, in: document, matching: {
                      ($0.accessibilityValue() as? NSAttributedString)?.string == text || $0.accessibilityValue() as? String == text
                  }) else { return false }
            let visible = scroll.contentView.bounds.maxY - scroll.contentInsets.bottom
            let message = document.convert(row.bounds, from: row)
            return scroll.contentInsets.bottom > 0 && message.maxY <= visible + 1 && visible >= document.frame.height - 12
        }
        try await wait { sentRowIsVisible() }
        XCTAssertTrue(sentRowIsVisible())
        XCTAssertTrue(isNearStart(observing), "Another window reading this thread keeps its position")
    }

    private func visibleText(in window: NSWindow) -> Set<String> {
        guard let content = window.contentView else { return [] }
        content.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        func strings(_ view: NSView) -> [String] {
            guard !view.isHidden else { return [] }
            let value = view.accessibilityValue()
            let text = (value as? String) ?? (value as? NSAttributedString)?.string
            return [text, view.accessibilityLabel()].compactMap { $0 } + view.subviews.flatMap(strings)
        }
        return Set(strings(content))
    }

    func testCachedChannelOpensInMainAndPopoutWhileLatestRequestIsSuspended() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let disk = WorkspaceDisk(root: directory.appending(path: "workspace"))
        defer {
            try? disk.remove("sam")
            try? FileManager.default.removeItem(at: directory)
        }
        let store = ChatStore(disk: disk, attachments: AttachmentStore(cacheRoot: directory.appending(path: "cache"),
                                                                       supportRoot: directory.appending(path: "files")))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldTranscriptProtocol.self, PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        var snapshot = try PresentationFixture.snapshot()
        let channel = try XCTUnwrap(snapshot.channels.first { $0.id == "software" })
        let message = "Already saved in this conversation"
        snapshot.history[channel.id] = try PresentationFixture.decode([PresentationFixture.post("retained", "sam", message, 3, in: channel.id)])
        try disk.save(snapshot)
        store.apply(try XCTUnwrap(disk.load(snapshot.user.id)), client: client)
        store.select(channel.id)
        XCTAssertTrue(store.posts.isEmpty, "Selecting a disk-only timeline must leave the main thread free")
        func host(_ store: ChatStore, independent: Bool) -> NSWindow {
            let root = ChannelScreen(store: store, channel: channel, independent: independent)
                .environment(\.accessibilityEnabled, true)
                .task { if !independent { await store.reloadPosts() } }
            let window = NSWindow(contentViewController: NSHostingController(rootView: root))
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 620, height: 460))
            window.makeKeyAndOrderFront(nil)
            return window
        }
        func showsProgress(_ window: NSWindow) -> Bool {
            guard let content = window.contentView else { return false }
            content.layoutSubtreeIfNeeded()
            var seen = Set<ObjectIdentifier>()
            func visit(_ node: AnyObject) -> Bool {
                guard seen.insert(ObjectIdentifier(node)).inserted else { return false }
                if let view = node as? NSView {
                    guard !view.isHiddenOrHasHiddenAncestor else { return false }
                    if view is NSProgressIndicator || view.subviews.contains(where: visit) { return true }
                }
                guard let element = node as? NSAccessibilityProtocol else { return false }
                if element.accessibilityRole() == .progressIndicator || element.accessibilityLabel() == "Loading messages…" { return true }
                return element.accessibilityChildren()?.contains { visit($0 as AnyObject) } ?? false
            }
            return visit(content)
        }
        HeldTranscriptProtocol.hold()
        let main = host(store, independent: false)
        defer { HeldTranscriptProtocol.finish(); main.close() }
        XCTAssertFalse(showsProgress(main))
        let deadline = ContinuousClock.now + .seconds(3)
        while !visibleText(in: main).contains(message), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(visibleText(in: main).contains(message))
        let popout = host(store, independent: true)
        defer { popout.close() }
        XCTAssertTrue(visibleText(in: popout).contains(message), "The first popout layout should already contain the decoded transcript")
        XCTAssertFalse(showsProgress(popout))

        let cold = ChatStore()
        snapshot.history = [:]
        cold.apply(snapshot, client: client)
        let emptyWindow = host(cold, independent: true)
        defer { emptyWindow.close() }
        let timeout = ContinuousClock.now + .seconds(3)
        while !showsProgress(emptyWindow), ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(showsProgress(emptyWindow), "Cold conversations still provide loading feedback")
        XCTAssertEqual(HeldTranscriptProtocol.state.withLock { $0.count }, 2,
                       "The main and popout share one pending refresh; the cold store issues its own request")
    }

    func testMountedWindowsKeepLocalPostsWhenAnOlderRefreshFinishes() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldTranscriptProtocol.self, PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        let store = ChatStore()
        store.apply(try PresentationFixture.snapshot(), client: client)
        let screen = try XCTUnwrap(NSScreen.main).visibleFrame
        let width = min(640, screen.width / 2 - 12)
        func host(_ route: JumpRoute, x: CGFloat) -> NSWindow {
            let window = NSWindow(contentViewController: NSHostingController(rootView: WorkspaceSecondaryView(store: store, route: route)
                .environment(\.accessibilityEnabled, true)))
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: width, height: min(600, screen.height - 100)))
            window.setFrameTopLeftPoint(NSPoint(x: x, y: screen.maxY - 20))
            window.makeKeyAndOrderFront(nil)
            return window
        }
        HeldTranscriptProtocol.hold()
        let channel = host(.channel("software"), x: screen.minX + 4)
        let thread = host(.thread(channelID: "software", rootID: "supportroot"), x: screen.maxX - width - 4)
        defer { HeldTranscriptProtocol.finish(); channel.close(); thread.close() }
        func waitFor(line: UInt = #line, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertTrue(condition(), "Channel: \(visibleText(in: channel)); thread: \(visibleText(in: thread))", line: line)
        }
        try await waitFor { HeldTranscriptProtocol.state.withLock { $0.count == 2 } }
        let message = "New channel message"
        let reply = "New thread reply"
        _ = try await store.post(text: message, channelID: "software")
        _ = try await store.post(text: reply, channelID: "software", rootID: "supportroot")
        try await waitFor { visibleText(in: channel).contains(message) && visibleText(in: thread).contains(reply) }

        // Both GETs return a root captured before either send. No websocket is connected.
        HeldTranscriptProtocol.finish()
        try await waitFor { visibleText(in: channel).contains("Fetched root") && visibleText(in: thread).contains("Fetched root") }
        XCTAssertTrue(visibleText(in: channel).contains(message))
        XCTAssertTrue(visibleText(in: thread).contains(reply))
        XCTAssertFalse(visibleText(in: thread).contains(message))
    }

    func testInlineMathMixedWithMarkdown() throws {
        let source = #"**Energy** $E=mc^2$, \(\frac{a}{b}\), and $`\alpha_i`$."#
        let (markdown, formulas) = MessageInline.prepare(source, marker: "◊")
        XCTAssertEqual(markdown, "**Energy** ◊, ◊, and ◊.")
        XCTAssertEqual(formulas.map(\.latex), ["E=mc^2", #"\frac{a}{b}"#, #"\alpha_i"#])

        let literal = #"\$5, $10 and $20, [link](https://example.org/$id$), `$x$`, $unfinished"#
        XCTAssertEqual(MessageInline.prepare(literal, marker: "◊").0, literal)
        let typeset = try XCTUnwrap(ImageRenderer(content: MessageInline.text(#"$\frac{1}{2}$"#)).nsImage)
        let raw = try XCTUnwrap(ImageRenderer(content: Text(verbatim: #"$\frac{1}{2}$"#)).nsImage)
        XCTAssertLessThan(typeset.size.width, raw.size.width)
    }

    func testWrappedMessageLinkCursorCoversOnlyLinkedGlyphs() async throws {
        let ranges = OSAllocatedUnfairLock(initialState: [CGRect]())
        let font = NSFont.monospacedSystemFont(ofSize: 16, weight: .regular)
        let advance = ("A" as NSString).size(withAttributes: [.font: font]).width
        let view = MessageText(source: "ABC [defg hijk lmno pqrs](https://example.org) END")
            .textSelection(.enabled).font(Font(font))
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: ceil(12 * advance), alignment: .leading)
            .onPreferenceChange(MessageLinkRects.self) { rects in ranges.withLock { $0 = rects } }
        let controller = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(.init(width: 200, height: 100))
        controller.view.layoutSubtreeIfNeeded()
        let deadline = ContinuousClock.now + .seconds(2)
        while ranges.withLock({ $0.isEmpty }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let rects = ranges.withLock { $0 }
        let lines = Set(rects.map { Int($0.midY.rounded()) }).sorted()
        XCTAssertEqual(lines.count, 3)
        guard lines.count == 3 else { return }
        func link(atColumn column: CGFloat, onLine line: Int) -> Bool {
            rects.contains { $0.contains(CGPoint(x: (column + 0.5) * advance, y: CGFloat(lines[line]))) }
        }
        // "ABC defg", "hijk lmno", "pqrs END" with a link that spans all three lines.
        XCTAssertFalse(link(atColumn: 1, onLine: 0))
        XCTAssertTrue(link(atColumn: 5, onLine: 0))
        XCTAssertTrue(link(atColumn: 1, onLine: 1))
        XCTAssertTrue(link(atColumn: 7, onLine: 1))
        XCTAssertTrue(link(atColumn: 2, onLine: 2))
        XCTAssertFalse(link(atColumn: 6, onLine: 2))
    }

    func testCustomEmojiRendersInsideProseAndStaysLiteralInCode() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: configuration)
        let emoji = EmojiStore()
        emoji.configure(client: client)
        let name = "git-pull-request-open"
        let deadline = ContinuousClock.now + .seconds(3)
        while emoji.artwork(named: name) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(emoji.catalog?[name], "custom")
        XCTAssertNotNil(emoji.artwork(named: name))

        let token = ":\(name):"
        func width(_ source: String, emoji: EmojiStore?) throws -> CGFloat {
            try XCTUnwrap(ImageRenderer(content: MessageInline.text(source, emoji: emoji)).nsImage).size.width
        }
        XCTAssertLessThan(try width("Opened \(token)", emoji: emoji), try width("Opened \(token)", emoji: nil))
        XCTAssertEqual(try width("`\(token)`", emoji: emoji), try width("`\(token)`", emoji: nil))
        emoji.configure(client: nil)
        XCTAssertNil(emoji.artwork(named: name))
    }

    func testCustomEmojiLoadFromDiskWhenTheServerIsUnreachable() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PresentationProtocol.self]
        func store(server: String) throws -> EmojiStore {
            let emoji = EmojiStore()
            emoji.cacheDirectory = directory
            emoji.configure(client: try MattermostClient(server: URL(string: server)!, token: "fixture", configuration: configuration))
            return emoji
        }
        func artwork(_ emoji: EmojiStore) async throws -> EmojiArtwork? {
            let deadline = ContinuousClock.now + .seconds(3)
            while emoji.artwork(named: "party-parrot") == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            return emoji.artwork(named: "party-parrot")
        }
        let fetched = try await artwork(try store(server: "https://workspace.invalid"))
        XCTAssertNotNil(fetched)
        let catalog = directory.appending(component: "catalog.json")
        let deadline = ContinuousClock.now + .seconds(3)
        while !FileManager.default.fileExists(atPath: catalog.path), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), ["catalog.json", "parrot"])

        // The fixture server refuses every other host, so this launch has only the disk.
        let cached = try await artwork(try store(server: "https://offline.invalid"))
        XCTAssertEqual(cached?.frames.count, 2)
    }

    func testEmojiArtworkSurvivesHandoffAndEvictsOlderFramesAtItsBudget() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: configuration)
        let emoji = EmojiStore(cacheByteLimit: 128)
        emoji.configure(client: client)
        func fetch(_ name: String) async throws -> EmojiArtwork {
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if let artwork = emoji.artwork(named: name) { return artwork }
                try await Task.sleep(for: .milliseconds(10))
            }
            return try XCTUnwrap(emoji.artwork(named: name))
        }
        weak var first = try await fetch("git-pull-request-open")
        XCTAssertNotNil(first, "A decoded thumbnail must survive until a view claims it")
        weak var second = try await fetch("party-parrot")
        XCTAssertNil(first, "Combined thumbnails exceed this cache’s byte budget")
        XCTAssertNotNil(second)
        emoji.configure(client: nil)
        XCTAssertNil(second)
    }

    func testAnimatedEmojiKeepsFrameTimingAndPlaysInsideSelectableText() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: configuration)
        let emoji = EmojiStore()
        emoji.configure(client: client)
        let name = "party-parrot"
        let deadline = ContinuousClock.now + .seconds(3)
        while emoji.artwork(named: name) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let artwork = try XCTUnwrap(emoji.artwork(named: name))
        XCTAssertEqual(artwork.frames.count, 2)
        XCTAssertEqual(artwork.duration, 0.20, accuracy: 0.001)
        XCTAssertEqual(artwork.keyTimes, [0, 0.25])
        XCTAssertTrue(artwork.plays.isInfinite)
        let colors = try artwork.frames.map { frame in
            try XCTUnwrap(NSBitmapImageRep(cgImage: frame).colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
        }
        XCTAssertGreaterThan(colors[0].redComponent, colors[0].blueComponent)
        XCTAssertGreaterThan(colors[1].blueComponent, colors[1].redComponent)

        let source = "Before :party-parrot: after :party-parrot: and `:party-parrot:`."
        XCTAssertTrue(MessageInline.render(source, size: 13, emoji: emoji, animate: false).animated.isEmpty)
        let header = MessageInline.render("[:party-parrot: Draft](https://example.org)", size: 11, emoji: emoji, animate: true)
        XCTAssertNotNil(header.animated["party-parrot"])
        XCTAssertTrue(header.hasLinks)
        func message(_ source: String) -> some View {
            ScrollView { MessageText(source: source).textSelection(.enabled) }.environment(emoji)
        }
        let host = NSHostingController(rootView: message(source))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(.init(width: 190, height: 120))
        window.makeKeyAndOrderFront(nil)
        func players(_ view: NSView) -> [NSView] {
            let playing = view.layer?.animation(forKey: "frames") is CAKeyframeAnimation
            return (playing ? [view] : []) + view.subviews.flatMap(players)
        }
        let mounted = ContinuousClock.now + .seconds(2)
        let expected = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 2
        while players(host.view).count != expected, ContinuousClock.now < mounted {
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let playing = players(host.view)
        XCTAssertEqual(playing.count, expected, "Each visible shortcode animates when motion is enabled and the code span stays literal")
        for view in playing {
            XCTAssertGreaterThan(view.bounds.width, 8)
            XCTAssertLessThan(view.bounds.width, 24)
        }
        host.rootView = message("No emoji")
        let changed = ContinuousClock.now + .seconds(2)
        while !players(host.view).isEmpty, ContinuousClock.now < changed { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(players(host.view).isEmpty)
    }

    func testJumpOperatorsAndMarkdownBlocks() {
        let query = JumpQuery("from:@alex has:pdf in:#tracking beam alignment before:2026-09-30")
        XCTAssertEqual(query.serverTerms, "beam alignment in:tracking from:alex before:2026-09-30")
        XCTAssertEqual(query.fileTerms, "beam alignment in:tracking from:alex before:2026-09-30 ext:pdf")
        XCTAssertNotNil(query.dateLimit)
        XCTAssertTrue(JumpQuery("> files").commandsOnly)
        XCTAssertEqual(ChannelMarkdown.blocks("# Title\n> prior\n- test\n~~~swift\nprint(42)\n~~~"),
                       [.heading(1, "Title"), .quote("prior"), .paragraph("•  test"), .code("print(42)", language: "swift")])
    }

    func testInlineComposerPreviewDisablesSendingAndRestoresSelection() async throws {
        let store = ChatStore()
        let draft = "A **formatted** message"
        var sends = 0
        let composer = ChannelComposer(store: store, key: "tracking", channelID: "tracking", rootID: nil,
                                       placeholder: "Message", text: .constant(draft), isSending: false, send: { sends += 1 })
        let controller = NSHostingController(rootView: composer.frame(width: 500).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func click(_ point: NSPoint) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                NSApp.postEvent(event, atStart: false)
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        try await Task.sleep(for: .milliseconds(100))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let selection = NSRange(location: 4, length: 9)
        editor.setSelectedRange(selection)
        let field = try XCTUnwrap(editor.enclosingScrollView)
        let bounds = field.convert(field.bounds, to: nil)
        let preview = NSPoint(x: bounds.maxX + 6 + 14, y: bounds.midY)
        let send = NSPoint(x: preview.x + 2 * (28 + 6), y: bounds.midY)
        try await click(preview)
        XCTAssertFalse(editor.isEditable)
        try await click(send)
        XCTAssertTrue(window.childWindows?.isEmpty ?? true)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        window.sendEvent(enter)
        try await click(preview)
        XCTAssertEqual(sends, 0)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.string, draft)
        XCTAssertEqual(editor.selectedRange(), selection)
        try await click(send)
        XCTAssertEqual(sends, 1)
    }

    func testComposerReturnAndShiftReturn() async throws {
        let store = ChatStore()
        var draft = "First line"
        var sent: [String] = []
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let composer = ChannelComposer(store: store, key: "tracking", channelID: "tracking", rootID: nil,
                                       placeholder: "Message", text: binding, isSending: false, send: { sent.append(draft) })
        let controller = NSHostingController(rootView: composer.frame(width: 500))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func findEditor(_ view: NSView) -> NSTextView? {
            if let editor = view as? NSTextView { return editor }
            for subview in view.subviews { if let editor = findEditor(subview) { return editor } }
            return nil
        }
        try await Task.sleep(for: .milliseconds(100))
        let editor = try XCTUnwrap(findEditor(controller.view))
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: (draft as NSString).length, length: 0))
        func key(_ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                            timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        }
        editor.keyDown(with: try key(.shift))
        XCTAssertTrue(draft.last?.isNewline == true)
        XCTAssertTrue(sent.isEmpty)
        editor.insertText("Second line", replacementRange: editor.selectedRange())
        editor.keyDown(with: try key([]))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(sent, [draft])
        XCTAssertTrue(draft.hasSuffix("Second line"))
    }

    func testBesidePaneKeepsPrimaryEditorAndFitsWindow() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        let store = ChatStore()
        store.apply(try PresentationFixture.snapshot(), client: client)
        store.select("direct")
        store.setDraftText("Keep this draft", in: "direct")
        let channel = try XCTUnwrap(store.channel(withID: "direct"))
        @Bindable var side = WindowRouteFixture(nil)
        let root = WorkspacePanes(store: store, beside: $side.route, mainWindow: true) {
            ChannelScreen(store: store, channel: channel, independent: false)
        }
        let controller = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1100, height: 600))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func editor(_ label: String, in view: NSView) -> NSTextView? {
            if let field = view as? NSTextView, field.isEditable, field.accessibilityLabel() == label { return field }
            return view.subviews.lazy.compactMap { editor(label, in: $0) }.first
        }
        func waitFor(line: UInt = #line, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(condition(), "The pane layout did not settle", line: line)
        }
        func primary() -> NSTextView? { editor("Message Lina Rossi", in: controller.view) }
        func secondary() -> NSTextView? { editor("Message Alex Chen", in: controller.view) }
        try await waitFor { primary() != nil }
        let original = try XCTUnwrap(primary())
        let full = original.frame.width
        side.route = .channel("dm")
        try await waitFor { secondary() != nil && original.frame.width < full - 350 }
        XCTAssertTrue(original === primary())
        let initial = try XCTUnwrap(secondary()).frame.width
        // Drag the divider left, then verify the preference survives a temporary width constraint.
        let x = controller.view.bounds.width - (full - original.frame.width) + 0.5
        let origin = controller.view.convert(NSPoint(x: x, y: 200), to: nil)
        let parent = try XCTUnwrap(controller.view.superview)
        let handle = try XCTUnwrap(controller.view.hitTest(parent.convert(origin, from: nil)))
        func dragEvent(_ type: NSEvent.EventType, _ dx: CGFloat) throws -> NSEvent {
            let point = NSPoint(x: origin.x + dx, y: origin.y)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        handle.mouseDown(with: try dragEvent(.leftMouseDown, 0))
        handle.mouseDragged(with: try dragEvent(.leftMouseDragged, -60))
        handle.mouseUp(with: try dragEvent(.leftMouseUp, -60))
        try await waitFor { secondary().map { $0.frame.width > initial + 50 } == true }
        let wide = try XCTUnwrap(secondary()).frame.width
        window.setContentSize(NSSize(width: 650, height: 600))
        try await waitFor { secondary().map { $0.frame.width < wide - 40 } == true }
        let beside = try XCTUnwrap(secondary())
        XCTAssertGreaterThan(original.frame.width, 100)
        XCTAssertLessThanOrEqual(beside.convert(beside.bounds, to: controller.view).maxX, controller.view.bounds.maxX)
        window.setContentSize(NSSize(width: 1100, height: 600))
        try await waitFor { secondary().map { abs($0.frame.width - wide) < 2 } == true }
        side.route = nil
        try await waitFor { secondary() == nil && abs(original.frame.width - full) < 2 }
        XCTAssertTrue(original === primary())
        XCTAssertEqual(original.string, "Keep this draft")
    }

    func testSwitchingChatsReusesRecentTranscriptAndRestoresOnlyTheActiveComposer() async throws {
        let store = ChatStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        var snapshot = try PresentationFixture.snapshot()
        snapshot.inbox?.items = []
        snapshot.inbox?.skim = []
        for (id, post, author, text) in [("dm", "dmhello", "alex", "Private message"),
                                        ("software", "supportroot", "sam", "Software support"),
                                        ("direct", "privatehello", "lina", "Another conversation")] {
            snapshot.history[id] = try PresentationFixture.decode([PresentationFixture.post(post, author, text, 1, in: id)])
            snapshot.inbox?.memberships[id]?.lastViewedAt = .distantFuture
            snapshot.inbox?.memberships[id]?.msgCount = 64
        }
        store.apply(snapshot, client: client)
        let controller = NSHostingController(rootView: ConversationView(store: store).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 950, height: 640))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        func wait(line: UInt = #line, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(condition(), line: line)
        }
        func visit(_ id: String, _ title: String, draft: String = "", line: UInt = #line) async throws -> NSView {
            if store.selectedID != id { store.select(id) }
            let text = try XCTUnwrap(snapshot.history[id]?.first?.message)
            func row() -> NSView? {
                descendants(controller.view).first {
                    !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty &&
                        ($0.accessibilityLabel() == text || $0.accessibilityValue() as? String == text ||
                         ($0.accessibilityValue() as? NSAttributedString)?.string == text)
                }
            }
            try await wait(line: line) {
                guard window.title == title, let editor = window.firstResponder as? NSTextView,
                      editor.accessibilityLabel() == "Message \(title)", editor.string == draft else { return false }
                let editable = descendants(controller.view).compactMap { $0 as? NSTextView }.filter { $0.isEditable && !$0.isFieldEditor }
                return editable.count == 1 && editable.first === editor && row() != nil
            }
            return try XCTUnwrap(row(), "Missing visible message for \(id)", line: line)
        }

        // Leave the latest page unfetched. Both visits should display the same cached row.
        let first = try await visit("dm", "Alex Chen")
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Unsent reply", replacementRange: editor.selectedRange())
        let software = try await visit("software", "# software-support")
        let returned = try await visit("dm", "Alex Chen", draft: "Unsent reply")
        XCTAssertTrue(first === returned)

        // Opening a third conversation should evict the least recently used transcript.
        _ = try await visit("direct", "Lina Rossi")
        let reopened = try await visit("software", "# software-support")
        XCTAssertFalse(software === reopened)

        let up = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{f700}", charactersIgnoringModifiers: "\u{f700}",
            isARepeat: false, keyCode: 126))
        window.sendEvent(up)
        try await wait {
            let editor = window.firstResponder as? NSTextView
            return editor?.accessibilityLabel() == "Edit message" && editor?.string == "Software support"
        }
        let direct = try await visit("direct", "Lina Rossi")
        store.setDraftText("Draft from another window", in: "software")
        let beforeUpdate = try await visit("software", "# software-support", draft: "Draft from another window")
        XCTAssertEqual(store.draftText(in: "dm"), "Unsent reply")

        NotificationCenter.default.post(name: .mflowDiscardTimelines, object: nil)
        let fresh = try await visit("direct", "Lina Rossi")
        XCTAssertFalse(direct === fresh)

        // A background update can change the message while preserving its ID and read cursor.
        snapshot.history["software"] = try PresentationFixture.decode([
            PresentationFixture.post("supportroot", "sam", "Updated support", 1, in: "software")
        ])
        store.apply(snapshot, client: client)
        let updated = try await visit("software", "# software-support")
        XCTAssertFalse(updated === beforeUpdate)
    }

    func testSwitchingChatsMeasuresDraftBeforeDisplayingComposer() async throws {
        let store = ChatStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        store.apply(try PresentationFixture.snapshot(), client: client)
        store.setDraftText("First line\nSecond line\nThird line\n", in: "direct")
        store.select("dm")
        let controller = NSHostingController(rootView: ConversationView(store: store))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 950, height: 640))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func viewport(for label: String) throws -> NSScrollView {
            controller.view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            func find(_ view: NSView) -> NSScrollView? {
                if let editor = view as? NSTextView, editor.isEditable, editor.accessibilityLabel() == label {
                    return editor.enclosingScrollView
                }
                return view.subviews.lazy.compactMap(find).first
            }
            return try XCTUnwrap(find(controller.view))
        }
        try await Task.sleep(for: .milliseconds(100))
        let emptyLabel = "Message Alex Chen"
        let singleLine = try viewport(for: emptyLabel).frame.height
        for (id, label) in [("direct", "Message Lina Rossi"), ("dm", emptyLabel)] {
            store.select(id)
            let field = try viewport(for: label)
            let first = field.convert(field.bounds, to: nil)
            try await Task.sleep(for: .milliseconds(120))
            let finalField = try viewport(for: label)
            let last = finalField.convert(finalField.bounds, to: nil)
            XCTAssertEqual(first.height, last.height, accuracy: 1, "The first frame must already fit this draft")
            XCTAssertEqual(first.minY, last.minY, accuracy: 1)
            if id == "direct" { XCTAssertGreaterThan(first.height, singleLine * 2) }
            else { XCTAssertEqual(first.height, singleLine, accuracy: 1) }
        }
        let field = try viewport(for: emptyLabel)
        let editor = try XCTUnwrap(field.documentView as? NSTextView)
        editor.insertText(String(repeating: "A long wrapped draft. ", count: 80), replacementRange: editor.selectedRange())
        let wrapped = try viewport(for: emptyLabel).frame.height
        XCTAssertEqual(wrapped, 160, accuracy: 1)
        XCTAssertGreaterThan(editor.frame.height, wrapped)
    }

    private func capture(_ name: String, window: NSWindow) async throws {
        // Give the hosted navigation, inspector and async thumbnail jobs a drawing cycle.
        try await Task.sleep(for: .milliseconds(650))
        let view = try XCTUnwrap(window.contentView?.superview)
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap: NSBitmapImageRep
        if let own = try? await SCShareableContent.currentProcess.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) {
            let filter = SCContentFilter(desktopIndependentWindow: own)
            let config = SCScreenshotConfiguration()
            config.showsCursor = false
            config.ignoreShadows = true
            if let capture = try? await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config), let image = capture.sdrImage {
                bitmap = NSBitmapImageRep(cgImage: image)
            } else {
                bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
            }
        } else {
            bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
        }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 15000)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name + ".png"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["MFLOW_CAPTURE_DIRECTORY"] {
            let directory = URL(fileURLWithPath: dir, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appending(path: name + ".png"), options: .atomic)
        }
    }

    private static func writeMap(_ url: URL) throws {
        let size = 320
        let cg = try XCTUnwrap(CGContext(data: nil, width: size, height: 160, bitsPerComponent: 8, bytesPerRow: size * 4,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for x in 0..<40 {
            for y in 0..<20 {
                let response = (sin(Double(x) * 0.32) * cos(Double(y) * 0.22) + 1) / 2
                cg.setFillColor(CGColor(red: 0.12 + response * 0.52, green: 0.16 + response * 0.63, blue: 0.49, alpha: 1))
                cg.fill(CGRect(x: 8 * x, y: 8 * y, width: 8, height: 8))
            }
        }
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(cg.makeImage()))
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: url)
    }

    private static func writeReport(_ url: URL, pages: Int) throws {
        var bounds = CGRect(x: 0, y: 0, width: 640, height: 320)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &bounds, nil))
        func text(_ string: String, x: Double, y: Double, size: Double) {
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.black]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
            pdf.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, pdf)
        }
        for page in 1...pages {
            pdf.beginPDFPage(nil)
            pdf.setFillColor(CGColor(gray: 1, alpha: 1)); pdf.fill(bounds)
            text(pages == 1 ? "Track residuals after alignment" : "Tracking performance · Run 3", x: 48, y: 275, size: 21)
            text("SIMULATION    ·    BARREL REGION    ·    L = 140 fb⁻¹", x: 48, y: 251, size: 11)
            pdf.setStrokeColor(CGColor(gray: 0.78, alpha: 1)); pdf.setLineWidth(0.75)
            for row in 0...3 {
                let y = 55 + CGFloat(row * 50)
                pdf.move(to: CGPoint(x: 52, y: y)); pdf.addLine(to: CGPoint(x: 594, y: y)); pdf.strokePath()
            }
            let colors = [CGColor(red: 0.12, green: 0.38, blue: 0.77, alpha: 1),
                          CGColor(red: 0.85, green: 0.24, blue: 0.18, alpha: 1)]
            for (index, color) in colors.enumerated() {
                pdf.setStrokeColor(color); pdf.setLineWidth(2)
                for x in 0...100 {
                    let z = (Double(x - 50 - index * 4)) / Double(13 + index * 3 + page)
                    let point = CGPoint(x: 52 + Double(x) * 5.42, y: 56 + exp(-z*z/2) * Double(151 - index * 25))
                    if x == 0 { pdf.move(to: point) } else { pdf.addLine(to: point) }
                }
                pdf.strokePath()
            }
            text("Residual [µm]", x: 280, y: 24, size: 12)
            text("\(page) / \(pages)", x: 570, y: 16, size: 9)
            pdf.endPDFPage()
        }
        pdf.closePDF()
    }
}

@MainActor @Observable
private final class WindowRouteFixture {
    var route: JumpRoute?
    init(_ route: JumpRoute?) { self.route = route }
}

private struct PrimaryWindowRouteHost: View {
    let store: ChatStore
    @Bindable var integration: WorkspaceIntegration
    var body: some View { ConversationView(store: store, requestedRoute: $integration.pendingRoute) }
}

/// Mirror the value-backed WindowGroup so SwiftUI invalidates the host on a scene change.
private struct WindowRouteHost: View {
    let store: ChatStore
    @Bindable var scene: WindowRouteFixture
    var body: some View {
        WorkspaceSecondaryView(store: store, route: scene.route ?? .inbox, windowRoute: $scene.route)
    }
}

enum PresentationFixture {
    static func decode<T: Decodable>(_ value: Any) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    }
    static let base = 1_797_000_000_000
    static var profiles: [String: [String: Any]] {
        ["sam": person("sam", "Sam Martin"), "lina": person("lina", "Lina Rossi"),
         "alex": person("alex", "Alex Chen"), "reader": person("reader", "Reader")]
    }
    static func person(_ id: String, _ name: String) -> [String: Any] { ["id": id, "username": id, "nickname": name] }
    static func channel(_ id: String, _ name: String, type: String = "O") -> [String: Any] {
        ["id": id, "team_id": type == "D" ? "" : "physics", "name": id, "display_name": name, "type": type,
         "last_post_at": base, "total_msg_count": 64, "header": id == "tracking" ? "Detector alignment and tracking performance" : ""]
    }
    static func file(_ id: String, _ name: String) -> [String: Any] {
        let ext = (name as NSString).pathExtension
        return ["id": id, "name": name, "size": 4000, "mime_type": ext == "pdf" ? "application/pdf" : ext == "png" ? "image/png" : "text/csv", "extension": ext]
    }
    static func post(_ id: String, _ who: String, _ text: String, _ minute: Int, in room: String = "tracking",
                     root: String = "", files: [[String: Any]] = [], replies: Int = 0) -> [String: Any] {
        ["id": id, "channel_id": room, "user_id": who, "message": text, "create_at": base + minute * 60_000,
         "root_id": root, "reply_count": replies, "file_ids": files.compactMap { $0["id"] },
         "metadata": ["files": files, "reactions": id == "handbook" ? [["user_id": "sam", "emoji_name": "+1"]] : []]]
    }
    static func followed(_ id: String, in channel: String) -> [String: Any] {
        ["id": id, "post": post(id, "alex", id, 1, in: channel), "last_viewed_at": base, "last_reply_at": base, "unread_replies": 0]
    }
    static var history: [[String: Any]] {
        [post("check", "lina", "The overnight alignment jobs have finished. Do we have the latest validation?", 0),
         post("handbook", "alex", "The barrel residuals look consistent across runs. Here is the comparison after the alignment update.", 6,
              files: [file("plot", "track-residual.pdf")], replies: 2),
         post("ready", "sam", "Great. I’ll include this plot in the performance summary.", 8),
         post("deck", "lina", "Updated slides for Friday’s tracking meeting.", 10, files: [file("slides", "tracking-review.pdf")])]
    }
    static var replies: [[String: Any]] {
        [post("replyone", "lina", "Does the blue curve include the latest constants?", 11, root: "handbook"),
         post("replytwo", "alex", "Yes, both fits use the constants from the same overnight run.", 15, root: "handbook")]
    }
    static func page(_ array: [[String: Any]]) -> [String: Any] {
        ["order": array.compactMap { $0["id"] }, "posts": Dictionary(uniqueKeysWithValues: array.map { ($0["id"] as! String, $0) })]
    }
    static func snapshot(directName: String = "direct") throws -> WorkspaceSnapshot {
        let people: [MMUser] = try decode(["sam", "lina", "alex"].map { profiles[$0]! })
        let users = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        var directChannel = channel("direct", "Lina Rossi", type: "D")
        directChannel["name"] = directName
        let channels: [MMChannel] = try decode([channel("tracking", "tracking-performance"), channel("alignment", "alignment"),
                                                directChannel, channel("dm", "Alex Chen", type: "D"),
                                                channel("software", "software-support"), channel("general", "general")])
        let thread: [MMPost] = try decode(replies)
        let history: [MMPost] = try decode(Self.history)
        let direct: [MMPost] = try decode([post("directone", "lina", "Are you joining the tracking review this afternoon?", 2, in: "direct"),
                                            post("directtwo", "lina", "I added the alignment update to the agenda.", 3, in: "direct")])
        let alignment: [MMPost] = try decode([
            post("maps", "alex", "Barrel occupancy and beam-spot stability during the fill.", 7, in: "alignment",
                 files: [file("occupancy", "barrel-occupancy.png"), file("beam", "beam-spot.pdf"), file("residuals", "alignment-runs.csv")]),
            post("shift", "lina", "The alignment working group review is ready.", 5, in: "alignment",
                 files: [file("review", "alignment-review.pdf")])
        ])
        var inbox = InboxSnapshot()
        inbox.userID = "sam"; inbox.authors = users
        inbox.items = [InboxItem(channel: channels[2], kind: .direct, posts: direct, root: nil, omittedCount: 0),
                       InboxItem(channel: channels[0], kind: .following, posts: [history[1]], root: nil, omittedCount: 0),
                       InboxItem(channel: channels[0], kind: .thread, posts: thread, root: history[1], omittedCount: 0)]
        inbox.skim = [channels[1], channels[4]]
        for channel in channels {
            let followed = channel.id == "tracking" || channel.id == "alignment"
            let membership: MMMembership = try decode(["channel_id": channel.id, "last_viewed_at": base + 300_000, "msg_count": 62,
                                                       "mention_count": 0, "notify_props": ["desktop": followed ? "all" : "mention"]])
            inbox.memberships[channel.id] = membership
        }
        return WorkspaceSnapshot(user: people[0], channels: channels, users: users,
                                 history: ["tracking": history, "direct": direct, "alignment": alignment], inbox: inbox)
    }
}

private final class HeldTranscriptProtocol: URLProtocol {
    static let state = OSAllocatedUnfairLock(initialState: (gate: Optional<DispatchGroup>.none, count: 0))
    private var responseWork: DispatchWorkItem?
    override class func canInit(with request: URLRequest) -> Bool {
        ["/api/v4/channels/software/posts", "/api/v4/posts/supportroot/thread"].contains(request.url?.path)
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let root = PresentationFixture.post("supportroot", "sam", "Fetched root", 1, in: "software")
        let data = try! JSONSerialization.data(withJSONObject: PresentationFixture.page([root]))
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let work = DispatchWorkItem {
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        responseWork = work
        let gate = Self.state.withLock { $0.count += 1; return $0.gate }
        if let gate { gate.notify(queue: .global(), work: work) }
        else { work.perform() }
    }
    override func stopLoading() { responseWork?.cancel(); responseWork = nil }

    static func hold() {
        let group = DispatchGroup()
        group.enter()
        state.withLock { $0 = (group, 0) }
    }
    static func finish() {
        let group = state.withLock { state in
            let group = state.gate
            state.gate = nil
            return group
        }
        group?.leave()
    }
}

final class PresentationProtocol: URLProtocol {
    static let handbookDetailRequests = OSAllocatedUnfairLock(initialState: 0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.host == "workspace.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let payload: Any
        var status = 200
        switch url.path {
        case "/api/v4/emoji":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertTrue(query.contains(URLQueryItem(name: "per_page", value: "200")))
            if query.contains(URLQueryItem(name: "page", value: "0")) {
                payload = (0..<200).map { ["id": "e\($0)", "name": "emoji-\($0)"] }
            } else {
                XCTAssertTrue(query.contains(URLQueryItem(name: "page", value: "1")))
                payload = [["id": "custom", "name": "git-pull-request-open"], ["id": "parrot", "name": "party-parrot"]]
            }
        case "/api/v4/emoji/parrot/image":
            // Two GIF frames, red for 50 ms and blue for 150 ms, looping indefinitely.
            let gif = Data(base64Encoded: "R0lGODlhBAAEAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQABQAAACwAAAAABAAEAAAICQABCBxIsCCAgAAh+QQBDwABACwAAAAABAAEAIEAAP8AAAAAAAAAAAAICQABCBxIsCCAgAA7")!
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/gif"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: gif)
            client?.urlProtocolDidFinishLoading(self)
            return
        case "/api/v4/users/status/ids":
            payload = [["user_id": "lina", "status": "online"]]
        case "/api/v4/emoji/custom/image":
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "image/*")
            let pixel = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")!
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: pixel)
            client?.urlProtocolDidFinishLoading(self)
            return
        // A window can open or scroll under a stationary pointer, triggering a profile card.
        case "/api/v4/users/ids":
            XCTAssertEqual(request.httpMethod, "POST")
            guard let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            stream.open()
            defer { stream.close() }
            guard let ids = try? JSONSerialization.jsonObject(with: stream) as? [String] else {
                XCTFail("Expected an array of user IDs")
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse)); return
            }
            let profiles = PresentationFixture.profiles
            XCTAssertTrue(Set(ids).isSubset(of: profiles.keys), "Unexpected profile request for \(ids)")
            payload = ids.compactMap { profiles[$0] }
        case let path where PresentationFixture.profiles.keys.contains(where: { path == "/api/v4/users/\($0)/image" }):
            XCTAssertEqual(request.httpMethod, "GET")
            status = 404
            payload = ["message": "No profile image"]
        case "/api/v4/users/sam/teams/physics/threads/handbook":
            Self.handbookDetailRequests.withLock { $0 += 1 }
            payload = PresentationFixture.followed("handbook", in: "tracking").merging(["reply_count": 2]) { _, new in new }
        case "/api/v4/users/sam/teams/physics/threads/directroot":
            payload = PresentationFixture.followed("directroot", in: "direct")
        case "/api/v4/users/sam/teams/physics/threads/supportroot",
             "/api/v4/users/sam/teams/physics/threads/releasecheck",
             "/api/v4/users/sam/teams/physics/threads/longroot":
            status = 404
            payload = ["message": "Thread not followed"]
        case "/api/v4/users/sam/teams/physics/threads":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertFalse(query.contains(URLQueryItem(name: "excludeDirect", value: "true")))
            XCTAssertTrue(query.contains(URLQueryItem(name: "unread", value: "false")))
            payload = ["threads": [PresentationFixture.followed("handbook", in: "tracking"),
                                   PresentationFixture.followed("directroot", in: "direct")]]
        case "/api/v4/users/sam/teams/adown/threads":
            status = 503
            payload = ["message": "Temporary failure"]
        case "/api/v4/posts/handbook/thread":
            payload = PresentationFixture.page([PresentationFixture.history[1]] + PresentationFixture.replies)
        case "/api/v4/posts/ready/patch":
            guard let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            stream.open()
            defer { stream.close() }
            let fields = try? JSONSerialization.jsonObject(with: stream) as? [String: String]
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(fields?["message"], "Corrected message")
            payload = PresentationFixture.post("ready", "sam", fields?["message"] ?? "", 8)
        case "/api/v4/posts" where request.httpMethod == "POST":
            guard let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            stream.open()
            defer { stream.close() }
            guard let fields = try? JSONSerialization.jsonObject(with: stream) as? [String: Any],
                  let channel = fields["channel_id"] as? String, let text = fields["message"] as? String else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse)); return
            }
            let root = fields["root_id"] as? String ?? ""
            payload = PresentationFixture.post(root.isEmpty ? "postedchannel" : "postedreply", "sam", text, 5, in: channel, root: root)
        case "/api/v4/posts/longroot":
            payload = PresentationFixture.post("longroot", "lina", "Thread root", -80, in: "software")
        case "/api/v4/posts/longroot/thread":
            let root = PresentationFixture.post("longroot", "lina", "Thread root", -80, in: "software")
            let replies = (0..<64).map { i in
                PresentationFixture.post("early-\(i)", "alex", "Earlier reply \(i)", i - 70, in: "software", root: "longroot")
            }
            payload = PresentationFixture.page([root] + replies)
        case "/api/v4/posts/supportroot/thread", "/api/v4/posts/releasecheck/thread":
            let root = url.deletingLastPathComponent().lastPathComponent
            payload = PresentationFixture.page([PresentationFixture.post(root, "sam", root, 1, in: "software")])
        case "/api/v4/channels/software/posts":
            if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(.init(name: "collapsedThreads", value: "false")) == true {
                payload = PresentationFixture.page([2, 3].map { i in
                    PresentationFixture.post("early-\(i)", "alex", "Earlier reply \(i)", i - 70, in: "software", root: "longroot")
                })
            } else {
                payload = PresentationFixture.page([PresentationFixture.post("supportroot", "sam", "Software support", 1, in: "software")])
            }
        case "/api/v4/channels/direct/pinned":
            payload = PresentationFixture.page([PresentationFixture.post("testpin", "alex", "Pinned for the layout test", 1, in: "direct")])
        case "/api/v4/channels/dm/pinned":
            payload = PresentationFixture.page([])
        case "/api/v4/channels/direct/posts":
            payload = PresentationFixture.page([PresentationFixture.post("privatehello", "lina", "Hello", 2, in: "direct")])
        case "/api/v4/channels/dm/posts":
            payload = PresentationFixture.page([PresentationFixture.post("dmhello", "alex", "Hello", 1, in: "dm")])
        case "/api/v4/channels/software/stats", "/api/v4/channels/general/stats": payload = ["member_count": 4]
        case "/api/v4/files/search": payload = ["order": [], "file_infos": [:]] as [String: Any]
        case "/api/v4/channels/tracking/stats": payload = ["member_count": 86]
        case "/api/v4/users/sam/preferences": payload = []
        case "/api/v4/users/sam/posts/flagged":
            payload = PresentationFixture.page([
                PresentationFixture.post("dmhello", "alex", "The new plots are ready for Friday’s review.", 18, in: "dm"),
                PresentationFixture.replies[1], PresentationFixture.history[1],
                PresentationFixture.post("report", "lina", "", -15000, in: "alignment", files: [PresentationFixture.file("review", "alignment-review.pdf")])
            ])
        case "/api/v4/users/reader/preferences":
            let ids = (0..<MattermostClient.pageSize).map { "save\($0)" } + ["directone"]
            payload = ids.map { ["name": $0, "category": "flagged_post", "value": "true"] }
        case "/api/v4/users/reader/posts/flagged":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(Set(query.map(\.name)), ["page", "per_page"])
            XCTAssertTrue(query.contains(.init(name: "per_page", value: String(MattermostClient.pageSize))))
            let first = PresentationFixture.post("save0", "alex", "Saved channel message", 2)
            if query.contains(.init(name: "page", value: "0")) {
                // A short page can precede older saves when channel permissions change.
                payload = PresentationFixture.page([first])
            } else {
                XCTAssertTrue(query.contains(.init(name: "page", value: "1")))
                payload = PresentationFixture.page([first, PresentationFixture.post("directone", "lina", "Saved DM", 1, in: "direct")])
            }
        case "/api/v4/posts/directone":
            payload = PresentationFixture.post("directone", "lina", "Saved DM", 1, in: "direct")
        case let path where path.hasPrefix("/api/v4/files/") && path.hasSuffix("/thumbnail"):
            status = 404
            payload = ["message": "No server thumbnail"]
        case "/api/v4/files/plot":
            // The Inbox feed shows every card's attachments, so it may ask for this file on any screen.
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        default:
            XCTFail("Unexpected presentation request \(request.httpMethod ?? "") \(url.path)")
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        do {
            let bytes = try JSONSerialization.data(withJSONObject: payload)
            let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}
