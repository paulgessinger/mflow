import MFlowCore
import SwiftUI

/// The text being completed is bounded on both sides of the insertion point.
struct ComposerToken: Equatable {
    let trigger: Character
    let query: String
    let range: NSRange
    let closedShortcode: Bool

    init?(_ text: String, selection: NSRange) {
        guard selection.length == 0, let caret = Range(selection, in: text)?.lowerBound else { return nil }
        func nameCharacter(_ c: Character) -> Bool { c.isLetter || c.isNumber || "_-.+".contains(c) }
        let prefix = text[..<caret]
        let closed = prefix.last == ":" && prefix.dropLast().last.map(nameCharacter) == true
        let queryEnd = closed ? text.index(before: caret) : caret
        let fragment = text[..<queryEnd].reversed().prefix(while: nameCharacter)
        let start = text.index(queryEnd, offsetBy: -fragment.count)
        guard start > text.startIndex else { return nil }
        let symbol = text.index(before: start)
        let trigger = text[symbol]
        guard "@~#:".contains(trigger), !closed || trigger == ":" else { return nil }
        let preceding = text[..<symbol]
        if let last = preceding.last, !last.isWhitespace && !"([{\"'“‘>*".contains(last) { return nil }
        guard !preceding.hasSuffix("]("), !Self.inCode(preceding) else { return nil }
        let query = String(text[start..<queryEnd])
        func valid(_ c: Character) -> Bool {
            nameCharacter(c) && (c != "." || trigger == "@") && (c != "+" || trigger == ":")
        }
        guard query.allSatisfy(valid) else { return nil }

        var end = caret
        if !closed {
            while end < text.endIndex, valid(text[end]) { end = text.index(after: end) }
            // Preserve a sentence-ending full stop when replacing an existing handle.
            while end > caret, text[text.index(before: end)] == "." { end = text.index(before: end) }
            if trigger == ":", end < text.endIndex, text[end] == ":" { end = text.index(after: end) }
        }
        self.trigger = trigger
        self.query = query
        self.range = NSRange(symbol..<end, in: text)
        closedShortcode = closed
    }

    // Wait for a boundary so :D can still grow into :Dancer: or a custom shortcode.
    private static let smileys = [
        ":D": "😁", ":-D": "😁", ":)": "🙂", ":-)": "🙂", ";)": "😉", ";-)": "😉",
        ":P": "😛", ":-P": "😛", ":(": "🙁", ":-(": "🙁", ":'(": "😢", ":’(": "😢",
        ":O": "😮", ":-O": "😮", "<3": "❤️"
    ]

    static func smiley(atEndOf text: Substring) -> (emoji: String, range: NSRange)? {
        for length in [2, 3] {
            let suffix = text.suffix(length)
            guard let emoji = smileys[String(suffix)] else { continue }
            let before = text[..<suffix.startIndex]
            guard before.last?.isWhitespace ?? true, !inCode(before) else { continue }
            return (emoji, NSRange(suffix.startIndex..<text.endIndex, in: text.base))
        }
        return nil
    }

    static func finishingSmiley(in text: String) -> String {
        guard let match = smiley(atEndOf: text[...]) else { return text }
        return (text as NSString).replacingCharacters(in: match.range, with: match.emoji)
    }

