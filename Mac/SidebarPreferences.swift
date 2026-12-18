import MFlowCore
import SwiftUI

enum SidebarGroup: String, CaseIterable, Codable {
    case favorites = "Favorites", direct = "Direct messages", channels = "Channels"
}

enum SidebarSort: String, CaseIterable, Codable {
    case manual = "Manual", alphabetical = "Alphabetical", recent = "Recent activity"
}

struct SidebarPreferences: Codable, Equatable {
    var groups = SidebarGroup.allCases
    var sorting: [SidebarGroup: SidebarSort] = [:]
    var positions: [SidebarGroup: [String]] = [:]

    func sort(for group: SidebarGroup) -> SidebarSort {
        sorting[group] ?? (group == .favorites ? .manual : group == .direct ? .recent : .alphabetical)
    }

    func sorted(_ channels: [MMChannel], group: SidebarGroup) -> [MMChannel] {
        let order = sort(for: group)
        let rank = Dictionary(uniqueKeysWithValues: (positions[group] ?? []).enumerated().map { ($1, $0) })
        return channels.sorted { a, b in
            if order == .manual, rank[a.id] != rank[b.id] { return (rank[a.id] ?? .max) < (rank[b.id] ?? .max) }
            if order == .recent, a.lastPostAt != b.lastPostAt { return a.lastPostAt > b.lastPostAt }
            let comparison = a.workspaceTitle.localizedStandardCompare(b.workspaceTitle)
            return comparison == .orderedSame ? a.id < b.id : comparison == .orderedAscending
        }
    }

    /// Reorder just the visible slots, preserving caught-up and other teams’ rows.
    mutating func move(_ group: SidebarGroup, visible: [String], all: [String], from offsets: IndexSet, to destination: Int) {
        var moved = visible
        moved.move(fromOffsets: offsets, toOffset: destination)
        let slots = Set(visible)
        var iterator = moved.makeIterator()
        let basis = all + visible.filter { !all.contains($0) }
        let present = Set(basis)
        positions[group] = basis.map { slots.contains($0) ? iterator.next()! : $0 } +
            (positions[group] ?? []).filter { !present.contains($0) }
        sorting[group] = .manual
    }
}

struct SidebarRows {
    var favorites: [MMChannel]
    var direct: [MMChannel]
    var channels: [MMChannel]

    init(channels: [MMChannel], favorites: FavoriteDirectory, team: String?, preferences: SidebarPreferences) {
        let ids = favorites.ids(team: team)
        let scoped = channels.filter { $0.isDM || team == nil || $0.teamID == team }
        self.favorites = preferences.sorted(scoped.filter { ids.contains($0.id) }, group: .favorites)
        direct = preferences.sorted(scoped.filter { $0.isDM && !ids.contains($0.id) }, group: .direct)
        self.channels = preferences.sorted(scoped.filter { !$0.isDM && !ids.contains($0.id) }, group: .channels)
    }

    subscript(group: SidebarGroup) -> [MMChannel] {
        switch group {
        case .favorites: favorites
        case .direct: direct
        case .channels: channels
        }
    }
}

/// Reuse the sorted directory across selections. The sidebar still filters visible rows on each visit.
final class SidebarRowsCache {
    private struct Key: Equatable {
        let channels: [MMChannel]
        let favorites: FavoriteDirectory
        let team: String?
        let preferences: SidebarPreferences
        let locale: Locale
    }
    private var cached: (key: Key, rows: SidebarRows)?

    func rows(channels: [MMChannel], favorites: FavoriteDirectory, team: String?, preferences: SidebarPreferences) -> SidebarRows {
        // localizedStandardCompare uses the current locale for channel names.
        let key = Key(channels: channels, favorites: favorites, team: team, preferences: preferences, locale: .current)
        if let cached, cached.key == key { return cached.rows }
        let rows = SidebarRows(channels: channels, favorites: favorites, team: team, preferences: preferences)
        cached = (key, rows)
        return rows
    }
}

/// The row uses the same activity for its weight, badges, tooltip, and VoiceOver value.
struct SidebarChannelActivity: Equatable {
    let messages: Int
    let mentions: Int
    let threadReplies: Int
    let markedUnread: Bool
    var showsMentionBadge: Bool { mentions > 0 }
    var countBadge: UnreadBadge.Kind? {
        guard messages > mentions else { return nil }
        return messages == threadReplies ? .reply : .message
    }
    var emphasized: Bool { messages > 0 }
    var hasActivity: Bool { emphasized || mentions > 0 }

    init(unread: Int, mentions: Int, threadReplies: Int, markedUnread: Bool, level: FollowLevel, isDM: Bool) {
        let muted = !isDM && level == .muted
        let quiet = !isDM && level == .quiet
        self.mentions = muted || isDM ? 0 : mentions
        self.threadReplies = muted || quiet ? 0 : threadReplies
        let total = muted || quiet ? 0 : max(unread, threadReplies, mentions)
        messages = max(markedUnread ? 1 : 0, total)
        self.markedUnread = markedUnread
    }

    @MainActor init(channel: MMChannel, inbox: InboxStore) {
        let counts = inbox.sidebarUnread(in: channel)
        self.init(unread: counts.total, mentions: counts.mentions, threadReplies: counts.replies,
                  markedUnread: inbox.snapshot.keptUnread?.contains(channel.id) == true,
                  level: inbox.sidebarLevel(for: channel), isDM: channel.isDM)
    }

    var description: Text? {
        var parts = [Text]()
        if messages > threadReplies { parts.append(Text("^[\(messages) unread message](inflect: true)")) }
        if threadReplies > 0 {
            parts.append(messages == threadReplies ? Text("^[\(threadReplies) unread thread reply](inflect: true)")
                         : Text("including ^[\(threadReplies) thread reply](inflect: true)"))
        }
        if mentions > 0 { parts.append(Text("^[\(mentions) unread mention](inflect: true)")) }
        guard let first = parts.first else { return nil }
        return parts.dropFirst().reduce(first) { Text("\($0) · \($1)") }
    }
}

extension ChatStore {
    /// Channels with nothing new, folded away unless one of them is open.
    func isQuiet(_ channel: MMChannel) -> Bool {
        navigation != .channel(channel.id) && !SidebarChannelActivity(channel: channel, inbox: inbox).hasActivity
    }

    /// The six most recent direct messages, plus any that are unread or open.
    func recentDirect(_ direct: [MMChannel]) -> [MMChannel] {
        direct.enumerated().filter { index, channel in index < 6 || !isQuiet(channel) }.map(\.element)
    }
}

/// A sidebar section's sort order and position, for its actions menu.
struct SidebarSectionControls: View {
    @Binding var layout: SidebarPreferences
    let group: SidebarGroup

    var body: some View {
        Picker("Sort by", selection: Binding(get: { layout.sort(for: group) }, set: { layout.sorting[group] = $0 })) {
            ForEach(SidebarSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        if let index = layout.groups.firstIndex(of: group) {
            Button("Move Section Up") { layout.groups.swapAt(index, index - 1) }.disabled(index == 0)
            Button("Move Section Down") { layout.groups.swapAt(index, index + 1) }.disabled(index + 1 == layout.groups.count)
        }
    }
}
