import Accessibility
import MFlowCore
import SwiftUI

enum JumpRoute: Codable, Hashable {
    case inbox, threads, files, drafts, saved
    case channel(String)
    case message(channelID: String, postID: String)
    case thread(channelID: String, rootID: String, replyID: String? = nil)
    case file(channelID: String, postID: String, fileID: String)

    static func thread(containing post: MMPost) -> Self {
        .thread(channelID: post.channelID, rootID: post.rootID.isEmpty ? post.id : post.rootID)
    }
}

enum OpenLocation { case current, window, beside }

struct WorkspacePlace: Equatable {
    var route: JumpRoute
    var filesChannelID: String?
    var inspectedThread: String?
}

struct NavigationHistory {
    private var places: [WorkspacePlace] = []
    private var index = -1
    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index + 1 < places.count }

    mutating func visit(_ place: WorkspacePlace) {
        guard index < 0 || places[index] != place else { return }
        places.removeSubrange((index + 1)..<places.count)
        places.append(place)
        index += 1
    }

    mutating func back() -> WorkspacePlace? {
        guard canGoBack else { return nil }
        index -= 1
        return places[index]
    }

    mutating func forward() -> WorkspacePlace? {
        guard canGoForward else { return nil }
        index += 1
        return places[index]
    }
}

private struct HistoryToolbar: ViewModifier {
    let place: WorkspacePlace
    let restore: (WorkspacePlace) -> Void
    @State private var history = NavigationHistory()

    func body(content: Content) -> some View {
        content.onChange(of: place, initial: true) { _, place in history.visit(place) }
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button("Back", systemImage: "chevron.backward") {
                        if let previous = history.back() { restore(previous) }
                    }
                    .keyboardShortcut("[").disabled(!history.canGoBack).help("Go back (⌘[)")
                    Button("Forward", systemImage: "chevron.forward") {
                        if let next = history.forward() { restore(next) }
                    }
                    .keyboardShortcut("]").disabled(!history.canGoForward).help("Go forward (⌘])")
                }
            }
    }
}

/// Keep AppKit's native sidebar selection and keyboard navigation. The row draws
/// its own selection so focusing the composer doesn't recolor the active route.
private struct SidebarSelectionAppearance: NSViewRepresentable {
    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var ancestor = superview
            while let view = ancestor {
                if let table = view as? NSTableView {
                    if table.selectionHighlightStyle != .none {
                        table.selectionHighlightStyle = .none
                    }
                    return
                }
                ancestor = view.superview
            }
        }
    }
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ nsView: Anchor, context: Context) {}
}

extension WorkspaceDestination {
    var windowRoute: JumpRoute {
        switch self {
        case .inbox: .inbox
        case .threads: .threads
        case .files: .files
        case .drafts: .drafts
        case .saved: .saved
        case .channel(let id): .channel(id)
        }
    }
}

private extension View {
    func sidebarRoute(_ route: WorkspaceDestination, current: WorkspaceDestination?) -> some View {
        padding(.horizontal, 7).padding(.vertical, 4)
            .foregroundStyle(Color(nsColor: .labelColor))
            .background(route == current ? Color.accentColor.opacity(0.17) : .clear,
                        in: RoundedRectangle(cornerRadius: 7))
            .padding(.top, route == .inbox ? 6 : 0)
            .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
            .tag(route)
    }
}

extension View {
    func navigationHistory(at place: WorkspacePlace, restore: @escaping (WorkspacePlace) -> Void) -> some View {
        modifier(HistoryToolbar(place: place, restore: restore))
    }
}

struct OpenConversationWindowButton: View {
    let route: JumpRoute
    var afterOpen: (() -> Void)? = nil
    @Environment(\.openWindow) private var openWindow

    private var title: LocalizedStringKey {
        if case .thread = route { return "Open Thread in New Window" }
        return "Open in New Window"
    }

    var body: some View {
        Button(title, systemImage: "macwindow.badge.plus") {
            openWindow(id: "conversation", value: route)
            afterOpen?()
        }
        .help(Text(title))
    }
}

struct MarkMessageUnreadButton: View {
    let store: ChatStore
    let channel: MMChannel
    var post: MMPost?

