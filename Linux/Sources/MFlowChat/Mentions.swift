import Foundation
import MFlowCore

/// Somebody, or everybody in a conversation, that a message can mention.
package struct Mention: Hashable, Sendable {
    /// What follows the @.
    package let name: String
    /// The person's full name, or what the mention does.
    package let title: String
    /// Nobody in particular when it is for everybody.
    package let user: MMUser?

    /// The names that notify a whole channel.
    package static let announcements = [Mention(name: "here", title: "Everyone who is online in this channel", user: nil),
                                        Mention(name: "channel", title: "Everyone in this channel", user: nil),
                                        Mention(name: "all", title: "Everyone in this channel", user: nil)]
}

extension ChatModel {
    private static let mentionLimit = 7

    /// Suggestions for a name that is being typed, by the rules of the Mac app: whoever wrote here last comes first.
    /// `members` are people the server found in this conversation.
    package func mentions(matching query: String, in channelID: String, rootID: String? = nil, members: [MMUser] = []) -> [Mention] {
        let ranks = mentionRanks(in: channelID, rootID: rootID)
        let known = users.merging(members.map { ($0.id, $0) }) { _, new in new }
        let found = Set(members.map(\.id)), term = Self.plain(query)
        let matches = known.values.compactMap { user -> (key: (Int, Int, Int, String), mention: Mention)? in
            guard let match = Self.match(user, term) else { return nil }
            let rank = min(ranks[user.id] ?? .max, found.contains(user.id) ? 400 : .max)
            let penalty = user.id == me?.id ? 2 : user.isBot == true && rank != 0 ? 1 : 0
            return ((match, penalty, rank, user.username.lowercased()), Mention(name: user.username, title: user.displayName, user: user))
        }
        let people = matches.sorted { $0.key < $1.key }.map(\.mention)
        guard !query.isEmpty, !isDirect(channelID) else { return Array(people.prefix(Self.mentionLimit)) }
        // These reach many people, so they only come first when written out.
        let announcements = Mention.announcements.filter { $0.name.hasPrefix(query.lowercased()) }
        if let exact = announcements.first(where: { $0.name == query.lowercased() }) { return [exact] + people.prefix(Self.mentionLimit - 1) }
        return people.prefix(Self.mentionLimit - announcements.count) + announcements
    }

    private static func plain(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    /// How well a person fits what was typed, best first.
    private static func match(_ user: MMUser, _ term: String) -> Int? {
        let handle = user.username.lowercased()
        if term.isEmpty { return 1 }
        if handle == term { return 0 }
        if handle.hasPrefix(term) { return 1 }
        let name = plain(user.displayName + " " + (user.nickname ?? ""))
        if name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(term) }) { return 1 }
        return handle.contains(term) || name.contains(term) ? 2 : nil
    }

    private func mentionRanks(in channelID: String, rootID: String?) -> [String: Int] {
        var ranks: [String: Int] = [:]
        func consider(_ id: String, _ rank: Int) { ranks[id] = min(ranks[id] ?? .max, rank) }
        if let partner = channel(channelID)?.directPartnerID(for: me?.id ?? "") { consider(partner, 0) }
        func consider(_ posts: [MMPost], _ first: Int) {
            for (index, post) in posts.reversed().prefix(150).enumerated() where !post.isDeleted && !post.type.hasPrefix("system_") { consider(post.userID, first + index) }
        }
        if let rootID, let thread = threads[rootID] {
            if let author = thread.first(where: { $0.id == rootID })?.userID { consider(author, 1) }
            consider(thread, 2)
        }
        consider(timelines[channelID]?.posts ?? [], 200)
        let direct = channels.filter { $0.type == "D" }.sorted { (lastPost[$0.id] ?? .distantPast) > (lastPost[$1.id] ?? .distantPast) }
        for (index, channel) in direct.prefix(30).enumerated() { if let partner = channel.directPartnerID(for: me?.id ?? "") { consider(partner, 500 + index) } }
        return ranks
    }

    /// Asks the server for people in this conversation. Nil without an answer.
    package func findPeople(_ query: String, in channelID: String) async -> [MMUser]? { try? await service.searchPeople(query, channelID: channelID) }

    /// Asks the server for people who are not in this conversation but can be mentioned all the same.
    package func findOthers(_ query: String) async -> [Mention] {
        let found = (try? await service.searchPeople(query, channelID: nil)) ?? []
        return found.filter { Self.match($0, Self.plain(query)) != nil }.prefix(Self.mentionLimit)
            .map { Mention(name: $0.username, title: $0.displayName + " · not in this channel", user: $0) }
    }

    /// The mention that would notify a whole channel, if one of these names does.
    package func announcement(among names: [String], in channelID: String) -> String? {
        guard !isDirect(channelID) else { return nil }
        let names = names.map { $0.lowercased() }
        return ["channel", "all", "here"].first(where: names.contains)
    }

    package func memberCount(in channelID: String) async -> Int? { try? await service.memberCount(in: channelID) }
}
