import Foundation
import MFlowCore

/// What one window shows: a conversation, possibly with one of its threads, or only a thread.
@MainActor
package final class Conversation {
    package enum Change: Hashable { case selection, timeline, thread, target }

    package let model: ChatModel
    package var onChange: (Change) -> Void = { _ in }
    package private(set) var channelID: String?
    package private(set) var rootID: String?
    package private(set) var isThreadOnly = false
    /// The part further back that is shown instead of the newest messages.
    package private(set) var excerpt: String?
    /// The message to bring into view, for the window to take.
    package var target: String?
    private var search: Task<Void, Never>?
    private var unreadBoundary: Date?
    /// Until when the person had read each followed thread.
    private var threadBoundaries: [String: Date] = [:]
    /// Followed threads whose newest reply is on screen, as reported by the window.
    private var seenThreads: Set<String> = []
    /// Set once the conversation has stayed open long enough to count as read.
    private var isSettled = false
    /// Whether the person can see this conversation, which is what marks it as read.
    package var isActive = false {
        didSet {
            guard isActive, !oldValue else { return }
            if let channelID, model.isUnread(channelID) { staysUnread = true }
            markRead()
            onChange(.timeline)
        }
    }
    /// Keeps the conversation under Unread in the sidebar until the person moves on, so that its row does not jump
    /// away while they read it.
    package private(set) var staysUnread = false

    init(model: ChatModel) { self.model = model }

    package var channel: MMChannel? { model.channel(channelID) }
    private var timelineKey: String? { excerpt ?? channelID }
    package var isLoading: Bool { timelineKey.map(model.isLoading) ?? false }
    package var failure: String? { channelID.flatMap { model.failures[$0] } }

    package func select(_ id: String) {
        guard id != channelID else { return }
        closeThread()
        leaveExcerpt()
        target = nil
        channelID = id
        isSettled = false
        seenThreads = []
        threadBoundaries = [:]
        noteThreads()
        staysUnread = model.isUnread(id)
        let count = model.counts[id]
        let hasNewMessages = (count?.unread ?? 0) > 0
        unreadBoundary = hasNewMessages ? count?.lastViewed : nil
        onChange(.selection)
        onChange(.timeline)
        Task {
            if model.timelines[id]?.isStale != false { await model.loadLatest(id) }
            if !hasNewMessages { await goToNewReplies(in: id) }
        }
        // Passing through a conversation with the arrow keys should not mark it as read.
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard channelID == id else { return }
            isSettled = true
            markRead()
            onChange(.timeline)
        }
    }

    /// When only replies are new, they can be far up, where nobody would notice them. Start there instead of at the end.
    private func goToNewReplies(in id: String) async {
        func isWaiting() -> Bool { channelID == id && isActive && excerpt == nil && rootID == nil && search == nil && !isThreadOnly }
        guard isWaiting(), let root = unseenThreads.first?.thread.id else { return }
        // Opening the thread itself marks it as read, which passing through should not do.
        if model.timelines[id]?.posts.contains(where: { $0.id == root }) != true {
            while isWaiting(), !isSettled { try? await Task.sleep(for: .milliseconds(50)) }
        }
        if isWaiting(), !unseenThreads.isEmpty { showNewReplies() }
    }

    private func leaveExcerpt() {
        search?.cancel()
        search = nil
        guard let key = excerpt else { return }
        excerpt = nil
        model.release(key)
    }

    /// Returns from a part further back.
    package func showNewest() {
        leaveExcerpt()
        onChange(.timeline)
        markRead()
    }

    /// The part further back now reaches the newest messages.
    func joinNewest() {
        excerpt = nil
        markRead()
    }

    /// Brings a message of this conversation into view, wherever it is.
    package func show(_ postID: String, in root: String) {
        guard let channelID else { return }
        search?.cancel()
        search = Task {
            guard let key = await model.locate(root, in: channelID), !Task.isCancelled, self.channelID == channelID else { return }
            let old = excerpt
            excerpt = key == channelID ? nil : key
            if let old, old != excerpt { model.release(old) }
            let posts = model.timelines[key]?.posts ?? []
            if postID != root, let first = posts.first(where: { $0.id == root }), model.foldedThreads.contains(root) { model.toggleReplies(to: first) }
            target = posts.contains { $0.id == postID } ? postID : root
            onChange(.timeline)
            onChange(.target)
            if target != postID { openThread(root) }
        }
    }

    // MARK: - New replies

    private func noteThreads() {
        for (root, unread) in model.unreadThreads where unread.channelID == channelID { threadBoundaries[root] = unread.thread.lastViewedAt }
    }

    /// The server has told which followed threads have new replies.
    func threadsChanged() {
        // The window looks again, because the new replies may be further down.
        seenThreads = []
        noteThreads()
        markRead()
        onChange(.timeline)
        onChange(.thread)
    }

    /// The newest reply of each thread here that has new ones, unless its replies are hidden.
    package var watchedReplies: [String: String] {
        guard let channelID, excerpt == nil else { return [:] }
        let threads = model.unreadThreads.filter { $0.value.channelID == channelID && !model.foldedThreads.contains($0.key) }.keys
        guard !threads.isEmpty else { return [:] }
        return (model.timelines[channelID]?.posts ?? []).reduce(into: [:]) { if threads.contains($1.rootID) { $0[$1.rootID] = $1.id } }
    }

    /// Call with the threads whose newest reply is on screen. They count as read like the messages around them.
    package func sees(_ threads: Set<String>) {
        seenThreads = threads
        markRead()
    }

    /// New replies that have not been on screen yet.
    package var newReplies: Int {
        guard isSettled, !isThreadOnly, excerpt == nil else { return 0 }
        return unseenThreads.reduce(0) { $0 + $1.thread.unreadReplies }
    }

    private var unseenThreads: [UnreadThread] {
        model.unreadThreads.values.filter { $0.channelID == channelID && $0.thread.id != rootID }.sorted { $0.thread.lastReplyAt < $1.thread.lastReplyAt }
    }

    package func showNewReplies() {
        guard let channelID, let unread = unseenThreads.first else { return }
        let root = unread.thread.id, posts = model.timelines[channelID]?.posts ?? []
        let replies = posts.filter { $0.rootID == root }
        let first = replies.first { $0.createdAt > unread.thread.lastViewedAt && $0.userID != model.me?.id } ?? replies.last
        // When its first message is further back than what is loaded, the thread itself is quicker to read.
        if let first, posts.contains(where: { $0.id == root }) { show(first.id, in: root) } else { openThread(root) }
    }

    package func markRepliesRead() { for unread in unseenThreads { model.markThreadRead(unread.thread.id) } }

    /// Shows a single thread in a window of its own.
    package func showOnly(thread root: String, in channel: String) {
        isThreadOnly = true
        channelID = channel
        onChange(.selection)
        openThread(root)
    }

    package func openThread(_ root: String) {
        guard root != rootID else { return }
        closeThread()
        rootID = root
        noteThreads()
        model.openThread(root, in: channelID)
        onChange(.thread)
        markRead()
    }

    package func closeThread() {
        guard let root = rootID else { return }
        rootID = nil
        model.releaseThread(root)
        onChange(.thread)
    }

    /// Call when the person turns to something else without opening another conversation.
    package func moveOn() { staysUnread = false }

    /// Call when the window closes.
    package func close() {
        onChange = { _ in }
        isActive = false
        closeThread()
        leaveExcerpt()
        channelID = nil
    }

    func markRead() {
        guard isActive, let channelID else { return }
        if let rootID { model.markThreadRead(rootID) }
        guard isSettled, !isThreadOnly, excerpt == nil else { return }
        for root in seenThreads { model.markThreadRead(root) }
        model.markRead(channelID)
    }

    /// Whether the person sees a new message in this window anyway.
    func isShowing(_ post: MMPost) -> Bool {
        guard isActive, channelID == post.channelID else { return false }
        return !post.rootID.isEmpty && rootID == post.rootID || !isThreadOnly && excerpt == nil
    }

    package func loadOlder() { if let timelineKey { model.loadOlder(timelineKey) } }
    package func loadNewer() { if let excerpt { model.loadNewer(excerpt) } }

    package func send(_ text: String, files: [URL] = []) {
        guard let channelID else { return }
        if excerpt != nil { showNewest() }
        model.send(text, files: files, in: channelID, rootID: nil)
    }
    package func reply(_ text: String, files: [URL] = []) { if let channelID, let rootID { model.send(text, files: files, in: channelID, rootID: rootID) } }

    // MARK: - Presentation

    private typealias Message = (post: MMPost, delivery: PostRow.Delivery, files: [URL])

    private func messages(_ posts: [MMPost], waiting: (MMPost) -> Bool) -> [Message] {
        posts.map { ($0, .sent, []) } + model.outgoing.filter { waiting($0.post) }.map { ($0.post, $0.failure.map(PostRow.Delivery.failed) ?? .sending, $0.files) }
    }

    /// Messages in order, each followed by its replies.
    package func timelineRows(now: Date = .now) -> [TimelineRow] {
        guard let channelID, let timelineKey else { return [] }
        let posts = model.timelines[timelineKey]?.posts ?? []
        let all = messages(posts) { excerpt == nil && $0.channelID == channelID }
        // Replies are newer than the message they answer, so once that is loaded they all are, except in a part further back.
        let answered = Set(posts.lazy.filter(\.rootID.isEmpty).map(\.id))
        let threads = Dictionary(grouping: all.filter { answered.contains($0.post.rootID) }, by: \.post.rootID)
        var result: [TimelineRow] = []
        var previous: MMPost?
        var day: Date?
        var boundary = excerpt == nil ? unreadBoundary : nil
        for message in all where !answered.contains(message.post.rootID) {
            let post = message.post, isStray = !post.rootID.isEmpty
            // The server does not count these as messages of the conversation.
            if isStray, model.collapsed { continue }
            let start = Calendar.current.startOfDay(for: post.createdAt)
            if day != start {
                result.append(.day(DayLabel.text(for: post.createdAt, now: now), id: "day-\(Int(start.timeIntervalSince1970))"))
                (day, previous) = (start, nil)
            }
            if let date = boundary, post.createdAt > date, post.userID != model.me?.id {
                result.append(.unread)
                (boundary, previous) = (nil, nil)
            }
            let replies = threads[post.id] ?? []
            var row = model.row(post, delivery: message.delivery, files: message.files)
            row.startsGroup = !model.continues(previous, post)
            row.isStray = isStray
            row.replies = excerpt == nil ? replies.count : max(replies.count, post.replyCount)
            row.isMissingReplies = row.replies > replies.count
            row.isFolded = model.foldedThreads.contains(post.id)
            result.append(.post(row))
            previous = post
            if !replies.isEmpty, !row.isFolded {
                result += replyRows(replies, to: post, now: now)
                previous = nil
            }
        }
        return result
    }

    private func replyRows(_ replies: [Message], to root: MMPost, now: Date) -> [TimelineRow] {
        // They can be far above the line that marks new messages.
        let new = firstNew(replies.map(\.post), since: threadBoundaries[root.id] ?? unreadBoundary)
        var above = root
        return replies.map { message in
            var row = model.row(message.post, delivery: message.delivery, files: message.files)
            row.isReply = true
            row.isNew = message.post.id == new
            row.day = dayChange(from: above, to: message.post, now: now)
            row.startsGroup = above.id == root.id || row.isNew || !model.continues(above, message.post)
            above = message.post
            return .post(row)
        }
    }

    /// The open thread, starting with the message it answers.
    package func threadRows(now: Date = .now) -> [TimelineRow] {
        guard let rootID else { return [] }
        let new = firstNew((model.threads[rootID] ?? []).filter { $0.id != rootID }, since: threadBoundaries[rootID])
        var above: MMPost?
        return messages(model.threads[rootID] ?? []) { $0.rootID == rootID }.map { message in
            var row = model.row(message.post, delivery: message.delivery, files: message.files)
            row.day = above.flatMap { dayChange(from: $0, to: message.post, now: now) }
            row.isNew = message.post.id == new
            row.startsGroup = row.isNew || !model.continues(above, message.post)
            above = message.post
            return .post(row)
        }
    }

    private func dayChange(from above: MMPost, to post: MMPost, now: Date) -> String? {
        Calendar.current.isDate(above.createdAt, inSameDayAs: post.createdAt) ? nil : DayLabel.text(for: post.createdAt, now: now)
    }

    private func firstNew(_ replies: [MMPost], since date: Date?) -> String? {
        date.flatMap { date in replies.first { $0.createdAt > date && $0.userID != model.me?.id }?.id }
    }

    /// The last message the person wrote here, for changing it from the keyboard.
    package func lastOwnPost(inThread: Bool) -> MMPost? {
        let rows = inThread ? threadRows() : timelineRows()
        for case .post(let row) in rows.reversed() where row.delivery == .sent && (inThread || !row.isReply) && model.isOwn(row.post) { return row.post }
        return nil
    }
}