    var body: some View {
        Button(post == nil ? "Mark Conversation as Unread" : "Mark Unread from Here", systemImage: "envelope.badge") {
            Task {
                do { try await store.inbox.markUnread(in: channel, from: post) }
                catch { if !(error is CancellationError) { store.showError(error) } }
            }
        }.disabled(store.isOffline || (post != nil && post?.id == post?.pendingPostID))
    }
}

struct MarkConversationReadButton: View {
    let store: ChatStore
    let channel: MMChannel
    var thread: MMFollowedThread?

    var body: some View {
        Button(thread == nil ? "Mark Conversation as Read" : "Mark Thread as Read", systemImage: "envelope.open") {
            Task {
                let result = await store.inbox.markRead(channel: channel, rootID: thread?.id,
                                                        through: thread?.lastReplyAt ?? channel.lastPostAt)
                if case .failure(let error) = result, !(error is CancellationError) { store.showError(error) }
            }
        }.disabled(store.isOffline)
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

/// A native split view adds a separate hosting/layout pass even with one child.
/// Keep the primary view in the same position when the user opens or closes Beside.
struct WorkspacePanes<Primary: View>: View {
    let store: ChatStore
    @Binding var beside: JumpRoute?
    var mainWindow = false
    @ViewBuilder let primary: () -> Primary

    @State private var available: CGFloat = 0
    @State private var preferred: CGFloat?
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        let minimum: CGFloat = mainWindow ? 310 : 270
        HStack(spacing: 0) {
            primary().frame(minWidth: minimum, maxWidth: .infinity, maxHeight: .infinity)
            if let beside {
                let lower: CGFloat = mainWindow ? 300 : 270
                let upper = max(lower, available - minimum - 1)
                let width = min(preferred ?? (mainWindow ? 410 : 380), upper)
                divider(width: width, limits: lower...upper)
                VStack(spacing: 0) {
                    HStack {
                        if mainWindow { Label("Beside", systemImage: "rectangle.split.2x1") }
                        else { Text("Beside") }
                        Spacer()
                        Button("Close pane", systemImage: "xmark") { self.beside = nil }.labelStyle(.iconOnly)
                    }.foregroundStyle(.secondary).padding(mainWindow ? 10 : 8)
                    Divider()
                    WorkspaceSecondaryView(store: store, route: beside, embedded: true).id(beside)
                }
                .frame(minWidth: lower, idealWidth: width, maxWidth: width)
                .layoutPriority(1)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
    }

    private func divider(width: CGFloat, limits: ClosedRange<CGFloat>) -> some View {
        let sign: CGFloat = direction == .leftToRight ? -1 : 1
        return PaneResizeHandle { delta in
            preferred = min(limits.upperBound, max(limits.lowerBound, width + sign * delta))
        }
        .frame(maxHeight: .infinity)
        .frame(width: 9)
        .overlay { Color(nsColor: .separatorColor).frame(width: 1).allowsHitTesting(false) }
        .padding(.horizontal, -4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Beside pane width")
        .accessibilityValue("\(Int(width)) points")
        .accessibilityAdjustableAction { action in
            preferred = min(limits.upperBound, max(limits.lowerBound, width + (action == .increment ? 20 : -20)))
        }
        .zIndex(1)
    }
}

/// Track the drag in window coordinates so moving the divider beneath the pointer
/// does not change the starting point or hand the drag to a neighboring scroll view.
private struct PaneResizeHandle: NSViewRepresentable {
    let resize: (CGFloat) -> Void

    final class Handle: NSView {
        var resize: ((CGFloat) -> Void)?
        private var drag: ((CGFloat) -> Void)?

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func mouseDown(with event: NSEvent) {
            let origin = event.locationInWindow.x
            drag = { [resize] x in resize?(x - origin) }
        }

        override func mouseDragged(with event: NSEvent) { drag?(event.locationInWindow.x) }
        override func mouseUp(with event: NSEvent) { drag = nil }
    }

    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) { view.resize = resize }
}

struct ConversationView: View {
    #if MFLOW_TRANSCRIPT_BENCHMARK
    var benchmarkChannel: (@MainActor (String) -> AnyView)?
    var benchmarkNativeToolbar = false
    var benchmarkSingleScreen = false
    #endif
    let store: ChatStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.attachmentWindow) private var attachmentWindow
    @State private var palette = false
    @State private var editingStatus = false
    @State private var composing = false
    @State private var creatingChannel = false
    @State private var signOut = SignOutPrompt()
    @State private var beside: JumpRoute?
    private let initialFileID: String?
    @State private var scopedFiles: String?
    @State private var inspectedThread: String?
    @State private var fileToPreview: PendingRoute?
    @Binding private var requestedRoute: PendingRoute?
    @State private var forwarding: ForwardFile?
    @AppStorage("sidebarTeam") private var teamID = ""
    @State private var switching = false
    @State private var showAllDirect = false
    @State private var showQuiet = false
    @State private var sidebarCache = SidebarRowsCache()

    init(store: ChatStore, threadID: String? = nil, fileID: String? = nil, requestedRoute: Binding<PendingRoute?> = .constant(nil)) {
        self.store = store
        self.initialFileID = fileID
        _inspectedThread = State(initialValue: threadID)
        _requestedRoute = requestedRoute
    }

    private var splitView: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 250, max: 320)

        } detail: {
            VStack(spacing: 0) {
                if let message = store.errorMessage {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(verbatim: message).textSelection(.enabled)
                        Spacer()
                        if let scope = store.retryTeamRead {
                            Button("Retry") { store.requestRead(scope) }
                                .disabled(store.isOffline || store.markingTeamRead)
                        }
                        Button("Dismiss", systemImage: "xmark", action: store.dismissError).labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless).padding(10).background(.orange.opacity(0.10))
                }
                WorkspacePanes(store: store, beside: $beside, mainWindow: true) { destination }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .messageReferenceNavigation(store: store) { open($0, .current) }
    }