    private static func inCode(_ prefix: Substring) -> Bool {
        guard prefix.contains("`") || prefix.contains("~~~") else { return false }
        var fence: (Character, Int)?
        var inlineTicks = 0
        for line in prefix.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop(while: { $0 == " " })
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let run = trimmed.prefix(while: { $0 == marker }).count
                if run >= 3 {
                    if fence == nil { fence = (marker, run) }
                    else if let (open, count) = fence, marker == open, run >= count { fence = nil }
                    inlineTicks = 0
                    continue
                }
            }
            guard fence == nil else { continue }
            var index = line.startIndex
            while index < line.endIndex {
                let next = line.index(after: index)
                if line[index] == "\\" { index = next < line.endIndex ? line.index(after: next) : next }
                else if line[index] == "`" {
                    let ticks = line[index...].prefix(while: { $0 == "`" })
                    if inlineTicks == 0 { inlineTicks = ticks.count }
                    else if inlineTicks == ticks.count { inlineTicks = 0 }
                    index = ticks.endIndex
                } else { index = next }
            }
        }
        return fence != nil || inlineTicks != 0
    }

    func insertion(of value: String, into text: String) -> (String, NSRange)? {
        guard let original = Range(range, in: text) else { return nil }
        let end = original.upperBound
        let token = trigger == ":" ? EmojiSearch.insertion(for: value) : String(trigger) + value
        if end == text.endIndex { return (token + " ", range) }
        if text[end] == " " {
            return (token + " ", NSRange(original.lowerBound..<text.index(after: end), in: text))
        }
        return (token, range)
    }
}

/// Context is local to the editor, including when a popout and the main window differ.
struct MentionRanking {
    let me: String
    private var priority: [String: Int] = [:]

    init(me: String, partner: String?, channelID: String, rootID: String?, posts: [MMPost], recentDMs: [String]) {
        self.me = me
        for (index, id) in recentDMs.enumerated() { priority[id] = 500 + index }
        // Newer speakers win within each group. Keep the root even in long threads.
        func consider(_ post: MMPost, index: Int) {
            guard post.channelID == channelID, !post.isDeleted, !post.type.hasPrefix("system_") else { return }
            let rank: Int
            if post.id == rootID { rank = 1 }
            else if post.rootID == rootID { rank = 2 + index }
            else { rank = 200 + index }
            priority[post.userID] = min(priority[post.userID] ?? .max, rank)
        }
        if let first = posts.first, first.id == rootID { consider(first, index: 0) }
        for (index, post) in posts.reversed().prefix(150).enumerated() { consider(post, index: index) }
        if let partner { priority[partner] = 0 }
    }

    func suggestions(_ users: [String: MMUser], query: String, members: [MMUser] = []) -> [MMUser] {
        var candidates = users
        var ranks = priority
        for member in members {
            candidates[member.id] = member
            ranks[member.id] = min(ranks[member.id] ?? .max, 400)
        }
        func normalized(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        let term = normalized(query)
        typealias Key = (Int, Int, Int, String)
        var best: [(key: Key, user: MMUser)] = []
        for user in candidates.values {
            let handle = user.username.lowercased()
            let match: Int
            if !term.isEmpty && handle == term { match = 0 }
            else if term.isEmpty || handle.hasPrefix(term) { match = 1 }
            else {
                let name = normalized(user.displayName + " " + (user.nickname ?? ""))
                if name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(term) }) {
                    match = 1
                } else if handle.contains(term) || name.contains(term) { match = 2 }
                else { continue }
            }
            let rank = ranks[user.id] ?? .max
            let penalty = user.id == me ? 2 : (user.isBot == true && rank != 0 ? 1 : 0)
            let key: Key = (match, penalty, rank, handle)
            // Only the first seven rows can be displayed.
            let index = best.firstIndex { key < $0.key } ?? best.count
            if index < 7 {
                best.insert((key, user), at: index)
                if best.count > 7 { best.removeLast() }
            }
        }
        return best.map(\.user)
    }
}

struct ComposerMatch: Identifiable, Equatable {
    let id: String
    let value: String
    let title: String
    let symbol: String?

    init(_ user: MMUser) {
        id = user.id; value = user.username; title = user.displayName; symbol = "person"
    }
    init(_ channel: MMChannel, teamCount: Int = 1) {
        id = channel.name; value = channel.name
        title = teamCount > 1 ? String(localized: "\(teamCount) teams") : channel.workspaceTitle
        symbol = teamCount > 1 ? "number" : channel.channelSymbol
    }
    init(emoji name: String) {
        id = name; value = name; title = name; symbol = nil
    }
}

/// One suggestion's icon, token and name, in the Mac panel and the iOS list.
struct ComposerMatchLabel: View {
    let match: ComposerMatch
    let trigger: Character
    let emoji: EmojiStore?

