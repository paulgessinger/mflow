import Foundation
import MFlowCore
import XCTest
@testable import MFlowChat

final class MessageTextTests: XCTestCase {
    private let text = MessageText(emoji: EmojiTable("🎉\ttada\n👍\t+1\tthumbsup\n"))

    func testInlineFormatting() {
        let cases = [
            "plain": "plain", "**bold** and *it*": "<b>bold</b> and <i>it</i>", "~~gone~~": "<s>gone</s>",
            "***both***": "<b><i>both</i></b>", "a `x < y` b": "a <tt>x &lt; y</tt> b",
            "hit_map_v2 and my_file_name.root": "hit_map_v2 and my_file_name.root", "_word_": "<i>word</i>",
            "2 * 3 * 4": "2 * 3 * 4", "**open": "**open", "`open": "`open", "\\*literal\\*": "*literal*",
            "great :tada: :+1: :nope:": "great 🎉 👍 :nope:", "at 12:30:45": "at 12:30:45",
            "hi @lena.h, ok": "hi <b>@lena.h</b>, ok", "me@example.com": "me@example.com",
            "<b>&\"'": "&lt;b&gt;&amp;&quot;&#39;",
        ]
        for (source, expected) in cases { XCTAssertEqual(text.inline(source), expected, source) }
    }

    func testGIFs() throws {
        let gif = try XCTUnwrap(URL(string: "https://media.giphy.com/media/abc/200.gif"))
        XCTAssertEqual(text.blocks("![Happy \\[cat\\]](\(gif))").count, 1)
        XCTAssertEqual(text.blocks("![cat](\(gif))"), [.gif(gif, title: "cat")])
        XCTAssertEqual(text.blocks("\(gif)"), [.gif(gif, title: "GIF")])
        XCTAssertEqual(text.blocks("Look:\n![cat](\(gif))\nNice"), [.text("Look:"), .gif(gif, title: "cat"), .text("Nice")])
        guard case .text? = text.blocks("a ![cat](\(gif)) b").first, case .gif? = text.blocks("a ![cat](\(gif)) b").last else { return XCTFail("Text around it stays") }
        // Other addresses stay links: fetching them would tell their owner who reads the message.
        for address in ["http://media.giphy.com/a.gif", "https://example.com/a.gif", "https://media.giphy.com.example.com/a.gif", "https://me@media.giphy.com/a.gif", "https://media.giphy.com/a.png"] {
            XCTAssertFalse(text.blocks("![x](\(address))").contains { if case .gif = $0 { true } else { false } }, address)
        }
        let written = GIF(address: gif, title: "a [b] \\c", preview: gif, ratio: 1).markdown
        XCTAssertEqual(text.blocks(written), [.gif(gif, title: "a b c")])
    }

    func testFindingGIFs() throws {
        let answer = """
        {"data":[{"id":"JIX9","title":"Happy Cat GIF by X","images":{"fixed_width_downsampled":{"url":"https://media2.giphy.com/media/v1.abc/JIX9/200w_d.gif?cid=1&rid=200w_d.gif","width":"200","height":"100"}}},
                 {"id":"../x","title":"","images":{"fixed_width":{"url":"https://media2.giphy.com/media/x/200w.gif","width":"200","height":"100"}}},
                 {"id":"other","title":"","images":{"fixed_width":{"url":"https://example.com/200w.gif","width":"200","height":"100"}}}],
         "pagination":{"total_count":3}}
        """
        let found = try GiphySource.decode(Data(answer.utf8))
        XCTAssertEqual(found.map(\.title), ["Happy Cat GIF by X"])
        XCTAssertEqual(found[0].address.absoluteString, "https://media.giphy.com/media/JIX9/200.gif")
        XCTAssertEqual(found[0].ratio, 2)
        XCTAssertEqual(GiphySource.address(" a&b ", from: 24, key: "k").absoluteString, "https://api.giphy.com/v1/gifs/search?api_key=k&limit=24&offset=24&rating=g&q=a%26b")
        XCTAssertEqual(GiphySource.address("", from: 0, key: "k").path, "/v1/gifs/trending")
    }

