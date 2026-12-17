import Foundation
import MFlowCore

package struct Team: Hashable, Identifiable, Sendable {
    package let id: String
    package let name: String
    /// Channels with something new, and messages that mention the person.
    package var unreadChannels: Int
    package var mentions: Int

    package init(id: String, name: String, unreadChannels: Int = 0, mentions: Int = 0) {
        self.id = id
        self.name = name
        self.unreadChannels = unreadChannels
        self.mentions = mentions
    }

    package var hasNews: Bool { unreadChannels > 0 || mentions > 0 }

    package var initials: String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        return (words.count > 1 ? String(words.prefix(2).compactMap(\.first)) : String(name.prefix(2))).uppercased()
    }
}

package struct SidebarItem: Hashable, Sendable {
    package enum Kind: Hashable, Sendable { case direct(String), group, publicChannel, privateChannel }
    package let id: String
    package let title: String
    /// The team to show next to the conversation, when several are listed together.
    package let teamID: String?
    package let teamName: String?
    package let kind: Kind
    package let unread: Int
    /// How many of the unread messages are replies in threads the person follows.
    package let newReplies: Int
    package let mentions: Int
    package let isMuted: Bool

    /// What is new, in words.
    package var news: String? {
        let messages = unread - newReplies
        let parts = [messages == 0 ? nil : messages == 1 ? "1 new message" : "\(messages) new messages",
                     newReplies == 0 ? nil : newReplies == 1 ? "1 new reply in a thread" : "\(newReplies) new replies in threads"].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    package var isDirect: Bool {
        switch kind {
        case .direct, .group: true
        case .publicChannel, .privateChannel: false
        }
    }
}

package enum SidebarRow: Hashable, Identifiable, Sendable {
    /// `search` offers to look for the filter text in messages.
    case inbox(Int), saved, header(String), item(SidebarItem), search(String)

    package var id: String {
        switch self {
        case .inbox: "inbox"
        case .saved: "saved"
        case .search: "search"
        case .header(let title): "header-" + title
        case .item(let item): item.id
        }
    }
}

package struct PostRow: Hashable, Sendable {
    package enum Delivery: Hashable, Sendable { case sent, sending, failed(String) }
    package let post: MMPost
    package let author: String
    package let delivery: Delivery
    /// Files on this computer that are still being sent.
    package let localFiles: [URL]
    package let isSaved: Bool
    /// The image IDs of the server's own emoji in this message.
    package let customEmoji: [String: String]

    /// Whether to show the author and time, or continue the message above.
    package internal(set) var startsGroup = true
    package internal(set) var replies = 0
    /// Set when the conversation does not have all replies, so that they are only complete in the thread.
    package internal(set) var isMissingReplies = false
    /// Whether the replies are hidden.
    package internal(set) var isFolded = false
    /// A reply listed under the message it answers.
    package internal(set) var isReply = false
    /// A reply to a message further back than what is loaded.
    package internal(set) var isStray = false
    /// The first reply in its thread that the person has not seen.
    package internal(set) var isNew = false
    /// Set when a reply was written on another day than the message above it.
    package internal(set) var day: String?

    package var isSystem: Bool { post.type.hasPrefix("system_") }
}

/// Where a saved message comes from.
package struct MessageSource: Hashable, Sendable {
    package let postID: String
    package let channelID: String
    package let rootID: String
    package let title: String
    package let canOpen: Bool
}

package enum TimelineRow: Hashable, Identifiable, Sendable {
    case day(String, id: String), unread, source(MessageSource), inbox(InboxHeading), post(PostRow)

    package var id: String {
        switch self {
        case .day(_, let id): id
        case .unread: "unread"
        case .source(let source): "source-" + source.postID
        case .inbox(let heading): "inbox-" + heading.place
        case .post(let row): row.post.id
        }
    }
}

package enum DayLabel {
    package static func text(for date: Date, now: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate(calendar.isDate(date, equalTo: now, toGranularity: .year) ? "EEEEdMMMM" : "EEEEdMMMMy")
        return formatter.string(from: date)
    }
}
