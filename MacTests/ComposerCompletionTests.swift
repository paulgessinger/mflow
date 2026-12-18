#if os(macOS)
import AppKit
#endif
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

@MainActor
final class ComposerCompletionTests: XCTestCase {
    func testMentionContextAndSearchQuality() throws {
        typealias Fixture = PresentationFixture
        let people: [MMUser] = try Fixture.decode([
            Fixture.person("alex", "Alex"), Fixture.person("alexandra", "Zoë García"),
            Fixture.person("alice", "Alice"), Fixture.person("me", "Me"),
            Fixture.person("sam", "Sam"), Fixture.person("zara", "Zara")
        ])
        let users = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        let posts: [MMPost] = try Fixture.decode([
            Fixture.post("root", "alexandra", "", 1),
            Fixture.post("reply", "zara", "", 2, root: "root"),
            Fixture.post("later", "sam", "", 3),
            Fixture.post("other", "alex", "", 4, in: "elsewhere"),
            Fixture.post("own", "me", "", 5)
        ])
        let thread = MentionRanking(me: "me", partner: nil, channelID: "tracking", rootID: "root",
                                    posts: posts, recentDMs: ["alice"])
        XCTAssertEqual(thread.suggestions(users, query: "").map(\.id), ["alexandra", "zara", "sam", "alice", "alex", "me"])
        XCTAssertEqual(thread.suggestions(users, query: "al").first?.id, "alexandra")
        XCTAssertEqual(thread.suggestions(users, query: "ALEX").first?.id, "alex")
        XCTAssertEqual(thread.suggestions(users, query: "garc").first?.id, "alexandra")
        let channel = MentionRanking(me: "me", partner: nil, channelID: "tracking", rootID: nil,
                                     posts: posts, recentDMs: ["alice"])
        XCTAssertEqual(channel.suggestions(users, query: "").first?.id, "sam")
        let dm = MentionRanking(me: "me", partner: "alice", channelID: "tracking", rootID: nil,
                                posts: posts, recentDMs: [])
        XCTAssertEqual(dm.suggestions(users, query: "").first?.id, "alice")
    }