    /// Run with MFLOW_NETWORK_TESTS=1 ./build.sh --test
    func testFetchingGIFs() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MFLOW_NETWORK_TESTS"] != nil)
        let source = GiphySource(server: URL(string: "https://chat.invalid")!, token: "none")
        let data = try await source.data(URL(string: "https://media.giphy.com/media/JIX9t2j0ZTN9S/200.gif")!)
        XCTAssertTrue(data.starts(with: Data("GIF8".utf8)))
        do { _ = try await source.data(URL(string: "https://media.giphy.com/media/missing-000/200.gif")!); XCTFail("There is no such GIF") } catch {}
        do { _ = try await source.data(URL(string: "https://example.com/a.gif")!); XCTFail("Not a known place") } catch {}
        let isAvailable = await source.isAvailable()
        XCTAssertFalse(isAvailable)
    }

    func testEmojiSuggestions() {
        let table = EmojiTable("🍊\ttangerine\n🌮\ttaco\n🎉\ttada\n🎍\tdecoration_ta\n")
        XCTAssertEqual(table.suggestions("ta", custom: ["ta_custom"], recent: ["taco"]).map(\.name), ["taco", "tada", "ta_custom", "tangerine", "decoration_ta"])
    }

    func testMentionCompletion() {
        func query(_ text: String) -> String? { Completion(before: text).flatMap { $0.kind == .mention ? $0.query : nil } }
        XCTAssertEqual(query("@"), "")
        XCTAssertEqual(query("hi @le"), "le")
        XCTAssertEqual(query("(@lena.h"), "lena.h")
        XCTAssertEqual(query("é\n**@Tomás"), "Tomás")
        XCTAssertEqual(Completion(before: "hi @le")?.length, 3)
        for text in ["me@exa", "@lena ", "@lena:", "`@le", "[x](@le", "@a+b", "lena"] { XCTAssertNil(query(text), text) }
    }

    func testMentions() {
        XCTAssertEqual(text.mentions(in: "@lena.h, see `@all` and *@Marco*. me@example.com @here\n```\n@channel\n```"), ["lena.h", "Marco", "here"])
        guard case .text(let shown)? = text.blocks("@lena and @alex", isMe: { $0 == "alex" }).first else { return XCTFail("No text") }
        XCTAssertEqual(shown.markup, "<b>@lena</b> and <span background=\"#e08a1e\" bgalpha=\"35%\"><b>@alex</b></span>")
    }

    func testEmojiCompletion() {
        func query(_ text: String) -> String? { Completion(before: text)?.query }
        XCTAssertEqual(query(":smi"), "smi")
        XCTAssertEqual(query("so (:thumbs_u"), "thumbs_u")
        XCTAssertEqual(Completion(before: "é :tada:")?.isClosed, true)
        XCTAssertEqual(Completion(before: "é :tada:")?.length, 6)
        XCTAssertEqual(Completion(before: ":+1")?.length, 3)
        for text in ["", ":", ":s", ":D", "12:30", "http://", "a:smile", "`:smi", ": smile", ":smile: x", "::"] { XCTAssertNil(query(text), text) }
        XCTAssertEqual(query("`code` :smi"), "smi")
    }

    func testLinks() {
        XCTAssertEqual(text.inline("[job **42**](https://x.org/a_b?c=1&d=2)"), "<a href=\"https://x.org/a_b?c=1&amp;d=2\">job <b>42</b></a>")
        XCTAssertEqual(text.inline("see https://x.org/a_(b), ok"), "see <a href=\"https://x.org/a_(b)\">https://x.org/a_(b)</a>, ok")
        XCTAssertEqual(text.inline("(https://x.org)"), "(<a href=\"https://x.org\">https://x.org</a>)")
        XCTAssertEqual(text.inline("![plot](https://x.org/p.png \"t\")"), "<a href=\"https://x.org/p.png\">▧ plot</a>")
        // Links that could open a local file or another program stay text.
        for address in ["file:///etc/passwd", "javascript:alert(1)", "ssh://host", "relative"] {
            XCTAssertEqual(text.inline("[here](\(address))"), "here")
        }
        XCTAssertEqual(text.inline("[https://x.org](https://y.org)"), "<a href=\"https://x.org\">https://x.org</a>")
    }

    func testBlocks() {
        XCTAssertEqual(text.blocks("one\n\n> said\n> twice\n\nafter\n```python\na = '<'\n```\n- item\n- [x] done"), [
            .text("one"), .quote("said\ntwice"), .text("after"), .code("a = '<'"), .text("  • item\n  ☑ done")])
        XCTAssertEqual(text.blocks("| a | long |\n|---|:-:|\n| wide | b |"), [.code("a      long\nwide   b")])
        XCTAssertEqual(text.blocks("# Title"), [.text("<span size=\"larger\" weight=\"bold\">Title</span>")])
        XCTAssertEqual(text.blocks("```\nunclosed"), [.code("unclosed")])
        XCTAssertEqual(text.blocks(""), [])
    }

    func testIntegrationText() throws {
        let json = #"{"id":"a","channel_id":"c","user_id":"u","message":"","create_at":0,"props":{"attachments":[{"title":"Build 42","title_link":"https://x.org/42","text":"failed","fields":[{"title":"Branch","value":"main"},{"title":"Tries","value":2}]},{"fallback":"plain"}]}}"#
        let post = try JSONDecoder().decode(MMPost.self, from: Data(json.utf8))
        XCTAssertEqual(text.blocks(for: post), [
            .text("<b><a href=\"https://x.org/42\">Build 42</a></b>\nfailed\n<b>Branch</b> main\n<b>Tries</b> 2"), .text("plain")])
    }

    func testCustomEmoji() {
        XCTAssertEqual(text.blocks("**a :logo:** :tada: :logo: \u{FFFC}:other:\n> :b:", custom: ["logo", "b"]), [
            .text(RichText("<b>a \u{FFFC}</b> 🎉 \u{FFFC} :other:", emoji: ["logo", "logo"])), .quote(RichText("\u{FFFC}", emoji: ["b"]))])
        let table = EmojiTable("👍\t+1\tthumbsup\n👍🏿\t+1_dark_skin_tone\n🌅\tsunrise_over_up\n")
        XCTAssertEqual(table.all.map(\.names), [["+1", "thumbsup"], ["sunrise_over_up"]])
        XCTAssertEqual(table.matching("UP", custom: ["up", "cern", "upgrade"]).map(\.name), ["up", "upgrade", "+1", "sunrise_over_up"])
        XCTAssertEqual(table.matching("thumbs", custom: []).map(\.glyph), ["👍"])
        XCTAssertEqual(table.matching(" ", custom: ["up"]), [])
    }

    func testLargeEmoji() {
        func isOnlyEmoji(_ source: String) -> Bool {
            guard case .text(let rich)? = text.blocks(source, custom: ["logo"]).first else { return false }
            return rich.isOnlyEmoji
        }
        for yes in [":tada:", "👍🏽 ❤️", ":logo: 🎉", "👩‍🔬", "🇨🇭"] { XCTAssertTrue(isOnlyEmoji(yes), yes) }
        for no in ["1", "# 1", "ok 👍", "©", String(repeating: "👍", count: 4)] { XCTAssertFalse(isOnlyEmoji(no), no) }
    }

    func testTypedFaces() {
        XCTAssertEqual(text.inline("works :) <3 and :-D"), "works 🙂 ❤️ and 😁")
        for same in ["f(a:)", "key:D", ":Dancer", "a ;)b", "x <3x"] { XCTAssertEqual(text.inline(same), MessageText.escape(same)) }
        XCTAssertEqual(text.inline("`:)`"), "<tt>:)</tt>")
    }

    func testLongHostileInputStaysFast() {
        for pattern in ["*", "**a", "_a ", "[", "[a](", "`", "~~", ":a", "@", "> ", "((", "\\"] {
            let source = String(repeating: pattern, count: 16_000 / pattern.count)
            let start = ContinuousClock.now
            _ = text.blocks(source)
            XCTAssertLessThan(start.duration(to: .now), .seconds(3), pattern)
        }
    }
}