    private var workspace: some View {
        splitView
        .modifier(ConversationToolbar(store: store, route: currentPlace.route, thread: $inspectedThread,
                                      sidebarTeam: store.workspaceTeams.first { $0.id == teamID }?.id,
                                      offersNewWindow: true, showFiles: { id in scopedFiles = id; store.navigate(.files) },
                                      open: { open($0, .current) }))
        .navigationHistory(at: currentPlace) { place in
            open(place.route, .current)
            scopedFiles = place.filesChannelID
            inspectedThread = place.inspectedThread
        }
    }

    @ViewBuilder private var content: some View {
        #if MFLOW_TRANSCRIPT_BENCHMARK
        if benchmarkNativeToolbar { splitView }
        else { workspace }
        #else
        workspace
        #endif
    }

    var body: some View {
        content
        .resetAttachmentFocus(onChangeOf: store.navigation)
        .disabled(palette)
        .overlay {
            if palette {
                JumpOverlay(store: store, close: { palette = false }, open: open)
            }
        }
        .signOutConfirmation(store: store, prompt: $signOut)
        .sheet(isPresented: $creatingChannel) {
            NewChannel(store: store, currentTeam: teamID) { channel in
                if !teamID.isEmpty { teamID = channel.teamID }
                open(.channel(channel.id), .current)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mflowNewChannel)) { _ in creatingChannel = true }
        .sheet(isPresented: $composing) { NewDirectMessage(store: store) { id in open(.channel(id), .current) } }
        .sheet(item: Binding(get: { store.teamReadRequest }, set: { store.teamReadRequest = $0 })) { scope in
            ReadConfirmation(store: store, scope: scope)
        }
        .sheet(item: $forwarding) { file in ForwardAttachment(store: store, file: file.lease.url) }
        .onReceive(NotificationCenter.default.publisher(for: .mflowShowJumpPalette)) { _ in palette.toggle() }
        .onReceive(NotificationCenter.default.publisher(for: .mflowCompose)) { _ in composing = true }
        .onReceive(NotificationCenter.default.publisher(for: .mflowSignOut)) { _ in requestSignOut() }
        .background {
            Group {
                Button("Jump to", action: { palette.toggle() }).keyboardShortcut("k")
                Button("Inbox") { open(.inbox, .current) }.keyboardShortcut("1")
                Button("Refresh") { Task { await store.refresh() } }.keyboardShortcut("r")
                Button("Switch Team") { switching.toggle() }.keyboardShortcut("t", modifiers: [.command, .shift])
                Button("All Teams") { teamID = "" }.keyboardShortcut("0")
            }.frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
        .onChange(of: requestedRoute, initial: true) { consumeRequestedRoute() }
        .onChange(of: store.channels) { consumeRequestedRoute() }
        .onChange(of: store.navigation) { _, new in
            if new != .files { scopedFiles = nil }
            if case .channel = new {} else { inspectedThread = nil }
        }
    }

    private var selectedSidebarDestination: WorkspaceDestination? {
        store.navigation == .files && scopedFiles != nil ? nil : store.navigation
    }

    private var sidebar: some View {
        let teams = store.workspaceTeams
        let currentTeam = teams.first { $0.id == teamID }
        let rows = sidebarCache.rows(channels: store.channels, favorites: store.visibleFavorites,
                                     team: currentTeam?.id, preferences: layout)
        let groups = layout.groups.filter { !rows[$0].isEmpty }
        return List(selection: Binding<WorkspaceDestination?>(
            get: { selectedSidebarDestination },
            set: { value in
                guard let value, value != selectedSidebarDestination else { return }
                scopedFiles = nil
                inspectedThread = nil
                store.navigate(value)
            }
        )) {
            Section {
                shortcut("Inbox", "tray", .inbox, store.inbox.totalUnread)
                    .background { SidebarSelectionAppearance().frame(width: 0, height: 0) }
                shortcut("Threads", "bubble.left.and.bubble.right", .threads,
                         store.inbox.count(for: .thread))
                shortcut("Files", "doc.on.doc", .files)
                shortcut("Saved", "bookmark", .saved)
                    .help("Show saved messages from all teams (⌘4)")
                shortcut("Drafts", "square.and.pencil", .drafts)
                    .help("Show drafts from all teams (⌘5)")
            }
            if store.inbox.favoritesIncomplete {
                Button("Refresh Favorites", systemImage: "exclamationmark.triangle") {
                    Task { await store.refresh() }
                }.help("Some teams’ favorites couldn’t be refreshed. Retry now.")
            }
            ForEach(groups, id: \.self) { group in
                sidebarGroup(group, channels: rows[group], team: currentTeam)
            }.onMove { offsets, destination in
                var updated = groups
                updated.move(fromOffsets: offsets, toOffset: destination)
                layout.groups = updated + layout.groups.filter { !groups.contains($0) }
            }
        }.listStyle(.sidebar)
        .contextMenu(forSelectionType: WorkspaceDestination.self) { _ in
            // Individual rows supply their own menus.
        } primaryAction: { selection in
            if let row = selection.first { open(row.windowRoute, .window) }
        }
        .contentMargins(.top, 8, for: .scrollContent)
        .scrollEdgeEffectStyle(.hard, for: .top)
        .safeAreaBar(edge: .top, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    teamButton(currentTeam)
                    Button("New channel", systemImage: "plus") { creatingChannel = true }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("New channel")
                    Button("New direct message", systemImage: "square.and.pencil") { composing = true }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).keyboardShortcut("n", modifiers: [.command, .shift])
                        .help("New direct message")
                }.padding(.leading, 8).padding(.trailing, 14).padding(.top, 8)
                Button { palette = true } label: {
                    HStack { Image(systemName: "magnifyingglass"); Text("Jump to…"); Spacer(); Text("⌘K").font(.caption) }
                        .foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 7)
                        .glassEffect(.regular, in: Capsule())
                }.buttonStyle(.plain).padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 4)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let release = UpdateCheck.shared.available {
                Button { UpdateCheck.shared.check() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.up.circle.fill")
                        Text("Update Available").fontWeight(.medium)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right").font(.caption)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.tint).background(.bar)
                .disabled(!UpdateCheck.shared.canCheck)
                .help("Update to MFlow \(release)")
                .accessibilityLabel("Update to MFlow \(release)")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let user = store.user {
                HStack(spacing: 9) {
                    AccountStatusButton(store: store, user: store.users[user.id] ?? user, editing: $editingStatus).id(user.id)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 4) {
                            Text(verbatim: user.displayName).fontWeight(.medium).authorLink(user.id).lineLimit(1)
                            TimelineView(.everyMinute) { _ in
                                CustomStatusBadge(person: store.users[user.id] ?? user)
                            }
                        }
                        Text(store.teamReadStatus ?? connectionDescription).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            .task(id: store.teamReadStatus) {
                                guard let status = store.teamReadStatus else { return }
                                AccessibilityNotification.Announcement(status).post()
                                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                                if !store.markingTeamRead, store.teamReadStatus == status { store.teamReadStatus = nil }
                            }
                    }
                    Spacer(minLength: 0)
                    SettingsLink { Image(systemName: "gearshape") }
                        .buttonStyle(.borderless).accessibilityLabel("Settings").help("Settings")
                }
                .padding(.horizontal, 14).padding(.vertical, 9).background(.bar)
                .contextMenu {
                    Button("Set Status…") { editingStatus = true }
                        .disabled(store.isOffline || store.client == nil)
                    Button("Sign Out…", action: requestSignOut)
                }
            }
        }
    }

    private func requestSignOut() {
        signOut.request(in: store)
    }

    private func teamButton(_ current: WorkspaceTeam?) -> some View {
        let newsElsewhere = current != nil && store.activityByTeam.contains { $0.key != current?.id && $0.value.hasNews }
        return Button { switching = true } label: {
            HStack(spacing: 8) {
                if let current { TeamIcon(team: current, size: 24) }
                else {
                    Image(systemName: "square.grid.2x2").font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 24).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                }
                Text(verbatim: current?.name ?? String(localized: "All Teams")).font(.headline).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if newsElsewhere {
                    Circle().fill(Color.accentColor).frame(width: 7, height: 7).accessibilityLabel("Other teams have news")
                }
            }
            .padding(.horizontal, 7).padding(.vertical, 6)
            .background(switching ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Switch team").accessibilityValue(current?.name ?? "All Teams")
        .help("Switch team (⇧⌘T)")
        .popover(isPresented: $switching, arrowEdge: .bottom) {
            TeamSwitcher(store: store, selection: $teamID) { switching = false }
        }
    }

    private var connectionDescription: String {
        if store.queuedCount > 0 { return "\(store.isOffline ? "Offline" : "Syncing") · \(store.queuedCount) queued" }
        return store.isConnected ? "Live" : (store.isOffline ? "Offline" : "Connecting…")
    }
    /// The most recent conversations, plus any that are unread or open.
    private var layout: SidebarPreferences {
        get { store.inbox.settings.sidebar ?? SidebarPreferences() }
        nonmutating set { store.inbox.settings.sidebar = newValue }
    }

    private func sidebarGroup(_ group: SidebarGroup, channels: [MMChannel], team: WorkspaceTeam?) -> some View {
        let teams = team == nil ? Dictionary(uniqueKeysWithValues: store.workspaceTeams.map { ($0.id, $0) }) : [:]
        let quiet = group == .channels ? Set(channels.filter(isQuiet).map(\.id)) : []
        let visible = group == .direct ? visibleDirect(channels) : channels.filter { showQuiet || !quiet.contains($0.id) }
        return Section {
            ForEach(visible) { channel in
                channelRow(channel, subdued: group == .channels, teamBadge: teams[channel.teamID], team: team?.id)
            }.onMove { offsets, destination in
                let all = SidebarRows(channels: store.channels, favorites: store.visibleFavorites, team: nil, preferences: layout)
                layout.move(group, visible: visible.map(\.id), all: all[group].map(\.id), from: offsets, to: destination)
            }
            if group == .direct && (visible.count < channels.count || showAllDirect) {
                disclosure(showAllDirect ? "Show fewer" : "\(channels.count - visible.count) more", open: showAllDirect) { showAllDirect.toggle() }
            }
            if !quiet.isEmpty {
                // Inflection leaves "caught-up channel" singular, so only the noun is inflected.
                disclosure(showQuiet ? "Hide caught-up channels" : "^[\(quiet.count) channel](inflect: true) caught up", open: showQuiet) { showQuiet.toggle() }
            }
        } header: {
            HStack {
                Text(group.rawValue)
                Spacer()
                Menu {
                    Picker("Sort by", selection: Binding(get: { layout.sort(for: group) }, set: { layout.sorting[group] = $0 })) {
                        ForEach(SidebarSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if let index = layout.groups.firstIndex(of: group) {
                        Button("Move Section Up") { layout.groups.swapAt(index, index - 1) }.disabled(index == 0)
                        Button("Move Section Down") { layout.groups.swapAt(index, index + 1) }.disabled(index + 1 == layout.groups.count)
                    }
                    if group == .channels {
                        Divider()
                        Button("Mark All as Read…", systemImage: "envelope.open") {
                            store.requestRead(WorkspaceReadScope(channels: channels, team: team))
                        }.disabled(store.isOffline || store.markingTeamRead)
                    }
                } label: { Label("\(group.rawValue) actions", systemImage: "ellipsis") }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("\(group.rawValue) actions")
            }
        }
    }

    private func visibleDirect(_ direct: [MMChannel]) -> [MMChannel] {
        if showAllDirect { return direct }
        return direct.enumerated().filter { index, channel in
            index < 6 || store.navigation == .channel(channel.id) || SidebarChannelActivity(channel: channel, inbox: store.inbox).hasActivity
        }.map(\.element)
    }
    /// Channels with nothing new, folded away unless one of them is open.
    private func isQuiet(_ channel: MMChannel) -> Bool {
        store.navigation != .channel(channel.id) && !SidebarChannelActivity(channel: channel, inbox: store.inbox).hasActivity
    }
    private func disclosure(_ title: LocalizedStringKey, open: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: open ? "chevron.up" : "chevron.right").font(.caption2.weight(.semibold)).frame(width: 17)
                Text(title)
                Spacer(minLength: 0)
            }.foregroundStyle(.secondary).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    private func shortcut(_ title: String, _ symbol: String, _ route: WorkspaceDestination, _ count: Int = 0) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            if count > 0 {
                switch route {
                case .threads: UnreadBadge(.reply, count: count)
                case .inbox: UnreadBadge(.message, count: count)
                default: Text(count.formatted()).monospacedDigit().font(.caption.weight(.semibold))
                }
            }
        }.sidebarRoute(route, current: selectedSidebarDestination)
    }
    private func channelRow(_ channel: MMChannel, subdued: Bool, teamBadge: WorkspaceTeam?, team: String?) -> some View {
        let muted = !channel.isDM && store.inbox.sidebarLevel(for: channel) == .muted
        let activity = SidebarChannelActivity(channel: channel, inbox: store.inbox)
        let reason = activity.description
        let partner = store.user.flatMap { channel.directPartnerID(for: $0.id) }
        return HStack(spacing: 7) {
            if channel.isDM {
                WorkspaceAvatar(name: channel.workspaceTitle, id: channel.id, size: 17, user: partner)
                    .overlay(alignment: .bottomTrailing) {
                        if let partner { PresenceDot(store: store, userID: partner).offset(x: 1, y: 1) }
                    }
            }
            else { Image(systemName: channel.type == "P" ? "lock" : "number").foregroundStyle(.secondary).frame(width: 17) }
            Text(verbatim: channel.workspaceTitle).lineLimit(1).authorHover(partner).fontWeight(activity.emphasized ? .semibold : .regular)
            if let partner {
                CustomStatusBadge(person: store.users[partner] ?? store.inbox.authors[partner])
            }
            Spacer(minLength: 0)
            ChannelUnreadButton(store: store, channel: channel, reason: reason, open: { open($0, .current) }) {
                HStack(spacing: 4) {
                    if let kind = activity.countBadge {
                        UnreadBadge(kind, count: activity.messages, subdued: subdued)
                    }
                    if activity.showsMentionBadge {
                        UnreadBadge(.mention, count: activity.mentions)
                    }
                }.fixedSize()
                    .frame(minWidth: activity.hasActivity ? 20 : 0, minHeight: activity.hasActivity ? 18 : 0)
                    .contentShape(Rectangle())
            }
            .frame(width: activity.hasActivity ? nil : 0)
            .accessibilityHidden(!activity.hasActivity)
            if let teamBadge { TeamIcon(team: teamBadge, size: 19).help(Text(verbatim: teamBadge.name)) }
        }.opacity(muted ? 0.50 : 1)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: channel.workspaceTitle))
            .accessibilityValue(reason ?? Text(verbatim: ""))
            .conversationHelp(reason ?? Text(verbatim: channel.workspaceTitle), partner: partner)
            .sidebarRoute(.channel(channel.id), current: store.navigation)
            .accessibilityHint(Text(verbatim: teamBadge?.name ?? ""))
            .contextMenu {
                FavoriteControl(store: store, channel: channel, team: team)
                if !channel.isDM { InboxRulePicker(store: store.inbox, channel: channel) }
                ExpandThreadsToggle(inbox: store.inbox, channelID: channel.id)
                Divider()
                MarkMessageUnreadButton(store: store, channel: channel)
                if store.inbox.unread(in: channel) > 0 {
                    MarkConversationReadButton(store: store, channel: channel)
                }
                Divider()
                OpenConversationWindowButton(route: .channel(channel.id))
            }
    }

    @ViewBuilder private var destination: some View {
        switch store.navigation {
        case .inbox:
            InboxView(store: store, open: { open($0, .current) })
        case .threads:
            InboxThreadsView(store: store, openThread: openThread)
        case .files:
            AttachmentLibrary(store: store.attachments, channels: store.channels, users: store.users, resolveUsers: store.resolveUsers,
                              channelID: scopedFiles, initialFileID: initialFileID,
                              backToChannel: scopedFiles.map { id in { open(.channel(id), .current) } },
                              jump: { open(.message(channelID: $0, postID: $1), .current) },
                              forward: { forwarding = ForwardFile(lease: $0) })
                .id(scopedFiles)
        case .drafts:
            DraftsShelf(store: store) { open($0, .current) }
        case .saved:
            SavedShelf(store: store) { open(.message(channelID: $0.channelID, postID: $0.id), .current) }
        #if MFLOW_TRANSCRIPT_BENCHMARK
        case let .channel(id) where benchmarkChannel != nil:
            benchmarkChannel?(id)
        case let .channel(id) where benchmarkSingleScreen:
            if let channel = store.channel(withID: id) {
                ChannelScreen(store: store, channel: channel, independent: false, targetPostID: store.jumpPostID,
                              inspectedThread: $inspectedThread).id(id)
            }
        #endif
        case let .channel(id):
            if let channel = store.channel(withID: id) {
                RecentChannelScreens(store: store, selected: channel, inspectedThread: $inspectedThread)
                    .id(store.client.map(ObjectIdentifier.init))
                    .id(store.user?.id)
                    .task(id: fileToPreview?.id) {
                        guard let request = fileToPreview, case let .file(channelID, _, fileID) = request.route,
                              channelID == channel.id else { return }
                        fileToPreview = nil
                        store.previewFile(fileID, channelID: channelID, in: attachmentWindow)
                    }
            } else { ContentUnavailableView("Conversation unavailable", systemImage: "bubble.left") }
        }
    }

    private func consumeRequestedRoute() {
        guard let request = requestedRoute, !store.channels.isEmpty else { return }
        requestedRoute = nil
        open(request.route, .current)
    }

    private func openThread(_ post: MMPost) { open(.thread(containing: post), .current) }

    private var currentPlace: WorkspacePlace {
        switch store.navigation {
        case .inbox, .threads, .drafts, .saved: WorkspacePlace(route: store.navigation.windowRoute)
        case .files: WorkspacePlace(route: .files, filesChannelID: scopedFiles)
        case let .channel(id):
            WorkspacePlace(route: store.jumpPostID.map { .message(channelID: id, postID: $0) } ?? .channel(id),
                           inspectedThread: inspectedThread)
        }
    }

    private func open(_ route: JumpRoute, _ location: OpenLocation) {
        palette = false
        switch location {
        case .window: openWindow(id: "conversation", value: route); return
        case .beside: beside = route; return
        case .current: break
        }
        inspectedThread = nil
        fileToPreview = nil
        switch route {
        case .inbox: store.navigate(.inbox)
        case .threads: store.navigate(.threads)
        case .files: scopedFiles = nil; store.navigate(.files)
        case .drafts: store.navigate(.drafts)
        case .saved: store.navigate(.saved)
        case let .channel(id): store.navigate(.channel(id))
        case let .message(channelID, postID): store.jump(channelID: channelID, postID: postID)
        case let .thread(channelID, rootID, replyID):
            guard store.channels.contains(where: { $0.id == channelID }) else { return }
            inspectedThread = rootID
            store.jump(channelID: channelID, postID: replyID ?? rootID)
        case let .file(channelID, postID, _):
            guard store.channels.contains(where: { $0.id == channelID }) else { return }
            fileToPreview = PendingRoute(route: route)
            store.jump(channelID: channelID, postID: postID)
        }
    }
}

