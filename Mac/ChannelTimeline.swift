import MFlowCore
import SwiftUI

extension MMPost {
    func groups(with previous: MMPost?, calendar: Calendar = .current) -> Bool {
        guard let previous, !userID.isEmpty, previous.userID == userID,
              type.isEmpty, previous.type.isEmpty, channelID == previous.channelID,
              rootID == previous.rootID else { return false }
        return calendar.isDate(createdAt, inSameDayAs: previous.createdAt)
    }

    var isMembershipNotice: Bool {
        guard !type.isEmpty else { return false }
        return switch type {
        case "system_join_channel", "system_leave_channel", "system_join_team", "system_leave_team",
             "system_add_to_channel", "system_remove_from_channel", "system_add_to_team", "system_remove_from_team",
             "system_guest_join_channel", "system_add_guest_to_chan", "system_join_leave", "system_add_remove":
            true
        default:
            false
        }
    }
}

/// Indexes refer to the same immutable array of posts used to draw the transcript.
struct ChannelTimelineRow: Identifiable {
    enum Content {
        case message
        case membership(ArraySlice<MMPost>, expanded: Bool)
        case membershipDetail
    }

    let id: String
    let index: Int
    let content: Content

    static func rows(in posts: [MMPost], firstUnreadID: String?, expandedIDs: Set<String>,
                     revealing targetID: String? = nil, calendar: Calendar = .current) -> [Self] {
        var result: [Self] = []
        result.reserveCapacity(posts.count)
        var index = 0
        while index < posts.count {
            let first = posts[index]
            guard first.isMembershipNotice else {
                result.append(Self(id: first.id, index: index, content: .message))
                index += 1
                continue
            }
            var end = index + 1
            while end < posts.count, posts[end].isMembershipNotice, posts[end].id != firstUnreadID,
                  calendar.isDate(first.createdAt, inSameDayAs: posts[end].createdAt) {
                end += 1
            }
            let range = index..<end
            let expanded = range.contains { expandedIDs.contains(posts[$0].id) || posts[$0].id == targetID }
            // The disclosure keeps the first post's scroll target, including its day and unread dividers.
            result.append(Self(id: first.id, index: index, content: .membership(posts[range], expanded: expanded)))
            if expanded {
                for detail in range.dropFirst() {
                    result.append(Self(id: posts[detail].id, index: detail, content: .membershipDetail))
                }
            }
            index = end
        }
        return result
    }
}

struct TimelinePostContent<Content: View>: View {
    let row: ChannelTimelineRow
    @Binding var expandedIDs: Set<String>
    @ViewBuilder let message: () -> Content

    @ViewBuilder
    var body: some View {
        switch row.content {
        case .message:
            message()
        case let .membership(notices, expanded):
            VStack(alignment: .leading, spacing: 0) {
                disclosure(notices, expanded: expanded)
                if expanded { detail }
            }
        case .membershipDetail:
            detail
        }
    }

    private var detail: some View {
        message().padding(.leading, 6)
            .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
            .padding(.leading, 24)
    }

    private func disclosure(_ notices: ArraySlice<MMPost>, expanded: Bool) -> some View {
        Button {
            if expanded { expandedIDs.subtract(notices.map(\.id)) }
            else { expandedIDs.insert(row.id) }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "person.2").frame(width: 30)
                Text("^[\(notices.count) membership change](inflect: true)")
                Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2)
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 5).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
    }
}

/// One screen's derived data. Swift arrays compare shared storage cheaply and still
/// detect edits to a post even when its ID and the number of messages stay the same.
final class ChannelTimelineCache {
    private var source: [MMPost] = []
    private var roots: [MMPost] = []
    private var activity: (id: UUID, rows: UnreadActivityRows)?
    private var counts: [String: Int]?
    private var summaries: [String: ThreadSummary] = [:]
    private struct RowKey: Equatable {
        let expandThreads: Bool
        let unread: String?
        let expanded: Set<String>
        let target: String?
        let calendar: Calendar
    }
    private var rowKey: RowKey?
    private var rows: [ChannelTimelineRow] = []

    func roots(in posts: [MMPost]) -> [MMPost] {
        if source != posts {
            source = posts
            roots = ThreadSummary.roots(in: posts)
            activity = nil
            counts = nil
            rowKey = nil
        }
        return roots
    }

    func unreadRows(request: ChannelUnreadRequest, posts: [MMPost]) -> UnreadActivityRows {
        _ = roots(in: posts)
        if let activity, activity.id == request.id { return activity.rows }
        let rows = UnreadActivityRows(request: request, posts: posts)
        activity = (request.id, rows)
        return rows
    }

    func threads(in posts: [MMPost], unread: [String: Int]) -> [String: ThreadSummary] {
        _ = roots(in: posts)
        if counts != unread {
            counts = unread
            summaries = ThreadSummary.summaries(in: posts) { unread[$0] ?? 0 }
        }
        return summaries
    }

    func rows(in posts: [MMPost], firstUnreadID: String?, expandedIDs: Set<String>, revealing target: String?,
              expandThreads: Bool = false) -> [ChannelTimelineRow] {
        let roots = roots(in: posts)
        let key = RowKey(expandThreads: expandThreads, unread: firstUnreadID, expanded: expandedIDs, target: target, calendar: .current)
        if rowKey != key {
            rowKey = key
            rows = ChannelTimelineRow.rows(in: expandThreads ? posts : roots, firstUnreadID: firstUnreadID, expandedIDs: expandedIDs,
                                           revealing: target, calendar: key.calendar)
        }
        return rows
    }
}

extension ChannelTimelineRow {
    /// Keep the opening anchor reachable, including a followed thread with an old root.
    static func openingRows(_ rows: [Self], unread: String?, threads: [String: Int],
                            keeping first: String? = nil) -> ArraySlice<Self> {
        let start = max(0, rows.count - 40)
        // Include older unread anchors before the table resolves the initial scroll target.
        if rows.prefix(start + 1).contains(where: { $0.id == unread || (threads[$0.id] ?? 0) > 0 }) {
            return rows[...]
        }
        // Live arrivals must not evict rows the user is reading.
        let retained = rows[..<start].firstIndex { $0.id == first }
        return rows[(retained ?? start)...]
    }
}

/// What the channel timeline shows of a thread: who replied, how much, and the latest line.
struct ThreadSummary: Equatable {
    let root: MMPost
    let count: Int
    let unread: Int
    let participants: [String]
    let latest: MMPost?

    /// The collapsed timeline and channel read markers use only top-level posts.
    static func roots(in posts: [MMPost]) -> [MMPost] { posts.filter { $0.rootID.isEmpty } }

    static func summaries(in posts: [MMPost], unread: (String) -> Int) -> [String: ThreadSummary] {
        let replies = Dictionary(grouping: posts.filter { !$0.rootID.isEmpty }, by: \.rootID)
        var result: [String: ThreadSummary] = [:]
        for root in posts where root.rootID.isEmpty {
            let loaded = replies[root.id] ?? []
            let unreadCount = unread(root.id)
            let count = max(root.replyCount, loaded.count, unreadCount)
            guard count > 0 else { continue }
            var people: [String] = []
            for reply in loaded.reversed() where !people.contains(reply.userID) { people.append(reply.userID) }
            result[root.id] = ThreadSummary(root: root, count: count, unread: unreadCount, participants: Array(people.prefix(3).reversed()),
                                            latest: loaded.last)
        }
        return result
    }
}