    var body: some View {
        HStack(spacing: 8) {
            if let symbol = match.symbol {
                Image(systemName: symbol).frame(width: 18).foregroundStyle(.secondary)
            } else {
                EmojiGlyph(name: match.value, size: 18, store: emoji).frame(width: 18)
            }
            Text(verbatim: trigger == ":" ? ":\(match.value):" : String(trigger) + match.value).fontWeight(.medium)
            if match.title != match.value {
                Text(verbatim: match.title).foregroundStyle(.secondary).layoutPriority(-1)
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
    }
}

extension ComposerToken {
    /// After one typed space or punctuation mark, the text with the smiley before it as its emoji,
    /// like the Mac editor, and the caret just after the typed mark.
    static func convertingSmiley(typed new: String, after old: String) -> (text: String, caret: NSRange)? {
        guard new.count == old.count + 1 else { return nil }
        let shared = zip(old, new).prefix { $0 == $1 }.count
        let index = new.index(new.startIndex, offsetBy: shared)
        let typed = new[index]
        guard typed.isWhitespace || ".,!?;".contains(typed),
              new[new.index(after: index)...] == old[old.index(old.startIndex, offsetBy: shared)...],
              let match = smiley(atEndOf: new[..<index]) else { return nil }
        let caret = match.range.location + (match.emoji as NSString).length + String(typed).utf16.count
        return ((new as NSString).replacingCharacters(in: match.range, with: match.emoji), NSRange(location: caret, length: 0))
    }

    var suggestionsLabel: String {
        switch trigger {
        case "@": "Suggested people"
        case ":": "Suggested emoji"
        default: "Suggested channels"
        }
    }
}

/// People known now, kept so a server search can be ranked the same way.
struct PeopleSuggestions {
    let ranking: MentionRanking
    let users: [String: MMUser]

    func matches(_ query: String, members: [MMUser] = []) -> [ComposerMatch] {
        ranking.suggestions(users, query: query, members: members).map(ComposerMatch.init)
    }
}

extension ChatStore {
    func peopleSuggestions(channelID: String, rootID: String?, posts: [MMPost]) -> PeopleSuggestions {
        let me = user?.id ?? ""
        let ranking = MentionRanking(me: me, partner: channel(withID: channelID)?.directPartnerID(for: me),
                                     channelID: channelID, rootID: rootID,
                                     posts: posts.isEmpty ? (openingTimeline(in: channelID) ?? []) : posts,
                                     recentDMs: sidebarDirect.prefix(30).compactMap { $0.directPartnerID(for: me) })
        return PeopleSuggestions(ranking: ranking, users: users.merging(inbox.authors) { first, _ in first })
    }

    func emojiSuggestions(for token: ComposerToken) -> [ComposerMatch] {
        emoji.searchIndex.matches(token.query, exact: token.closedShortcode).prefix(7).map { ComposerMatch(emoji: $0) }
    }

    func channelSuggestions(for token: ComposerToken, channelID: String) -> [ComposerMatch] {
        let team = channel(withID: channelID)?.teamID ?? ""
        let channels = sidebarChannels.filter { team.isEmpty || $0.teamID == team }
        let groups = Dictionary(grouping: channels, by: \.name)
        let candidates = groups.values.compactMap { group in
            group.first.map { ComposerMatch($0, teamCount: group.count) }
        }
        let query = token.query.lowercased()
        var unique = Set<String>()
        let filtered = candidates.filter { match in
            unique.insert(match.id).inserted && (query.isEmpty || match.value.localizedCaseInsensitiveContains(query)
                                                  || match.title.localizedCaseInsensitiveContains(query))
        }
        let ranked = filtered.sorted { left, right in
            let lhs = left.value.lowercased(), rhs = right.value.lowercased()
            if lhs.hasPrefix(query) != rhs.hasPrefix(query) { return lhs.hasPrefix(query) }
            return lhs < rhs
        }
        return Array(ranked.prefix(7))
    }
}
