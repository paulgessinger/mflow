import Foundation
import MFlowCore

/// Pango markup, the rich text GTK labels accept. Each `placeholder` in it stands for one of the server's own emoji.
package struct RichText: Hashable, Sendable, ExpressibleByStringLiteral {
    package static let placeholder: Unicode.Scalar = "\u{FFFC}"
    package let markup: String
    /// The names of those emoji, in order.
    package let emoji: [String]

    package init(_ markup: String, emoji: [String] = []) { self.markup = markup; self.emoji = emoji }
    package init(stringLiteral value: String) { self.init(value) }

    /// One to three emoji and nothing else, which are shown larger, as on the Mac.
    package var isOnlyEmoji: Bool {
        let shown = markup.filter { !$0.isWhitespace }
        return (1...3).contains(shown.count) && shown.allSatisfy { character in
            let scalars = character.unicodeScalars
            return scalars.first == Self.placeholder || scalars.first!.properties.isEmojiPresentation
                || scalars.contains("\u{FE0F}") && scalars.first!.properties.isEmoji
        }
    }
}

/// The parts of a message that are laid out below each other.
package enum MessageBlock: Hashable, Sendable {
    case text(RichText), quote(RichText), code(String), gif(URL, title: String)
}

/// Turns Mattermost's Markdown into blocks.
package struct MessageText {
    private let emoji: EmojiTable
    package init(emoji: EmojiTable) { self.emoji = emoji }

    /// The emoji itself, or its name when the server defines its own picture for it.
    package func plainEmoji(_ name: String) -> String { emoji[name] ?? ":\(name):" }

    package static func escape(_ text: some StringProtocol) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            case "\n", "\t": result.unicodeScalars.append(scalar)
            // Pango rejects markup that contains control characters.
            case _ where scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) || scalar == RichText.placeholder: break
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    // MARK: - Blocks

    /// `isMe` tells which mentions to point out.
    package func blocks(for post: MMPost, custom: Set<String> = [], isMe: @escaping (String) -> Bool = { _ in false }) -> [MessageBlock] {
        ([post.message] + Self.attachments(in: post.properties)).flatMap { blocks($0, custom: custom, isMe: isMe) }
    }

    /// The names a message mentions, apart from those in code.
    package func mentions(in source: String) -> [String] {
        var names: [String] = []
        _ = blocks(source) { names.append($0); return false }
        return names
    }

    /// Bots and integrations put their text into message attachments instead of the message.
    static func attachments(in properties: [String: MMJSONValue]) -> [String] {
        guard case .array(let attachments)? = properties["attachments"] else { return [] }
        return attachments.compactMap { attachment in
            guard case .object(let values) = attachment else { return nil }
            func text(_ values: [String: MMJSONValue], _ key: String) -> String? {
                switch values[key] {
                case .string(let value)? where !value.isEmpty: value
                case .number(let value)?: value.formatted()
                default: nil
                }
            }
            let title = text(values, "title").map { title in text(values, "title_link").map { "**[\(title)](\($0))**" } ?? "**\(title)**" }
            var parts = [text(values, "pretext"), text(values, "author_name"), title, text(values, "text")].compactMap { $0 }
            if case .array(let fields)? = values["fields"] {
                for case .object(let field) in fields {
                    parts.append([text(field, "title").map { "**\($0)**" }, text(field, "value")].compactMap { $0 }.joined(separator: " "))
                }
            }
            return parts.isEmpty ? text(values, "fallback") : parts.joined(separator: "\n")
        }
    }

    package func blocks(_ source: String, custom: Set<String> = [], isMe: @escaping (String) -> Bool = { _ in false }) -> [MessageBlock] {
        var emoji = Found(custom: custom, isMe: isMe)
        var result: [MessageBlock] = []
        var text: [String] = [], quote: [String] = []
        func flush() {
            while text.first?.isEmpty == true { text.removeFirst() }
            while text.last?.isEmpty == true { text.removeLast() }
            if !text.isEmpty { result.append(.text(RichText(text.joined(separator: "\n"), emoji: emoji.take()))) }
            if !quote.isEmpty { result.append(.quote(RichText(quote.joined(separator: "\n"), emoji: emoji.take()))) }
            var shown: Set<URL> = []
            result += emoji.gifs.filter { shown.insert($0.address).inserted }.prefix(3).map { .gif($0.address, title: $0.title) }
            emoji.gifs = []
            text = []; quote = []
        }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            index += 1
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let fence = String(trimmed.prefix(3))
                // A one-line fence such as ```text``` is inline code.
                if !trimmed.dropFirst(3).contains(fence) {
                    flush()
                    var code: [String] = []
                    while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { code.append(lines[index]); index += 1 }
                    index += 1
                    result.append(.code(code.joined(separator: "\n")))
                    continue
                }
            }
            // Columns only line up in a monospaced block.
            if trimmed.hasPrefix("|"), index < lines.count, Self.isTableRule(lines[index]) {
                flush()
                var table = [trimmed]
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    if !Self.isTableRule(lines[index]) { table.append(lines[index].trimmingCharacters(in: .whitespaces)) }
                    index += 1
                }
                result.append(.code(Self.align(table)))
                continue
            }
            if trimmed.hasPrefix(">") {
                if quote.isEmpty { flush() }
                quote.append(inline(trimmed.dropFirst().trimmingCharacters(in: .whitespaces), &emoji))
                continue
            }
            if !quote.isEmpty { flush() }
            let markup = formatted(line, trimmed, &emoji)
            if emoji.isOnlyGIF(markup) { flush() } else { text.append(markup) }
        }
        flush()
        return result
    }

    private func formatted(_ line: String, _ trimmed: String, _ emoji: inout Found) -> String {
        let hashes = trimmed.prefix { $0 == "#" }.count
        if (1...6).contains(hashes), trimmed.dropFirst(hashes).first == " " {
            let title = inline(trimmed.dropFirst(hashes).trimmingCharacters(in: .whitespaces), &emoji)
            return hashes <= 2 ? "<span size=\"larger\" weight=\"bold\">\(title)</span>" : "<b>\(title)</b>"
        }
        if trimmed.count >= 3, Set(trimmed).count == 1, "-*_".contains(trimmed.first!) { return "────────" }
        if let marker = trimmed.first, "-*+".contains(marker), trimmed.dropFirst().first == " " {
            let indent = String(repeating: " ", count: line.prefix { $0 == " " || $0 == "\t" }.count)
            var item = trimmed.dropFirst(2)
            var bullet = "•"
            for (box, symbol) in [("[ ] ", "☐"), ("[x] ", "☑"), ("[X] ", "☑")] where item.hasPrefix(box) { bullet = symbol; item = item.dropFirst(4) }
            return "\(indent)  \(bullet) \(inline(String(item), &emoji))"
        }
        return inline(line, &emoji)
    }

    private static func isTableRule(_ line: String) -> Bool {
        let line = line.trimmingCharacters(in: .whitespaces)
        return line.contains("-") && line.contains("|") && line.allSatisfy { "|-: ".contains($0) }
    }

    private static func align(_ rows: [String]) -> String {
        let cells = rows.map { row in
            var parts = row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.first == "" { parts.removeFirst() }
            if parts.last == "" { parts.removeLast() }
            return parts
        }
        let columns = cells.map(\.count).max() ?? 0
        let widths = (0..<columns).map { column in cells.map { column < $0.count ? $0[column].count : 0 }.max() ?? 0 }
        return cells.map { row in
            row.enumerated().map { $1 + String(repeating: " ", count: widths[$0] - $1.count) }.joined(separator: "   ")
                .replacingOccurrences(of: " +$", with: "", options: .regularExpression)
        }.joined(separator: "\n")
    }

    // MARK: - Inline

    /// Typed faces that Mattermost shows as emoji, as in the Mac app's message box.
    private static let smileys = [
        ":D": "😁", ":-D": "😁", ":)": "🙂", ":-)": "🙂", ";)": "😉", ";-)": "😉", ":P": "😛", ":-P": "😛", ":p": "😛", ":-p": "😛",
        ":(": "🙁", ":-(": "🙁", ":'(": "😢", ":’(": "😢", ":O": "😮", ":-O": "😮", ":o": "😮", ":|": "😐", "<3": "❤️"
    ]

    /// The server's own emoji and the GIFs met so far.
    private struct Found {
        let custom: Set<String>
        var isMe: (String) -> Bool = { _ in false }
        var names: [String] = []
        var gifs: [(address: URL, title: String)] = []

        mutating func add(_ address: String, title: String) {
            if let url = URL(string: address), GIF.accepts(url) { gifs.append((url, title)) }
        }
        /// Whether a line is nothing but the link to a GIF, which the GIF itself then replaces.
        func isOnlyGIF(_ markup: String) -> Bool {
            guard let gif = gifs.last else { return false }
            let address = MessageText.escape(gif.address.absoluteString)
            return [address, "▧ " + MessageText.escape(gif.title)].contains { markup.trimmingCharacters(in: .whitespaces) == "<a href=\"\(address)\">\($0)</a>" }
        }
        mutating func take() -> [String] { defer { names = [] }; return names }
    }

    package func inline(_ source: String) -> String {
        var found = Found(custom: [])
        return inline(source, &found)
    }

    private func inline(_ source: String, _ found: inout Found) -> String {
        let characters = Array(source)
        return inline(characters[...], depth: 0, &found)
    }

    private func inline(_ text: ArraySlice<Character>, depth: Int, _ found: inout Found) -> String {
        var result = "", plain = ""
        var position = text.startIndex
        // Delimiters known to have no partner further on, so long runs stay linear.
        var unmatched: Set<String> = []
        func flush() { result += Self.escape(plain); plain = "" }
        func emit(_ markup: String, next: Int) { flush(); result += markup; position = next }
        func isWord(_ index: Int) -> Bool { text.indices.contains(index) && (text[index].isLetter || text[index].isNumber) }
        func starts(_ string: String, at index: Int) -> Bool { text[index...].starts(with: string) }
        func find(_ string: String, from index: Int) -> Int? {
            guard index <= text.endIndex, !unmatched.contains(string) else { return nil }
            var index = index
            while index < text.endIndex {
                if starts(string, at: index) { return index }
                index += 1
            }
            unmatched.insert(string)
            return nil
        }

        while position < text.endIndex {
            let character = text[position]
            let next = position + 1
            switch character {
            case "\\" where next < text.endIndex && text[next].isPunctuation || next < text.endIndex && "`~$^+|<>=".contains(text[next]):
                plain.append(text[next])
                position += 2
                continue
            case "`":
                let count = text[position...].prefix { $0 == "`" }.count
                if let close = find(String(repeating: "`", count: count), from: position + count), close > position + count {
                    let code = String(text[(position + count)..<close])
                    emit("<tt>\(Self.escape(code))</tt>", next: close + count)
                    continue
                }
                plain += String(repeating: "`", count: count)
                position += count
                continue
            case "!" where next < text.endIndex && text[next] == "[", "[":
                let start = character == "!" ? next : position
                if let (label, address, end) = link(text, at: start) {
                    found.add(address, title: label.isEmpty ? "image" : String(label))
                    let shown = character == "!" ? "▧ " + Self.escape(label.isEmpty ? "image" : String(label))
                        : depth < 8 ? inline(label, depth: depth + 1, &found) : Self.escape(String(label))
                    emit(Self.anchor(address, shown), next: end)
                    continue
                }
            case "h" where !isWord(position - 1) && (starts("https://", at: position) || starts("http://", at: position)):
                let end = Self.endOfAddress(text, from: position)
                let address = String(text[position..<end])
                if address.count > 8 { found.add(address, title: "GIF"); emit(Self.anchor(address, Self.escape(address)), next: end); continue }
            case "*", "_", "~":
                let marker = next < text.endIndex && text[next] == character ? String([character, character]) : String(character)
                let inner = position + marker.count
                // Underscores inside words belong to names such as hit_map_v2.
                let opens = inner < text.endIndex && !text[inner].isWhitespace && (character != "_" || !isWord(position - 1)) && marker != "~"
                if opens, depth < 8, let close = closing(marker, in: text, from: inner, find: find) {
                    let tag = marker == "~~" ? "s" : marker.count == 2 ? "b" : "i"
                    emit("<\(tag)>\(inline(text[inner..<close], depth: depth + 1, &found))</\(tag)>", next: close + marker.count)
                    continue
                }
                plain += marker
                position = inner
                continue
            case ":":
                let name = text[next...].prefix { $0.isLetter || $0.isNumber || "_+-".contains($0) }
                if !name.isEmpty, name.endIndex < text.endIndex, text[name.endIndex] == ":" {
                    if let glyph = emoji[String(name)] {
                        plain += glyph
                        position = name.endIndex + 1
                        continue
                    }
                    if found.custom.contains(String(name)) {
                        emit(String(RichText.placeholder), next: name.endIndex + 1)
                        found.names.append(String(name))
                        continue
                    }
                }
            case "@" where !isWord(position - 1):
                var name = text[next...].prefix { $0.isLetter || $0.isNumber || "._-".contains($0) }
                while let last = name.last, "._-".contains(last) { name.removeLast() }
                if !name.isEmpty {
                    let mention = "<b>@\(Self.escape(String(name)))</b>"
                    emit(found.isMe(String(name)) ? "<span background=\"#e08a1e\" bgalpha=\"35%\">\(mention)</span>" : mention, next: name.endIndex)
                    continue
                }
            default: break
            }
            if ":;<".contains(character), position == text.startIndex || text[position - 1].isWhitespace {
                let word = String(text[position...].prefix(4).prefix { !$0.isWhitespace })
                if let glyph = Self.smileys[word] {
                    plain += glyph
                    position += word.count
                    continue
                }
            }
            plain.append(character)
            position = next
        }
        flush()
        return result
    }

    private func closing(_ marker: String, in text: ArraySlice<Character>, from start: Int, find: (String, Int) -> Int?) -> Int? {
        var search = start
        // Give up after a few unsuitable candidates, so hostile text stays cheap.
        for _ in 0..<40 {
            guard var close = find(marker, search) else { return nil }
            // In ***both*** the outer pair closes last.
            while marker.count == 2, close + 2 < text.endIndex, text[close + 2] == marker.first { close += 1 }
            let after = close + marker.count
            let isDouble = marker.count == 1 && after < text.endIndex && String(text[after]) == marker
            let endsWord = after >= text.endIndex || !(text[after].isLetter || text[after].isNumber)
            if close > start, !text[close - 1].isWhitespace, !isDouble, marker.first != "_" || endsWord { return close }
            search = isDouble ? after + 1 : after
        }
        return nil
    }

    private func link(_ text: ArraySlice<Character>, at start: Int) -> (ArraySlice<Character>, String, Int)? {
        var depth = 0
        var index = start
        while index < text.endIndex, index - start < 2000 {
            if text[index] == "[" { depth += 1 }
            if text[index] == "]" { depth -= 1; if depth == 0 { break } }
            index += 1
        }
        guard index + 1 < text.endIndex, depth == 0, text[index] == "]", text[index + 1] == "(" else { return nil }
        var end = index + 2
        var parentheses = 1
        while end < text.endIndex, end - index < 4000 {
            if text[end] == "(" { parentheses += 1 }
            if text[end] == ")" { parentheses -= 1; if parentheses == 0 { break } }
            end += 1
        }
        guard end < text.endIndex, parentheses == 0 else { return nil }
        // Drop an optional title: [text](address "title").
        let address = String(text[(index + 2)..<end].prefix { !$0.isWhitespace })
        return (text[(start + 1)..<index], address, end + 1)
    }

    /// Only web and mail addresses become links. Anything else could start another program.
    package static func isSafeLink(_ address: String) -> Bool {
        guard let scheme = URLComponents(string: address)?.scheme?.lowercased() else { return false }
        return ["http", "https", "mailto"].contains(scheme)
    }

    private static func anchor(_ address: String, _ label: String) -> String {
        guard isSafeLink(address), !label.contains("<a ") else { return label }
        return "<a href=\"\(escape(address))\">\(label)</a>"
    }

    private static func endOfAddress(_ text: ArraySlice<Character>, from start: Int) -> Int {
        var end = text[start...].firstIndex { $0.isWhitespace || "<>\"`".contains($0) } ?? text.endIndex
        while end > start {
            let last = text[end - 1]
            if ".,;:!?'*_~".contains(last) { end -= 1; continue }
            if last == ")", text[start..<end].count(where: { $0 == ")" }) > text[start..<end].count(where: { $0 == "(" }) { end -= 1; continue }
            break
        }
        return end
    }
}