private struct ReadConfirmation: View {
    let store: ChatStore
    let scope: WorkspaceReadScope
    @Environment(\.dismiss) private var dismiss
    @State private var preview: (plans: [MMTeamReadPlan], client: MattermostClient)?
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mark \(scope.name) as read?").font(.headline)
            if let preview {
                let channelCount = preview.plans.reduce(0) { $0 + $1.channelCount }
                let threadCount = preview.plans.reduce(0) { $0 + $1.threadCount }
                if channelCount == 0 && threadCount == 0 { Text("You’re already caught up.") }
                else {
                    Text("^[\(channelCount) unread channel](inflect: true) and ^[\(threadCount) unread followed thread](inflect: true).")
                    Text(scope.channelIDs == nil
                         ? "This marks the whole team as read on your devices, including muted channels and items you kept unread. Direct and group messages keep their own read state."
                         : "This applies to the Channels section and followed threads in those channels, including quiet and muted channels.")
                        .foregroundStyle(.secondary)
                }
            } else if let failure {
                Text(verbatim: failure).textSelection(.enabled)
                Button("Retry") { self.failure = nil; attempt += 1 }
            } else { ProgressView("Checking unread activity…").controlSize(.small) }
            HStack {
                Spacer()
                Button(preview?.plans.allSatisfy(\.isEmpty) == true ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if let preview, !preview.plans.allSatisfy(\.isEmpty) {
                    Button("Mark as Read") {
                        dismiss()
                        Task { await store.markRead(preview.plans, scope: scope, using: preview.client) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.isOffline || store.client !== preview.client)
                }
            }
        }
        .padding(20).frame(width: 400)
        .task(id: attempt) {
            guard let client = store.client, let user = store.user else { dismiss(); return }
            do {
                var plans: [MMTeamReadPlan] = []
                for teamID in scope.teamIDs.sorted() {
                    try Task.checkCancellation()
                    plans.append(try await client.prepareTeamRead(teamID, userID: user.id, channelIDs: scope.channelIDs))
                }
                guard !Task.isCancelled, store.client === client else { return }
                preview = (plans, client)
            } catch {
                if !Task.isCancelled, store.client === client { failure = error.localizedDescription }
            }
        }
    }
}

