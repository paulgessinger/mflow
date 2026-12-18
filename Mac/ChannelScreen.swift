import AppKit
import MFlowCore
import SwiftUI

#if MFLOW_TRANSCRIPT_BENCHMARK
typealias TranscriptReplacement = @MainActor (MMChannel, [MMPost]) -> AnyView
extension EnvironmentValues {
    @Entry var transcriptReplacement: TranscriptReplacement? = nil
    @Entry var eagerTranscript: Bool? = nil
    @Entry var benchmarkLiveControls = false
    @Entry var benchmarkDockedComposer = false
}
#endif

/// A mount lives for as long as SwiftUI can reuse its rows. Only the foreground
/// screen writes its snapshot. Switching the store's selection replaces store.posts.
@MainActor final class ChannelMount: Identifiable {
    let id: Int
    let channelID: String
    struct Snapshot: Equatable {
        let posts: [MMPost]
        let boundary: Date
        let canLoadOlder: Bool
    }
    var snapshot: Snapshot?

    init(channelID: String, version: Int) {
        self.channelID = channelID
        id = version
    }

    func reusable(in store: ChatStore, channel: MMChannel) -> Bool {
        guard let snapshot, channel.id == channelID,
              store.inbox.memberships[channelID]?.lastViewedAt == snapshot.boundary,
              store.inbox.unread(in: channel) == 0, store.inbox.mentions(in: channel) == 0,
              store.inbox.unreadThreadReplies(in: channel) == 0,
              store.queuedPosts(in: channelID, rootID: nil, excluding: snapshot.posts).isEmpty else { return false }
        return store.openingTimeline(in: channelID) == snapshot.posts
    }
}

/// The main window keeps one previous transcript. Check eligibility at channel
/// boundaries only. A live refresh must never replace the current editor or read visit.
struct RecentChannelScreens: View {
    let store: ChatStore
    let selected: MMChannel
    @Binding var inspectedThread: String?
    @State private var mounted: [ChannelMount] = []

    private var screens: [ChannelMount] {
        let current = mounted.first
        if current?.channelID == selected.id {
            return mounted.filter { store.channel(withID: $0.channelID) != nil }
        }
        let cached = mounted.last.flatMap { previous in
            store.jumpPostID == nil && inspectedThread == nil && !store.isViewingHistory &&
                previous.reusable(in: store, channel: selected) ? previous : nil
        }
        var next = [cached ?? ChannelMount(channelID: selected.id, version: store.selectionVersion)]
        if let current, let channel = store.channel(withID: current.channelID),
           current.reusable(in: store, channel: channel) {
            next.append(current)
        }
        return next
    }

    var body: some View {
        let next = screens
        ZStack {
            // Keep the stacking order stable when the two screens trade places.
            ForEach(next.sorted { $0.id < $1.id }) { mount in
                if let channel = store.channel(withID: mount.channelID) {
                    let active = channel.id == selected.id
                    ChannelScreen(store: store, channel: channel, independent: false,
                                  targetPostID: active ? store.jumpPostID : nil,
                                  inspectedThread: active ? $inspectedThread : .constant(nil), mount: mount)
                        .opacity(active ? 1 : 0)
                        .allowsHitTesting(active)
                        .disabled(!active)
                        .accessibilityHidden(!active)
                }
            }
        }
        .onChange(of: next.map(\.id), initial: true) { mounted = next }
        .onReceive(NotificationCenter.default.publisher(for: .mflowDiscardTimelines)) { _ in
            mounted = mounted.filter { $0.channelID == selected.id }
        }
    }
}

struct ChannelScreen: View {
    #if MFLOW_TRANSCRIPT_BENCHMARK
    @Environment(\.transcriptReplacement) private var transcriptReplacement
    @Environment(\.eagerTranscript) private var eagerTranscript
    @Environment(\.benchmarkDockedComposer) private var benchmarkDockedComposer
    #endif
    let store: ChatStore
    let channel: MMChannel
    let independent: Bool
    var targetPostID: String?
    var inspectedThread: Binding<String?>?
    private let mount: ChannelMount?
    private var active: Bool { mount == nil || store.selectedID == channel.id }

    @State private var timelineCache = ChannelTimelineCache()
    @State private var showFullTimeline = false
    @State private var firstPresentedID: String?
    @State private var initialOpening: ConversationOpening
    private var opening: ConversationOpening { independent || !active ? initialOpening : store.opening }
    @State private var localPosts: [MMPost] = []
    @State private var localCanPage = false
    @State private var loading = false
    @State private var sending = false
    @State private var localThreadID: String?
    private var thread: Binding<String?> { inspectedThread ?? $localThreadID }
    @Environment(\.conversationPanels) private var panels
    private var showPins: Bool { active && panels.wrappedValue.pinnedChannel == channel.id }
    @AppStorage("conversationInspectorWidth") private var inspectorWidth: Double = 360
    @GestureState private var dividerOffset: CGFloat = 0
    private var search: Bool { active && panels.wrappedValue.searchedChannel == channel.id }
    @State private var searchTerm = ""
    @State private var results: [MMPost] = []
    @State private var searching = false
    @State private var searchFailure: String?
    @State private var pins: [MMPost]?
    @State private var pinsError: String?
    @State private var memberCount: Int?
    @State private var selectedAnchor: String?
    @State private var expandedMembershipIDs: Set<String> = []
    @State private var presentationError: String?
    @State private var revision = 0
    @State private var independentAnchor: String?
    @Environment(\.controlActiveState) private var windowState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var enabled
    @State private var bottomVisible = false
    @State private var visibleReplyIDs: Set<String> = []
    @State private var loadedIndependentTimeline = false
    @State private var firstUnreadBoundary: Date?
    @State private var readVisit = InboxReadVisit()
    @State private var unreadRequest: ChannelUnreadRequest?
    @State private var resolvedUnread: UnreadActivityRows?
    @State private var dismissedNotice: UUID?
    private struct UnreadThreadTarget: Identifiable {
        let id = UUID()
        let rootID: String
        let replyID: String?
    }
    @State private var unreadThreadTarget: UnreadThreadTarget?
    @State private var positioned = false
    @State private var latestAtOpening: Date?
    @State private var additionalUnreadIDs: Set<String> = []
    @State private var scrollPosition = TranscriptPosition()
    @State private var reachedHistoryEnd = false
    @State private var loadingNewer = false
    @State private var nearBottom = true
    @State private var showNew = false