package struct Emoji: Hashable, Sendable {
    /// Empty when the server has its own picture for it.
    package let glyph: String
    package let names: [String]
    package var name: String { names[0] }

    package init(glyph: String, names: [String]) { self.glyph = glyph; self.names = names }
}

/// The emoji names Mattermost uses, from the table shared with the Mac app.
package struct EmojiTable: Sendable {
    private let glyphs: [String: String]
    /// Every emoji in the usual order, without variants for skin tones.
    package let all: [Emoji]

    package init(_ table: String) {
        var glyphs: [String: String] = [:]
        var all: [Emoji] = []
        for row in table.split(separator: "\n") {
            let fields = row.split(separator: "\t").map(String.init)
            for name in fields.dropFirst() where glyphs[name] == nil { glyphs[name] = fields[0] }
            if fields.count > 1, !fields[1].hasSuffix("_skin_tone") { all.append(Emoji(glyph: fields[0], names: Array(fields.dropFirst()))) }
        }
        self.glyphs = glyphs
        self.all = all
    }

    package subscript(name: String) -> String? { glyphs[name] }

    /// What people use most, for suggestions.
    package static let usual = ["+1", "heart", "joy", "tada", "eyes", "white_check_mark", "pray", "slightly_smiling_face", "smile", "laughing", "rocket",
                                "thinking_face", "clap", "wave", "fire", "100", "sob", "cry", "sweat_smile", "wink", "grin", "ok_hand", "muscle", "raised_hands",
                                "-1", "partying_face", "rolling_on_the_floor_laughing", "heart_eyes", "coffee", "sunglasses", "point_up", "x", "warning", "bug", "sweat"]

    /// Suggestions for a name that is being typed: emoji used lately, then those most people use, then all others.
    package func suggestions(_ name: String, custom: [String], recent: [String]) -> [Emoji] {
        let known = recent + Self.usual
        func rank(_ emoji: Emoji) -> Int { emoji.names.compactMap(known.firstIndex(of:)).min() ?? known.count }
        func begins(_ emoji: Emoji) -> Bool { emoji.names.contains { $0.hasPrefix(name.lowercased()) } }
        let found = matching(name, custom: custom).enumerated().map { (begins($1) ? 0 : 1, rank($1), $0, $1) }
        return found.sorted { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }.prefix(7).map(\.3)
    }

    /// Emoji whose name contains every word, best matches first. The server's own come before others that match equally well.
    package func matching(_ text: String, custom: [String]) -> [Emoji] {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "+" && $0 != "-" }
        guard let first = words.first else { return [] }
        let found = (custom.sorted().map { Emoji(glyph: "", names: [$0]) } + all).compactMap { emoji -> (Int, Emoji)? in
            let names = emoji.names.map { $0.lowercased() }.filter { name in words.allSatisfy(name.contains) }
            guard !names.isEmpty else { return nil }
            return (names.contains(words.joined(separator: "_")) ? 0 : names.contains { $0.hasPrefix(first) } ? 1 : 2, emoji)
        }
        return (0...2).flatMap { rank in found.filter { $0.0 == rank }.map(\.1) }
    }
}