@MainActor extension ChatStore {
    func previewFile(_ fileID: String, channelID: String, in window: AttachmentWindowState?) {
        Task {
            guard let client else { return }
            do {
                let file: MMFile
                if let record = try await attachments.libraryRecord(fileID) { file = record.file }
                else { file = try await client.fileInfo(fileID) }
                guard self.client === client else { return }
                var context = cachedPosts(in: channelID).flatMap(\.files)
                if !context.contains(where: { $0.id == fileID }) { context.append(file) }
                attachments.quickLook(file, among: context, in: window)
            } catch { if self.client === client { showError(error) } }
        }
    }
}

extension MMChannel {
    var isDM: Bool { type == "D" || type == "G" }
    var workspaceTitle: String { displayName.isEmpty ? name : displayName }
    var channelSymbol: String { isDM ? "person.2" : (type == "P" ? "lock" : "number") }
}

extension MMPresence {
    var label: String {
        switch self {
        case .online: "Online"
        case .away: "Away"
        case .dnd: "Do not disturb"
        case .offline: "Offline"
        }
    }

    var color: Color {
        switch self {
        case .online: Color(red: 0.10, green: 0.70, blue: 0.34)
        case .away: Color(red: 0.98, green: 0.65, blue: 0.06)
        case .dnd: Color(red: 0.95, green: 0.23, blue: 0.22)
        case .offline: Color(white: 0.56)
        }
    }
}

struct PresenceDot: View {
    @Environment(\.colorScheme) private var scheme
    let store: ChatStore
    let userID: String

    var body: some View {
        if let client = store.client, !store.isOffline,
           let status = store.presence.entry(for: userID, using: client).status {
            Circle().fill(status.color).frame(width: 9, height: 9)
                .overlay(Circle().strokeBorder(scheme == .dark ? Color(white: 0.17) : .white, lineWidth: 1))
                .help(status.label).accessibilityLabel(status.label)
        }
    }
}