    init(store: ChatStore, channel: MMChannel, independent: Bool,
         targetPostID: String? = nil, inspectedThread: Binding<String?>? = nil, mount: ChannelMount? = nil) {
        self.store = store
        self.channel = channel
        self.independent = independent
        self.targetPostID = targetPostID
        self.inspectedThread = inspectedThread
        self.mount = mount
        let trace = independent ? ConversationOpening() : store.opening
        if !independent, store.selectedID == channel.id { trace.record("screen initialized") }
        _initialOpening = State(initialValue: trace)
        if independent {
            let cached = store.openingTimeline(in: channel.id)
            let hasOlder = store.cachedHasOlder(in: channel.id)
            _localPosts = State(initialValue: cached ?? [])
            _localCanPage = State(initialValue: hasOlder ?? false)
            _loading = State(initialValue: cached == nil || (cached?.isEmpty == true && hasOlder != false))
        }
    }

    private var posts: [MMPost] {
        if independent { return localPosts }
        return active ? store.posts : mount?.snapshot?.posts ?? []
    }
    private var canLoadOlder: Bool {
        if independent { return localCanPage }
        return active ? store.canLoadOlder : mount?.snapshot?.canLoadOlder ?? false
    }
    private var reusableSnapshot: ChannelMount.Snapshot? {
        guard mount != nil, active, bottomVisible, !showFullTimeline, !viewingHistory,
              targetPostID == nil, selectedAnchor == nil, expandedMembershipIDs.isEmpty,
              thread.wrappedValue == nil, !showPins, !search, searchTerm.isEmpty,
              !sending, presentationError == nil, !store.isLoadingOlder, !showNew,
              unreadRequest == nil, additionalUnreadIDs.isEmpty,
              let boundary = readBoundary, let latest = posts.last, latest.createdAt <= boundary,
              posts.count <= 400
        else { return nil }
        return .init(posts: posts, boundary: boundary, canLoadOlder: canLoadOlder)
    }
    private var expandThreads: Bool { store.inbox.settings[expandThreads: channel.id] }
    private var loadedRootIDs: Set<String> { Set(posts.lazy.filter { $0.rootID.isEmpty }.map(\.id)) }
    private var draftKey: String { channel.id }
    private var title: String { (channel.isDM ? "" : "# ") + channel.workspaceTitle }
    private var reloadID: String { "\(store.revision(in: channel.id))-\(revision)" }
    private var viewingHistory: Bool { independent ? independentAnchor != nil : active && store.isViewingHistory }
    private var hasLatestPosts: Bool { active && !viewingHistory && (independent ? loadedIndependentTimeline : store.hasLoadedTimeline) }
    private var readBoundary: Date? { firstUnreadBoundary ?? store.inbox.memberships[channel.id]?.lastViewedAt }
    private var unreadRows: UnreadActivityRows? {
        guard let request = unreadRequest, request.snapshot.userID == store.user?.id else { return nil }
        return resolvedUnread ?? timelineCache.unreadRows(request: request, posts: posts)
    }
    private var readyToPosition: Bool {
        guard active else { return false }
        let loaded = independent ? loadedIndependentTimeline : store.hasLoadedTimeline
        return (loaded || viewingHistory) &&
            (readBoundary != nil || store.inbox.snapshot.hasLoadedMemberships || store.isOffline || store.inbox.lastRefreshFailed)
    }

    // Keep the opening evidence while this screen is mounted. The normal foreground
    // read receipt can clear the sidebar before someone has found the relevant reply.
    private func captureUnread(previous: SidebarChannelActivity, activity: SidebarChannelActivity) {
        guard activity.hasActivity else { return }
        let manual = activity.markedUnread && !previous.markedUnread
        let newThreads = activity.threadReplies > previous.threadReplies
        let added = activity.messages > previous.messages || activity.mentions > previous.mentions
        let awayFromLatest = !readingInForeground || !nearBottom || viewingHistory
        let wasAlreadyHere = latestAtOpening.map { channel.lastPostAt <= $0 && (posts.last?.createdAt ?? .distantPast) <= $0 } ?? false
        guard (unreadRequest == nil && (previous == activity || !positioned)) || manual || newThreads ||
                (added && (awayFromLatest || (unreadRequest == nil && wasAlreadyHere))) else { return }
        captureUnread()
    }

    private func captureUnread() {
        unreadRequest = ChannelUnreadRequest(store: store, channel: channel)
        resolvedUnread = nil
    }

    private struct UnreadLookup: Equatable {
        let id: UUID
        let offline: Bool
    }

    private var unreadLookup: UnreadLookup? {
        guard let request = unreadRequest, hasLatestPosts || viewingHistory || store.isOffline || store.errorMessage != nil else { return nil }
        return UnreadLookup(id: request.id, offline: store.isOffline)
    }

    private func resolveUnread() async {
        guard let request = unreadRequest, let lookup = unreadLookup, lookup.id == request.id,
              let rows = unreadRows else { return }
        let loaded = loadedRootIDs
        let hiddenThread = rows.threads.first { $0.id != thread.wrappedValue && !loaded.contains($0.id) }
        guard request.needsLookup(rows, previewing: hiddenThread) else { return }
        let resolved = try? await request.resolve(in: store, posts: posts, previewing: hiddenThread?.id) { cached in
            if unreadLookup == lookup { resolvedUnread = cached }
        }
        guard !Task.isCancelled, unreadLookup == lookup, let resolved else { return }
        resolvedUnread = resolved
    }