    func testMentionChannelSearchMergesFreshProfilesBeforeLimiting() throws {
        typealias Fixture = PresentationFixture
        let people: [MMUser] = try Fixture.decode((0..<10).map { Fixture.person("ann" + String($0), "Ann") })
        let members: [MMUser] = try Fixture.decode([Fixture.person("ann9", "Updated"), Fixture.person("anna", "Anna")])
        let ranking = MentionRanking(me: "me", partner: nil, channelID: "tracking", rootID: nil, posts: [], recentDMs: [])
        let results = ranking.suggestions(Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) }), query: "ann", members: members)
        XCTAssertEqual(results.map(\.id), ["ann9", "anna", "ann0", "ann1", "ann2", "ann3", "ann4"])
        XCTAssertEqual(results.first?.displayName, "Updated")
    }

    func testTypedSmileyConversion() {
        func converted(_ new: String, _ old: String) -> String? { ComposerToken.convertingSmiley(typed: new, after: old)?.text }
        XCTAssertEqual(converted("hi :) ", "hi :)"), "hi 🙂 ")
        XCTAssertEqual(ComposerToken.convertingSmiley(typed: "hi :) ", after: "hi :)")?.caret, NSRange(location: 6, length: 0))
        XCTAssertEqual(converted("a :), b", "a :) b"), "a 🙂, b")
        XCTAssertEqual(ComposerToken.convertingSmiley(typed: "a :), b", after: "a :) b")?.caret, NSRange(location: 5, length: 0))
        XCTAssertNil(converted("hi :)x", "hi :)"))
        XCTAssertNil(converted("hi :", "hi :)"))
        XCTAssertNil(converted("`:) ", "`:)"))
        XCTAssertNil(converted("x:) ", "x:)"))
    }

    func testSmileyBoundariesAndLiterals() {
        for (face, emoji) in [(":D", "😁"), (":-D", "😁"), (":)", "🙂"), (";)", "😉"), (":P", "😛"),
                              (":(", "🙁"), (":'(", "😢"), (":O", "😮"), ("<3", "❤️")] {
            XCTAssertEqual(ComposerToken.finishingSmiley(in: face), emoji)
            XCTAssertEqual(ComposerToken.finishingSmiley(in: "👋 hello " + face), "👋 hello " + emoji)
        }
        for literal in ["https://host/:D", "x:D", "[:D", "`code :D", "~~~swift\n:D", "\\:D", ":Dancer:", ":party:"] {
            XCTAssertEqual(ComposerToken.finishingSmiley(in: literal), literal)
        }
    }

    func testTokensFollowCaretAndRespectLiteralText() throws {
        let text = "👋 ask (@alison), then #gene and ~physics"
        let fragment = (text as NSString).range(of: "@al")
        let token = try XCTUnwrap(ComposerToken(text, selection: NSRange(location: NSMaxRange(fragment), length: 0)))
        XCTAssertEqual(token.query, "al")
        let (replacement, range) = try XCTUnwrap(token.insertion(of: "alex", into: text))
        XCTAssertEqual((text as NSString).replacingCharacters(in: range, with: replacement), "👋 ask (@alex), then #gene and ~physics")
        for literal in ["mail@example", "https://host/#slug", "`literal @sam", "```swift\n#test", "~~~\n#test", "\\~escaped"] {
            XCTAssertNil(ComposerToken(literal, selection: NSRange(location: (literal as NSString).length, length: 0)), literal)
        }
        for content in ["`code` @", "```\nliteral\n```\n~", "(#"] {
            let token = try XCTUnwrap(ComposerToken(content, selection: NSRange(location: (content as NSString).length, length: 0)))
            XCTAssertEqual(token.query, "")
        }
        XCTAssertNil(ComposerToken(text, selection: fragment))
    }

    func testStandardReactionNamesAndCustomEmojiShareTheIndex() {
        let index = EmojiSearch(customNames: ["party-parrot"])
        XCTAssertEqual(EmojiSearch.unicode(for: "crab"), "🦀")
        XCTAssertEqual(index.matches("🦀", exact: true), ["crab"])
        XCTAssertEqual(EmojiSearch.insertion(for: "thumbsup_medium_skin_tone"), "👍🏽")
        XCTAssertEqual(index.matches("+1", exact: true), ["thumbsup"])
        XCTAssertEqual(EmojiSearch.insertion(for: "party-parrot"), ":party-parrot:")
        XCTAssertEqual(index.matches("party-parrot", exact: true), ["party-parrot"])
    }

    func testShortcodeSearchAndReplacementRespectTheCaretAndAlias() throws {
        let index = EmojiSearch(customNames: ["damaged", "party-parrot", "smile-today"])
        XCTAssertEqual(index.matches(":ROFL:").first, "rolling_on_the_floor_laughing")
        XCTAssertEqual(EmojiSearch.unicode(for: "rofl"), "🤣")
        XCTAssertEqual(index.matches("party parrot"), ["party-parrot"])
        XCTAssertEqual(index.matches("thumbs up").first, "thumbsup")
        XCTAssertEqual(index.matches("dam", exact: true), [])
        XCTAssertEqual(index.matches("dam"), ["damaged"])

        let draft = "👋 :dam_old:, okay"
        let caret = NSMaxRange((draft as NSString).range(of: ":dam"))
        let token = try XCTUnwrap(ComposerToken(draft, selection: NSRange(location: caret, length: 0)))
        XCTAssertFalse(token.closedShortcode)
        let (insert, range) = try XCTUnwrap(token.insertion(of: "damaged", into: draft))
        XCTAssertEqual((draft as NSString).replacingCharacters(in: range, with: insert), "👋 :damaged:, okay")
        for (content, closed) in [(":damaged:", true), (":dam", false), (":+1", false)] {
            let token = try XCTUnwrap(ComposerToken(content, selection: NSRange(location: (content as NSString).length, length: 0)))
            XCTAssertEqual(token.closedShortcode, closed)
            XCTAssertEqual(token.trigger, ":")
        }
        for literal in ["https:", "https://server:443", "10:30", "`code :dam", "[image](:dam", "\\:dam"] {
            XCTAssertNil(ComposerToken(literal, selection: NSRange(location: (literal as NSString).length, length: 0)), literal)
        }
    }

    #if os(macOS)
    func testInboxAndChannelEditorsKeepFocusAndCompleteWithKeyboard() async throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let me = try decoder.decode(MMUser.self, from: Data(#"{"id":"u","username":"alice","first_name":"Alice"}"#.utf8))
        func channel(_ name: String, team: String) throws -> MMChannel {
            let fields: [String: Any] = ["id": team + name, "team_id": team, "name": name, "display_name": name,
                                         "type": "O", "last_post_at": 1000]
            return try decoder.decode(MMChannel.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let selected = try channel("general", team: "physics")
        let store = ChatStore()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: configuration)
        store.apply(WorkspaceSnapshot(user: me, channels: [selected, try channel("archive", team: "physics"),
                                                           try channel("algebra", team: "another")]), client: client)

        var submits = 0
        let text = Binding(get: { store.draftText(in: selected.id) }, set: { store.setDraftText($0, in: selected.id) })
        let roots: [AnyView] = [
            AnyView(ChannelComposer(store: store, key: selected.id, channelID: selected.id, rootID: nil, placeholder: "Message",
                                    text: text, isSending: false, send: { submits += 1 })),
            AnyView(InboxReplyField(text: text, store: store, channelID: selected.id, placeholder: "Reply", focusRequest: nil,
                                    onBegin: {}, onEnd: {}, escape: {}, editLast: {}, submit: { _ in submits += 1 }))
        ]
        for root in roots {
            let priorSubmits = submits
            store.setDraftText("", in: selected.id)
            let window = NSWindow(contentViewController: NSHostingController(rootView: root))
            window.setContentSize(.init(width: 600, height: 180))
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(80))
            func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
                if let wanted = view as? T { return wanted }
                for child in view.subviews { if let found = find(type, in: child) { return found } }
                return nil
            }
            let content = try XCTUnwrap(window.contentView)
            let field = find(InboxReplyField.Field.self, in: content)
            if let field { XCTAssertTrue(window.makeFirstResponder(field)) }
            let editor = try XCTUnwrap(field?.currentEditor() as? CompletingTextView ?? find(CompletingTextView.self, in: content))
            XCTAssertTrue(window.makeFirstResponder(editor))
            func key(_ characters: String, code: UInt16) {
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                            timestamp: .zero, windowNumber: window.windowNumber, context: nil,
                                            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
                window.sendEvent(event)
            }
            editor.insertText("#", replacementRange: editor.selectedRange())
            XCTAssertFalse(window.childWindows?.isEmpty ?? true)
            XCTAssertTrue(window.firstResponder === editor)
            key("\u{f701}", code: 125)
            key("\t", code: 48)
            XCTAssertEqual(text.wrappedValue, "#general ", "Down and Tab choose the second channel in the current team")
            editor.insertText("~ar", replacementRange: editor.selectedRange())
            key("\r", code: 36)
            XCTAssertEqual(text.wrappedValue, "#general ~archive ")
            editor.insertText("@", replacementRange: editor.selectedRange())
            key("\r", code: 36)
            XCTAssertEqual(text.wrappedValue, "#general ~archive @alice ")
            editor.insertText("#", replacementRange: editor.selectedRange())
            key("\u{1b}", code: 53)
            XCTAssertTrue(window.childWindows?.isEmpty ?? true)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertTrue(text.wrappedValue.hasSuffix("#"))
            XCTAssertEqual(submits, priorSubmits)
            editor.insertText("ge", replacementRange: editor.selectedRange())
            let popup = try XCTUnwrap(window.childWindows?.first { $0.isVisible && $0.accessibilityLabel() == "Suggested channels" })
            let list = try XCTUnwrap(popup.contentView)
            list.layoutSubtreeIfNeeded()
            popup.displayIfNeeded()
            let point = list.convert(NSPoint(x: list.bounds.midX, y: list.bounds.midY), to: nil)
            func click(_ type: NSEvent.EventType, at location: NSPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: popup.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            popup.sendEvent(try click(.leftMouseDown, at: point))
            popup.sendEvent(try click(.leftMouseDragged, at: .zero))
            popup.sendEvent(try click(.leftMouseUp, at: .zero))
            XCTAssertTrue(text.wrappedValue.hasSuffix("#ge"))
            popup.sendEvent(try click(.leftMouseDown, at: point))
            popup.sendEvent(try click(.leftMouseUp, at: point))
            XCTAssertTrue(text.wrappedValue.hasSuffix("#general "), "\(field == nil ? "Channel" : "Inbox") editor: \(text.wrappedValue)")
            XCTAssertTrue(window.firstResponder === editor)

            editor.insertText(":D", replacementRange: editor.selectedRange())
            XCTAssertTrue(window.childWindows?.isEmpty ?? true)
            key(" ", code: 49)
            XCTAssertTrue(text.wrappedValue.hasSuffix("😁 "), text.wrappedValue)
            editor.insertText(";)", replacementRange: editor.selectedRange())
            editor.insertText("!", replacementRange: editor.selectedRange())
            XCTAssertTrue(text.wrappedValue.hasSuffix("😉!"))
            editor.insertText(" ", replacementRange: editor.selectedRange())
            editor.insertText(":party-par", replacementRange: editor.selectedRange())
            func emojiPanel() -> NSWindow? {
                window.childWindows?.first { $0.isVisible && $0.accessibilityLabel() == "Suggested emoji" }
            }
            func hasArtwork(_ view: NSView) -> Bool {
                view.layer?.animation(forKey: "frames") is CAKeyframeAnimation || view.subviews.contains(where: hasArtwork)
            }
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if let list = emojiPanel()?.contentView {
                    list.layoutSubtreeIfNeeded()
                    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || hasArtwork(list) { break }
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            let emojiList = try XCTUnwrap(emojiPanel()?.contentView, "The popup updates when the custom catalog arrives")
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                XCTAssertTrue(hasArtwork(emojiList), "The suggestion displays the server's animated artwork")
            }
            key("\t", code: 48)
            XCTAssertTrue(text.wrappedValue.hasSuffix(":party-parrot: "))
            editor.insertText(":rofl", replacementRange: editor.selectedRange())
            key("\r", code: 36)
            XCTAssertTrue(text.wrappedValue.hasSuffix(":party-parrot: 🤣 "))
            XCTAssertEqual(submits, priorSubmits)
            editor.insertText(":party-parrot:", replacementRange: editor.selectedRange())
            XCTAssertNotNil(emojiPanel(), "Typing the closing colon previews the exact match")
            try await Task.sleep(for: .milliseconds(40))
            key("\r", code: 36)
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(submits, priorSubmits + 1, "Return sends a manually completed shortcode")
        }
    }
    #endif
}