    private func openUnread(_ route: JumpRoute) {
        switch route {
        case let .thread(_, rootID, replyID):
            panels.wrappedValue.pinnedChannel = nil
            unreadThreadTarget = UnreadThreadTarget(rootID: rootID, replyID: replyID)
            thread.wrappedValue = rootID
        case let .message(_, postID):
            positioned = true
            additionalUnreadIDs.insert(postID)
            thread.wrappedValue = nil
            panels.wrappedValue.pinnedChannel = nil
            Task { await navigateToPost(postID) }
        default: break
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let hasInspector = thread.wrappedValue != nil || showPins
            if geometry.size.width <= 1 || geometry.size.height <= 1 {
                // AppKit asks for a fitting size before this pane has a viewport.
                // Lay out message rows once they can measure at their real line width.
                Color.clear
            } else if hasInspector && geometry.size.width < 600 {
                inspectorContent.frame(width: geometry.size.width, height: geometry.size.height)
            } else {
                // Both panes fill the same viewport. Opening a short pin list cannot change the
                // channel's height, and successive threads inherit the user's divider position.
                let maximumWidth = min(520, geometry.size.width - 286)
                let restingWidth = min(inspectorWidth, maximumWidth)
                let panelWidth = hasInspector ? min(maximumWidth, max(280, restingWidth - dividerOffset)) : 0
                HStack(spacing: 0) {
                    channelBody.frame(width: max(0, geometry.size.width - panelWidth - (hasInspector ? 1 : 0)),
                                      height: geometry.size.height)
                    if hasInspector {
                        inspectorDivider(restingWidth: restingWidth, maximumWidth: maximumWidth)
                        inspectorContent.frame(width: panelWidth, height: geometry.size.height)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }

        .conversationReadVisit($readVisit)
        .onChange(of: reusableSnapshot, initial: true) { _, snapshot in
            if active { mount?.snapshot = snapshot }
        }
        .onChange(of: active) { _, visible in
            if visible {
                mount?.snapshot = reusableSnapshot
                readVisit = InboxReadVisit()
                scrollPosition.bottom()
                opening.record("reused transcript")
            } else {
                positioned = false
                latestAtOpening = nil
            }
        }
        .onChange(of: SidebarChannelActivity(channel: channel, inbox: store.inbox), initial: true) { previous, activity in
            guard active else { return }
            captureUnread(previous: previous, activity: activity)
        }
        .task(id: unreadLookup) { await resolveUnread() }
        .onChange(of: store.inbox.memberships[channel.id]?.lastViewedAt, initial: true) { _, date in
            guard active else { return }
            if store.inbox.holdsUnread(channel.id, for: readVisit) {
                firstUnreadBoundary = date
                if unreadRequest?.snapshot.memberships[channel.id]?.lastViewedAt != date { captureUnread() }
            } else if firstUnreadBoundary == nil {
                firstUnreadBoundary = date
            }
        }
        .background {
            if active { ConversationHeading(store: store, channel: channel, title: title, subtitle: subtitle) }
        }
        .environment(\.messageTeamID, channel.teamID)
        .task(id: reloadID) {
            if independent { await refreshIndependent() }
        }
        .onReceive(store.reactions.confirmed) { change in
            if independent { change.apply(to: &localPosts) }
        }
        .onReceive(store.sentPosts) { post in
            guard independent, independentAnchor == nil, post.channelID == channel.id else { return }
            localPosts = store.merged(localPosts, [post])
        }
        .task(id: active) {
            guard active, !channel.isDM else { return }
            let count = try? await store.client?.memberCount(in: channel.id)
            if !Task.isCancelled, active { memberCount = count }
        }
        .onChange(of: targetPostID) { old, new in
            if old != nil, new == nil, !sending {
                positioned = false
                selectedAnchor = nil
                firstUnreadBoundary = store.inbox.memberships[channel.id]?.lastViewedAt
            }
        }
        .task(id: targetPostID) {
            if let targetPostID {
                positioned = true
                if independent { await navigateToPost(targetPostID) } else { selectedAnchor = targetPostID }
            }
        }
        .onChange(of: thread.wrappedValue) { _, root in
            if root != nil { panels.wrappedValue.pinnedChannel = nil }
            if root != unreadThreadTarget?.rootID { unreadThreadTarget = nil }
        }
    }

    private func inspectorDivider(restingWidth: CGFloat, maximumWidth: CGFloat) -> some View {
        Divider().overlay {
            Color.clear.frame(width: 8).contentShape(Rectangle())
                .pointerStyle(.columnResize)
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($dividerOffset) { drag, offset, _ in offset = drag.translation.width }
                    .onEnded { drag in inspectorWidth = min(maximumWidth, max(280, restingWidth - drag.translation.width)) })
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Inspector width")
        .accessibilityValue("\(Int(restingWidth)) points")
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = direction == .increment ? 20 : -20
            inspectorWidth = min(maximumWidth, max(280, restingWidth + step))
        }
        .zIndex(1)
    }

    private var subtitle: String {
        let kind: String = switch channel.type { case "D": "Direct message"; case "G": "Group message"; case "P": "Private channel"; default: "Public channel" }
        let count = memberCount.map { String(localized: "\($0) members") }
        return [kind, count, channel.teamDisplayName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
    private var composerText: Binding<String> {
        Binding(get: { store.draftText(in: draftKey) }, set: { store.setDraftText($0, in: draftKey) })
    }

    // A channel receipt can precede opening an unfollowed thread. Keep its
    // identified replies until that thread's own read position reaches them.
    private func remainingOpeningThreads(in rows: UnreadActivityRows?) -> [ChannelThreadActivity] {
        guard let rows else { return [] }
        let current = store.inbox.snapshot
        return rows.threads.filter { activity in
            if unreadRequest?.snapshot.threads[activity.id] != nil {
                return current.threads[activity.id].map { current.unreadReplyCount($0) > 0 } ?? false
            }
            return activity.lastActivity > (current.localThreadReads?[channel.id]?[activity.id] ?? .distantPast)
        }
    }

    private func pendingThreads(in rows: UnreadActivityRows?) -> [ChannelThreadActivity] {
        let opening = remainingOpeningThreads(in: rows)
        let hasUnread = store.inbox.unread(in: channel) > 0 || store.inbox.unreadThreadReplies(in: channel) > 0 ||
            store.inbox.mentions(in: channel) > 0
        let unreadThreads = hasUnread ? store.inbox.snapshot.channelThreadActivity(in: channel, posts: posts) : []
        guard !unreadThreads.isEmpty else { return opening }
        guard !opening.isEmpty else { return unreadThreads }
        // Keep resolved previews for older threads, but use live activity for new replies.
        var pending = Dictionary(uniqueKeysWithValues: opening.map { ($0.id, $0) })
        for thread in unreadThreads {
            if let prior = pending[thread.id], prior.lastActivity == thread.lastActivity,
               prior.unreadCount == thread.unreadCount, prior.firstKnownUnreadReply != nil { continue }
            pending[thread.id] = thread
        }
        return pending.values.sorted { ($0.lastActivity, $0.id) > ($1.lastActivity, $1.id) }
    }

    #if MFLOW_TRANSCRIPT_BENCHMARK
    @ViewBuilder private func benchmarkTimeline(activity: UnreadActivityRows?, threads: [ChannelThreadActivity]) -> some View {
        if let transcriptReplacement { transcriptReplacement(channel, posts) }
        else { timeline(unreadRows: activity, openingThreads: threads) }
    }
    #endif

    @ViewBuilder private func transcript(_ table: NativeTranscript) -> some View {
        #if MFLOW_TRANSCRIPT_BENCHMARK
        if let eagerTranscript {
            let content = ForEach(table.items) { item in item.content() }
            ScrollView {
                Group {
                    if eagerTranscript { VStack(alignment: .leading, spacing: 0) { content } }
                    else { LazyVStack(alignment: .leading, spacing: 0) { content } }
                }.padding(.horizontal, 8)
            }.defaultScrollAnchor(.bottom, for: .initialOffset).transcriptHoverViewport(active: active)
        } else if benchmarkDockedComposer {
            table.docked.transcriptHoverViewport(active: active, native: true)
        } else { table.transcriptHoverViewport(active: active, native: true) }
        #else
        table.transcriptHoverViewport(active: active, native: true)
        #endif
    }

    @ViewBuilder private func timeline(unreadRows: UnreadActivityRows?, openingThreads: [ChannelThreadActivity]) -> some View {
        // Keep row offsets and neighbors in the same snapshot as their content.
        let allPosts = posts
        let _ = opening.record("timeline preparation started")
        let roots = timelineCache.roots(in: allPosts)
        let timelinePosts = expandThreads ? allPosts : roots
        let queued = !active || viewingHistory ? [] : store.queuedPosts(in: channel.id, rootID: nil, excluding: allPosts)
        let firstUnreadID = firstUnread(in: timelinePosts, activity: unreadRows)?.id
        let target = selectedAnchor.flatMap { id in allPosts.first { $0.id == id } }
        let targetRow = target.flatMap { post in
            expandThreads || post.rootID.isEmpty ? post : roots.first { $0.id == post.rootID }
        }
        let allRows = timelineCache.rows(in: allPosts, firstUnreadID: firstUnreadID,
                                         expandedIDs: expandedMembershipIDs, revealing: targetRow?.id, expandThreads: expandThreads)
        let unreadByRoot = Dictionary(uniqueKeysWithValues: openingThreads.map { ($0.id, $0.unreadCount) })
        let threads = timelineCache.threads(in: allPosts, unread: unreadByRoot)
        let rows = showFullTimeline || viewingHistory || targetRow != nil ? allRows[...]
            : ChannelTimelineRow.openingRows(allRows, unread: firstUnreadID, threads: unreadByRoot, keeping: firstPresentedID)
        let cachedTarget = OpeningTarget(unread: firstUnreadID, threads: openingThreads, roots: roots)
        let _ = opening.record("timeline rows prepared")
        if timelinePosts.isEmpty && queued.isEmpty && ((independent && loading) || (!independent && store.isLoadingPosts)) {
            TranscriptLoadingView()
        } else if timelinePosts.isEmpty && queued.isEmpty {
            ContentUnavailableView(allPosts.contains(where: { !$0.rootID.isEmpty }) ? "Recent messages are in threads" : "No messages yet",
                                   systemImage: "bubble.left.and.bubble.right")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let items = transcriptItems(rows, posts: timelinePosts, context: allPosts, threads: threads,
                                        firstUnread: firstUnreadID, queued: queued)
            let replies = inlineReadCandidates(openingThreads, posts: allPosts)
            transcript(NativeTranscript(store: store, channel: channel, posts: allPosts, items: items,
                                        request: scrollPosition, active: active, trackedPostIDs: Set(replies.map(\.id)),
                                        openThread: openThread,
                                        interacted: { positioned = true }) { viewport in
                opening.record("first transcript layout")
                bottomVisible = viewport.atBottom
                visibleReplyIDs = viewport.visibleTrackedIDs
                nearBottom = viewport.nearBottom
                if viewport.atBottom { opening.record("bottom visible") }
                if viewport.nearBottom { showNew = false }
                if active, viewport.atTop, rows.startIndex > 0, !showFullTimeline, let first = rows.first {
                    showFullTimeline = true
                    scrollPosition.scrollTo(id: first.id, anchor: .top)
                }
            })
                .background {
                    // Each reply owns its delay so scrolling another thread into view
                    // doesn't restart timers for replies that stayed on screen.
                    ForEach(replies.filter { visibleReplyIDs.contains($0.id) }) { reply in
                        Color.clear.task(id: readVisit) {
                            let visit = readVisit
                            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                            guard visibleReplyIDs.contains(reply.id), visit == readVisit, expandThreads,
                                  readingInForeground, hasLatestPosts, !store.isOffline else { return }
                            await store.inbox.viewedThread(reply.rootID, in: channel, through: reply.createdAt, visit: visit)
                        }
                    }
                }
                .onChange(of: expandThreads) {
                    if positioned, nearBottom, !viewingHistory {
                        scrollPosition.bottom()
                    }
                }
                .onChange(of: rows.first?.id, initial: true) { _, id in
                    if !showFullTimeline { firstPresentedID = id }
                }
                .onChange(of: cachedTarget, initial: true) { previous, target in
                    guard active, !readyToPosition, !positioned, targetPostID == nil else { return }
                    // The initial bottom anchor already handles a read channel. A cached thread
                    // or divider can be targeted immediately, before the latest page arrives.
                    if target != .bottom || previous != .bottom { applyOpeningTarget(target) }
                    opening.record("cached position applied")
                }
                .task(id: readyToPosition && targetPostID == nil) {
                    guard readyToPosition, !positioned, targetPostID == nil else { return }
                    opening.record("final positioning started")
                    await positionOnOpen()
                }
                .onChange(of: posts.last?.id, initial: true) { old, new in
                    guard new != nil else { return }
                    guard selectedAnchor == nil else { return }
                    if old != new, positioned, !viewingHistory, nearBottom {
                        scrollPosition.bottom()
                    } else if old != new, positioned, !viewingHistory { showNew = true }
                }
                .onChange(of: target?.rootID, initial: true) { _, root in
                    guard !expandThreads, let root, !root.isEmpty else { return }
                    panels.wrappedValue.pinnedChannel = nil
                    thread.wrappedValue = root
                }
                .onChange(of: targetRow?.id, initial: true) { _, id in
                    guard let id else { return }
                    showFullTimeline = true
                    if targetRow?.isMembershipNotice == true { expandedMembershipIDs.insert(id) }
                    scrollPosition.scrollTo(id: id, anchor: .center)
                    selectedAnchor = nil
                }
                .overlay(alignment: .bottom) {
                    if showNew {
                        Button("New messages ↓") {
                            scrollPosition.bottom()
                        }.buttonStyle(.borderedProminent).padding(8)
                    }
                }
        }
    }

    private func transcriptItems(_ rows: ArraySlice<ChannelTimelineRow>, posts: [MMPost], context: [MMPost],
                                 threads: [String: ThreadSummary], firstUnread: String?,
                                 queued: [QueuedMessage]) -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        if rows.startIndex == 0 && canLoadOlder {
            items.append(TranscriptItem(.older) {
                Button("Load older messages") {
                    let anchor = posts.first
                    Task {
                        if independent { await olderIndependent() } else { await store.loadOlder() }
                        if let anchor { scrollPosition.scrollTo(id: pagingAnchor(for: anchor), anchor: .top) }
                    }
                }.buttonStyle(.borderless).frame(maxWidth: .infinity).padding(.vertical, 12)
            })
        }
        let selected = thread.wrappedValue
        let reactions = store.reactions.overlay
        for row in rows {
            let post = reactions.displaying(posts[row.index])
            let prior = row.index > 0 && row.id != rows.first?.id ? posts[row.index - 1] : nil
            let unread = post.id == firstUnread
            if unread { items.append(TranscriptItem(.unread(post.id)) { UnreadMessagesDivider() }) }
            if prior.map({ !Calendar.current.isDate($0.createdAt, inSameDayAs: post.createdAt) }) ?? true {
                items.append(TranscriptItem(.day(post.id)) { dayPill(post.createdAt) })
            }
            let grouped = !unread && post.groups(with: prior)
            let candidate: Bool
            if case .message = row.content {
                candidate = post.rootID.isEmpty && threads[post.id] == nil && selected != post.id
            } else { candidate = false }
            items.append(TranscriptItem(.message(post.id), post: post, grouped: grouped, candidate: candidate) {
                TimelinePostContent(row: row, expandedIDs: $expandedMembershipIDs) {
                    messageRow(post, context: context, threads: threads, grouped: grouped)
                }
            })
        }
        var previous = posts.last
        for entry in queued {
            let post = entry.pendingPost(userID: store.user?.id ?? "")
            if previous.map({ !Calendar.current.isDate($0.createdAt, inSameDayAs: post.createdAt) }) ?? true {
                items.append(TranscriptItem(.day(post.id)) { dayPill(post.createdAt) })
            }
            items.append(.queued(entry, post: post, after: previous, store: store, sending: store.isDelivering(entry.id)))
            previous = post
        }
        items.append(TranscriptItem(.bottom) { Color.clear.frame(height: 2) })
        if viewingHistory && !reachedHistoryEnd {
            items.append(TranscriptItem(.newer) {
                Button("Load newer messages") { Task { await loadNewer() } }
                    .buttonStyle(.borderless).disabled(loadingNewer).padding(.bottom, 8)
            })
        }
        return items
    }

    private func inlineReadCandidates(_ activity: [ChannelThreadActivity], posts: [MMPost]) -> [MMPost] {
        guard expandThreads, positioned, readingInForeground, hasLatestPosts, !store.isOffline,
              !activity.isEmpty else { return [] }
        var pending = Dictionary(activity.map { ($0.id, $0.lastActivity) }, uniquingKeysWith: max)
        var replies: [MMPost] = []
        // A page may contain only older replies, or a reply whose root has paged out.
        for post in posts.reversed() where !post.rootID.isEmpty {
            guard let latest = pending.removeValue(forKey: post.rootID), post.createdAt >= latest,
                  !store.inbox.holdsUnread("thread-" + post.rootID, for: readVisit),
                  !store.inbox.holdsUnread(channel.id, for: readVisit) else { continue }
            replies.append(post)
            if pending.isEmpty { break }
        }
        return replies
    }

    private func openThread(_ rootID: String) {
        panels.wrappedValue.pinnedChannel = nil
        unreadThreadTarget = nil
        thread.wrappedValue = rootID
    }

    private func messageRow(_ post: MMPost, context: [MMPost], threads: [String: ThreadSummary], grouped: Bool) -> some View {
        let rootID = post.rootID.isEmpty ? post.id : post.rootID
        return ChannelMessageRow(post: post, channel: channel, context: context, store: store, grouped: grouped,
                                 thread: threads[post.id], replyParent: threads[post.rootID]?.root,
                                 threadOpen: thread.wrappedValue == rootID,
                                 openThread: { openThread(rootID) })
            .padding(.leading, post.rootID.isEmpty ? 0 : 24)
    }

    private func pagingAnchor(for post: MMPost) -> String {
        guard post.isMembershipNotice else { return post.id }
        let timelinePosts = expandThreads ? posts : ThreadSummary.roots(in: posts)
        guard let index = timelinePosts.firstIndex(where: { $0.id == post.id }) else { return post.id }
        let firstUnreadID = firstUnread(in: timelinePosts, activity: unreadRows)?.id
        let rows = ChannelTimelineRow.rows(in: timelinePosts, firstUnreadID: firstUnreadID, expandedIDs: expandedMembershipIDs)
        return rows.last(where: { $0.index <= index })?.id ?? post.id
    }

    private func hiddenUnread(in rows: UnreadActivityRows, threads: [ChannelThreadActivity]) -> (post: MMPost, route: JumpRoute)? {
        guard thread.wrappedValue == nil, !viewingHistory, hasLatestPosts || store.isOffline else { return nil }
        let loadedRoots = loadedRootIDs
        for activity in threads where !loadedRoots.contains(activity.id) {
            if let post = activity.firstKnownUnreadReply ?? activity.root {
                return (post, .thread(channelID: channel.id, rootID: activity.id, replyID: activity.firstKnownUnreadReply?.id))
            }
        }
        // The divider already identifies channel activity on this page. Only
        // offer a jump when all identified channel messages are outside it.
        if let post = rows.messages.first, !rows.messages.contains(where: { loadedRoots.contains($0.id) }),
           store.inbox.unread(in: channel) > 0 || store.inbox.mentions(in: channel) > 0 {
            return (post, .message(channelID: channel.id, postID: post.id))
        }
        return nil
    }

    private var composer: some View {
        ChannelComposer(store: store, key: draftKey, channelID: channel.id, rootID: nil,
                        placeholder: "Message \(title)", text: composerText,
                        isSending: sending || store.isSubmittingDraft(draftKey), send: submit,
                        autofocus: thread.wrappedValue == nil && !showPins,
                        latestPosts: hasLatestPosts ? posts : [])
            .padding(.horizontal, 14).padding(.bottom, 12).padding(.top, 6)
    }

    private var channelBody: some View {
        opening.record("channel body started")
        let activity = unreadRows
        let openingThreads = pendingThreads(in: activity)
        return VStack(spacing: 0) {
            if viewingHistory {
                HStack { Image(systemName: "clock.arrow.circlepath"); Text("Message history"); Spacer()
                    Button("Back to latest") {
                        Task {
                            positioned = true
                            reachedHistoryEnd = false
                            if independent { independentAnchor = nil; await refreshIndependent() }
                            else { await store.returnToLatest() }
                            selectedAnchor = expandThreads ? posts.last?.id : posts.last { $0.rootID.isEmpty }?.id
                        }
                    }
                }.padding(.horizontal).padding(.vertical, 5).background(.bar)
            }
            if let presentationError {
                HStack { Text(verbatim: presentationError); Spacer()
                    Button("Dismiss", systemImage: "xmark") { self.presentationError = nil }.labelStyle(.iconOnly)
                }.padding(8).foregroundStyle(.secondary)
            }
            if !channel.header.isEmpty {
                MessageText(source: channel.header, size: NSFont.preferredFont(forTextStyle: .caption1).pointSize)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 5)
                Divider()
            }
            if search { searchStrip }
            if let request = unreadRequest, request.id != dismissedNotice, let activity,
               let target = hiddenUnread(in: activity, threads: openingThreads) {
                ChannelUnreadNotice(store: store, request: request, rows: activity, post: target.post, route: target.route,
                                    open: openUnread, dismiss: { dismissedNotice = request.id })
                    .id(request.id)
            }
            #if MFLOW_TRANSCRIPT_BENCHMARK
            let transcript = benchmarkTimeline(activity: activity, threads: openingThreads)
            #else
            let transcript = timeline(unreadRows: activity, openingThreads: openingThreads)
            #endif
            transcript.safeAreaInset(edge: .bottom, spacing: 0) {
                TranscriptAccessory(active: active) {
                    VStack(spacing: 0) {
                        TypingIndicator(people: store.typingPeople(in: channel.id))
                            .padding(.trailing, 14)
                        if !openingThreads.isEmpty {
                            UnreadThreadPill(store: store, channel: channel, threads: openingThreads,
                                             inspected: thread.wrappedValue, open: openUnread)
                        }
                        composer
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(TranscriptActions(store: store, active: active, refresh: {
            guard active else { return }
            if !independent { await store.reloadPosts() }
            revision += 1
        }, report: { if active { presentationError = $0 } }))
        .attachmentDropTarget(store: store.attachments, key: draftKey)
        .onChange(of: hasLatestPosts, initial: true) { _, loaded in
            guard loaded else { return }
            let latestRoot = posts.last(where: { $0.rootID.isEmpty })
            latestAtOpening = latestRoot?.createdAt ?? .distantPast
            if latestRoot == nil && targetPostID == nil && (!expandThreads || posts.isEmpty) { positioned = true }
        }
        .onChange(of: posts.last(where: { $0.rootID.isEmpty })?.createdAt) { previous, latest in
            guard let latestAtOpening, let latest, latest > max(latestAtOpening, previous ?? .distantPast),
                  positioned, hasLatestPosts,
                  !store.inbox.holdsUnread(channel.id, for: readVisit) else { return }
            // Keep the opening divider while reading history. For live arrivals use the last
            // foreground read position so an inactive window shows exactly what was missed.
            if readingInForeground && nearBottom {
                firstUnreadBoundary = latest
            } else {
                let after = max(latestAtOpening, previous ?? .distantPast)
                let incoming = posts.filter { $0.createdAt > after && $0.rootID.isEmpty && $0.userID != store.user?.id }
                additionalUnreadIDs.formUnion(incoming.map(\.id))
                if let viewed = store.inbox.memberships[channel.id]?.lastViewedAt, viewed > (readBoundary ?? .distantPast) {
                    firstUnreadBoundary = viewed
                }
            }
        }
        .task(id: visibleLatestPost?.id) {
            guard let latest = visibleLatestPost else { return }
            let visit = readVisit
            let selection = store.selectionVersion
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard independent || store.selectionVersion == selection, visibleLatestPost?.id == latest.id else { return }
            await store.inbox.viewedLatest(channel: channel, through: latest.createdAt, visit: visit)
        }
    }
    private var visibleLatestPost: MMPost? {
        guard independent || store.navigation == .channel(channel.id),
              positioned, readingInForeground, hasLatestPosts, !store.isOffline,
              bottomVisible || (!expandThreads && !posts.contains(where: { $0.rootID.isEmpty })) else { return nil }
        return store.inbox.latestReadPost(in: channel, posts: posts, hasOlder: independent ? localCanPage : store.canLoadOlder,
                                          fetchedLatestID: store.latestFetchedIDs[channel.id], visit: readVisit)
    }
    private var readingInForeground: Bool { active && scenePhase == .active && windowState == .key && enabled }
    @ViewBuilder private var inspectorContent: some View {
        if let threadID = thread.wrappedValue {
            let target = unreadThreadTarget.flatMap { $0.rootID == threadID ? $0 : nil }
            let replyIDs = remainingOpeningThreads(in: unreadRows).first { $0.id == threadID }?.unreadReplyIDs ?? []
            ChannelThread(store: store, channel: channel, rootID: threadID, close: { thread.wrappedValue = nil },
                          targetReplyID: target?.replyID ?? (targetPostID != threadID ? targetPostID : nil),
                          openingUnreadReplyIDs: replyIDs.union(target?.replyID.map { [$0] } ?? []),
                          revealRequestID: target?.id)
                .id(threadID)
        } else if showPins {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Pinned messages").font(.headline)
                    Spacer()
                    Button("Close pinned messages", systemImage: "xmark") { panels.wrappedValue.pinnedChannel = nil }
                        .labelStyle(ConversationHoverIconLabelStyle()).buttonStyle(.borderless).help("Close pinned messages")
                }.padding(.horizontal, 14).padding(.vertical, 10)
                Divider()
                if let pinsError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: pinsError).foregroundStyle(.secondary)
                        Button("Retry") { revision += 1 }
                    }.padding()
                } else if let pins {
                    if pins.isEmpty {
                        Label("No pinned messages", systemImage: "pin")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 32)
                    } else {
                        List(pins) { post in
                            Button { Task { await navigateToPost(post.id); panels.wrappedValue.pinnedChannel = nil } } label: {
                                CompactPost(post: post, store: store).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }.listStyle(.plain)
                    }
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading pinned messages")
                        .frame(maxWidth: .infinity).padding(.top, 32)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .task(id: reloadID) { await refreshPins() }
        }
    }
    private func dayPill(_ date: Date) -> some View {
        let calendar = Calendar.current
        let label = calendar.isDateInToday(date) ? String(localized: "Today")
            : calendar.isDateInYesterday(date) ? String(localized: "Yesterday")
            : date.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
        return Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 3)
            .background(.regularMaterial, in: Capsule()).overlay { Capsule().strokeBorder(.quaternary) }
            .frame(maxWidth: .infinity).padding(.vertical, 8)
            .accessibilityAddTraits(.isHeader)
    }
    private var searchStrip: some View {
        VStack(spacing: 3) {
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("Search this conversation", text: $searchTerm).textFieldStyle(.plain)
                if searching { ProgressView().controlSize(.small) }
                Button("Close search", systemImage: "xmark.circle.fill") { panels.wrappedValue.searchedChannel = nil }.labelStyle(.iconOnly)
            }.padding(.horizontal, 14).padding(.vertical, 8)
            if let searchFailure { Text(searchFailure).foregroundStyle(.secondary).font(.caption) }
            else if !searchTerm.isEmpty && !searching && results.isEmpty { Text("No matching messages").font(.caption).padding(4) }
            if !results.isEmpty {
                ScrollView { LazyVStack(alignment: .leading) {
                    ForEach(results) { post in
                        Button { panels.wrappedValue.searchedChannel = nil; Task { await navigateToPost(post.id) } } label: { CompactPost(post: post, store: store) }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 14) }.frame(maxHeight: 190)
            }
            Divider()
        }.task(id: searchTerm) { await performSearch() }
    }
    private func performSearch() async {
        let term = searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        results = []; searchFailure = nil; searching = false
        guard !term.isEmpty else { return }
        results = posts.filter { $0.message.localizedCaseInsensitiveContains(term) }.reversed()
        guard !store.isOffline, let client = store.client else { return }
        searching = true
        do {
            try await Task.sleep(for: .milliseconds(250))
            let terms = channel.isDM ? term : "in:\(channel.name) \(term)"
            let fetched = try await client.searchMessages(terms, teamID: channel.teamID.isEmpty ? nil : channel.teamID)
            try Task.checkCancellation()
            results = fetched.filter { $0.channelID == channel.id }
            await store.resolveAuthors(results)
        } catch { if !Task.isCancelled { searchFailure = error.localizedDescription } }
        if !Task.isCancelled { searching = false }
    }

    private func firstUnread(in timeline: [MMPost], activity: UnreadActivityRows?) -> MMPost? {
        // Followed threads have their own read cursors. Keep the opening reply IDs
        // even after viewing an inline reply clears its thread's unread badge.
        let identified = activity?.unreadPostIDs
        let boundary = readBoundary.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
        guard boundary != nil || (expandThreads && identified?.isEmpty == false) else { return nil }
        guard var index = timeline.firstIndex(where: { post in
            guard post.userID != store.user?.id else { return false }
            if !post.rootID.isEmpty { return identified?.contains(post.id) == true }
            guard let boundary, post.createdAt > boundary else { return false }
            guard let identified else { return true }
            return identified.contains(post.id) || additionalUnreadIDs.contains(post.id)
        }) else { return nil }
        // A run of membership notices has one disclosure row. Keep it together
        // when the first notice after the read boundary is our own join or leave.
        if let boundary, timeline[index].isMembershipNotice {
            while index > 0, timeline[index - 1].isMembershipNotice, timeline[index - 1].createdAt > boundary,
                  Calendar.current.isDate(timeline[index - 1].createdAt, inSameDayAs: timeline[index].createdAt) {
                index -= 1
            }
        }
        return timeline[index]
    }

    private enum OpeningTarget: Equatable {
        case divider(String), thread(String), bottom

        init(unread: String?, threads: [ChannelThreadActivity], roots: [MMPost]) {
            if let unread { self = .divider(unread) }
            else if let thread = threads.first(where: { activity in roots.contains { $0.id == activity.id } }) {
                self = .thread(thread.id)
            } else { self = .bottom }
        }
    }

    private func applyOpeningTarget(_ target: OpeningTarget) {
        switch target {
        case .divider(let id):
            scrollPosition.scrollTo(id: id, anchor: .top)
        case .thread(let id):
            scrollPosition.scrollTo(id: id, anchor: .center)
        case .bottom:
            scrollPosition.bottom()
        }
    }

    private func positionOnOpen() async {
        let roots = timelineCache.roots(in: posts)
        let rows = expandThreads ? posts : roots
        var anchor = firstUnread(in: rows, activity: unreadRows)
        var fetchedContext: [MMPost] = []
        if let boundary = readBoundary, boundary.timeIntervalSince1970 > 0 {
            let hasOlder = independent ? localCanPage : store.canLoadOlder
            if hasOlder, let first = rows.first, first.createdAt > boundary,
               !store.isOffline, let client = store.client, let userID = store.user?.id {
                do {
                    opening.record("unread context requested")
                    let context = try await client.unreadTimeline(userID: userID, channelID: channel.id, collapsed: !expandThreads)
                    try Task.checkCancellation()
                    guard !positioned, targetPostID == nil, selectedAnchor == nil, store.client === client else { return }
                    opening.record("unread context ready")
                    let activity = unreadRequest.map { UnreadActivityRows(request: $0, posts: context) }
                    let contextRows = expandThreads ? context : ThreadSummary.roots(in: context)
                    if let firstUnread = firstUnread(in: contextRows, activity: activity) {
                        if !rows.contains(where: { $0.id == firstUnread.id }) {
                            if independent {
                                independentAnchor = firstUnread.id
                                localPosts = context
                                localCanPage = true
                            } else { store.showUnreadContext(context, in: channel.id) }
                            fetchedContext = context
                        }
                        anchor = firstUnread
                    }
                } catch {
                    if Task.isCancelled { return }
                }
            }
        }
        guard !Task.isCancelled, !positioned, targetPostID == nil else { return }
        latestAtOpening = roots.last?.createdAt ?? .distantPast
        positioned = true
        applyOpeningTarget(OpeningTarget(unread: anchor?.id, threads: remainingOpeningThreads(in: unreadRows), roots: roots))
        opening.record("final position applied")
        if !fetchedContext.isEmpty { await store.resolveAuthors(fetchedContext) }
    }

    private func loadNewer() async {
        guard let client = store.client, let last = posts.last, !loadingNewer else { return }
        loadingNewer = true
        defer { loadingNewer = false }
        do {
            let page = try await client.timeline(after: last.id, in: channel.id, collapsed: !expandThreads)
            guard !Task.isCancelled, store.client === client, viewingHistory, posts.last?.id == last.id else { return }
            if independent {
                let known = Set(localPosts.map(\.id))
                localPosts += page.filter { !known.contains($0.id) }
            } else { store.appendHistory(page, after: last.id, in: channel.id) }
            reachedHistoryEnd = page.count < MattermostClient.pageSize || posts.last?.id == last.id
            await store.resolveAuthors(page)
        } catch { if !Task.isCancelled { presentationError = error.localizedDescription } }
    }

    private func navigateToPost(_ id: String) async {
        reachedHistoryEnd = false
        if posts.contains(where: { $0.id == id }) { selectedAnchor = id; return }
        if !independent { store.jump(channelID: channel.id, postID: id); return }
        independentAnchor = id
        await refreshIndependent()
        selectedAnchor = id
    }
    private func refreshIndependent() async {
        guard let client = store.client else { return }
        let request = independentAnchor == nil ? store.latestPageRequest(in: channel.id, using: client) : nil
        if localPosts.isEmpty {
            let cached = await store.loadCachedTimeline(in: channel.id)
            opening.record(cached.isEmpty ? "disk miss" : "disk ready")
            guard !Task.isCancelled, store.client === client else { return }
            localPosts = localPosts.isEmpty ? cached : store.merged(cached, localPosts)
            let hasOlder = store.cachedHasOlder(in: channel.id)
            localCanPage = hasOlder ?? false
            loading = localPosts.isEmpty && hasOlder != false
        }
        defer { if !Task.isCancelled { loading = false } }
        do {
            if let anchor = independentAnchor {
                let page = try await client.context(around: anchor, in: channel.id)
                try Task.checkCancellation()
                guard independentAnchor == anchor else { return }
                // Keep pages loaded on either side when an event refreshes this historical window.
                if localPosts.contains(where: { $0.id == anchor }), let first = page.first, let last = page.last {
                    let outside = localPosts.filter { ($0.createdAt, $0.id) < (first.createdAt, first.id) ||
                        ($0.createdAt, $0.id) > (last.createdAt, last.id) }
                    localPosts = store.merged(outside, page)
                } else { localPosts = page; localCanPage = true }
            } else {
                let boundary = store.timelineBoundary(for: localPosts, in: channel.id)
                guard let request else { return }
                let page = try await request.value
                opening.record("latest page ready")
                try Task.checkCancellation()
                guard independentAnchor == nil else { return }
                localPosts = store.reconcile(page, with: localPosts, boundary: boundary)
                loadedIndependentTimeline = true
                if !page.hasOlder || !boundary.overlaps(page) { localCanPage = page.hasOlder }
            }
            await store.resolveAuthors(localPosts)
        } catch { if !Task.isCancelled { presentationError = error.localizedDescription } }
    }
    private func olderIndependent() async {
        guard let first = localPosts.first, let client = store.client, !loading else { return }
        loading = true; defer { loading = false }
        do {
            let page = try await client.postPage(in: channel.id, before: first.id)
            try Task.checkCancellation()
            guard store.client === client, store.channels.contains(where: { $0.id == channel.id }) else { return }
            if independentAnchor == nil { store.retainOlderPage(page, before: first) }
            let present = Set(localPosts.map(\.id))
            localPosts = page.posts.filter { !present.contains($0.id) } + localPosts
            localCanPage = page.hasOlder
            await store.resolveAuthors(page.posts)
        } catch { presentationError = error.localizedDescription }
    }
    private func submit() async {
        guard active, !sending else { return }
        sending = true
        defer { sending = false }
        positioned = true
        selectedAnchor = nil
        showNew = false
        if viewingHistory {
            // Leave historical context as soon as we enqueue. A slow or failed delivery stays visible.
            reachedHistoryEnd = false
            if independent {
                independentAnchor = nil
                localPosts = []
                localCanPage = false
                loadedIndependentTimeline = false
                revision += 1
            } else {
                store.select(channel.id)
                Task { await store.reloadPosts() }
            }
        }
        let selection = store.selectionVersion
        func accepted(_ submission: ChatStore.Submission) {
            guard active, independent || selection == store.selectionVersion else { return }
            showNew = false
            scrollPosition.reveal(submission)
        }
        if independent {
            do {
                _ = try await store.post(text: store.draftText(in: draftKey), channelID: channel.id,
                                         stagingKey: draftKey, accepted: accepted)
            } catch is BroadcastCancelled { return }
            catch { presentationError = error.localizedDescription }
        } else {
            await store.send(accepted: accepted)
        }
    }
    private func refreshPins() async {
        pinsError = nil
        do {
            let fetched = try await store.client?.pinnedMessages(channelID: channel.id) ?? []
            try Task.checkCancellation()
            pins = fetched
            await store.resolveAuthors(fetched)
        } catch { if !Task.isCancelled { pinsError = error.localizedDescription } }
    }
}

/// A local SQLite page usually arrives before loading feedback would be useful.
private struct TranscriptLoadingView: View {
    @State private var showProgress = false

    var body: some View {
        Color.clear.overlay {
            if showProgress { ProgressView("Loading messages…") }
        }.task {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            showProgress = true
        }
    }
}

private struct ConversationHeading: View {
    @Environment(\.embeddedConversation) private var embedded
    let store: ChatStore
    let channel: MMChannel
    let title: String
    let subtitle: String

    var body: some View {
        let partner = store.user.flatMap { channel.directPartnerID(for: $0.id) }
        let person = partner.flatMap { store.users[$0] ?? store.inbox.authors[$0] }
        let heading = title + (person?.customStatus.map { " " + $0.symbol } ?? "")
        if !embedded {
            let status = presence
            Color.clear.navigationTitle(heading)
                .navigationSubtitle(partner == nil ? subtitle : "")
                // The native window subtitle discards foreground styles.
                .toolbar(removing: partner == nil ? nil : .title)
                .toolbar {
                    if let partner {
                        ToolbarItem(placement: .navigation) {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: 5) {
                                    Text(verbatim: title).font(.headline).authorHover(partner)
                                    CustomStatusBadge(person: person)
                                }
                                HStack(spacing: 4) {
                                    if let status {
                                        Circle().fill(status.color).frame(width: 9, height: 9)
                                            .accessibilityHidden(true)
                                    }
                                    Text(verbatim: (status.map { $0.label + " · " } ?? "") + subtitle)
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            .lineLimit(1)
                            .padding(.leading, 10)
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
                }
        }
    }

    private var presence: MMPresence? {
        guard let me = store.user, let partner = channel.directPartnerID(for: me.id),
              let client = store.client, !store.isOffline else { return nil }
        return store.presence.entry(for: partner, using: client).status
    }
}
