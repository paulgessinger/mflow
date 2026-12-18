import CoreSpotlight
import MFlowCore
import SwiftUI

@main
struct MFlowApp: App {
    @State private var store = ChatStore(disk: WorkspaceDisk())

    var body: some Scene {
        WindowGroup {
            Group {
                if store.user == nil { SignInView(store: store) }
                else { ChannelList(store: store) }
            }
            .environment(store.avatars)
            .environment(store.emoji)
            .alert("Attachment", isPresented: Binding(get: { store.attachments.message != nil },
                                                      set: { if !$0 { store.attachments.message = nil } })) {
                Button("OK") { store.attachments.message = nil }
            } message: { Text(store.attachments.message ?? "") }
            .background { QuickLookPresenter(store: store.attachments) }
            .task {
                WorkspaceIntegration.shared.start(store: store)
                await store.start()
            }
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                if let key = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String, let url = URL(string: key) {
                    WorkspaceIntegration.shared.handle(url)
                }
            }
            // Load from the root like the Mac: a pushed view's task can be cancelled mid-load, and reloadPosts drops overlapping calls.
            .task(id: store.selectionVersion) { if store.selectedID != nil { await store.reloadPosts() } }
        }
    }
}

private struct ChannelList: View {
    let store: ChatStore
    @State private var confirmingSignOut = false
    @State private var path: [JumpRoute] = []
    @State private var cache = SidebarRowsCache()
    @AppStorage("sidebarTeam") private var teamID = ""
    @AppStorage("collapsedSidebarGroups") private var collapsed = ""
    @State private var showAllDirect = false
    @State private var showQuiet = false

    var body: some View {
        let teams = store.workspaceTeams
        let team = teams.first { $0.id == teamID }
        let rows = cache.rows(channels: store.channels, favorites: store.visibleFavorites, team: team?.id, preferences: layout)
        // All Teams marks each channel with its team, like the Mac sidebar.
        let badges = team == nil ? Dictionary(uniqueKeysWithValues: teams.map { ($0.id, $0) }) : [:]
        NavigationStack(path: $path) {
            List {
                ForEach(layout.groups.filter { !rows[$0].isEmpty }, id: \.self) { group in
                    section(group, channels: rows[group], badges: badges)
                }
            }
            .listStyle(.sidebar)
            .navigationDestination(for: JumpRoute.self) { route in
                switch route {
                case .channel(let id):
                    if let channel = store.channel(withID: id) { ChannelView(store: store, channel: channel) { path.append($0) } }
                case let .thread(channelID, rootID, _):
                    if let channel = store.channel(withID: channelID) { ThreadView(store: store, channel: channel, rootID: rootID) }
                default: EmptyView()
                }
            }
            // Notifications and Spotlight open a channel, or a thread above its channel.
            .onChange(of: WorkspaceIntegration.shared.pendingRoute, initial: true) { _, pending in
                guard let route = pending?.route else { return }
                WorkspaceIntegration.shared.pendingRoute = nil
                show(route)
            }
            // A thread keeps its channel selected, so going back shows the channel without reloading it.
            .onChange(of: path) {
                switch path.last {
                case .channel(let id), .thread(channelID: let id, rootID: _, replyID: _): store.navigate(.channel(id))
                default: store.navigate(.inbox)
                }
            }
            .overlay { if store.isLoadingChannels && store.channels.isEmpty { ProgressView() } }
            .navigationTitle(team?.name ?? String(localized: "All Teams"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarTitleMenu {
                Picker("Team", selection: $teamID) {
                    Text("All Teams").tag("")
                    ForEach(teams) { Text(verbatim: $0.name).tag($0.id) }
                }
            }
            .toolbar {
                Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right") { confirmingSignOut = true }
            }
            .confirmationDialog("Sign out of MFlow?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) { Task { await store.signOut() } }
            } message: {
                if let unsent = store.unsentSummary { Text("Signing out removes \(unsent) from this device.") }
            }
        }
        // Mentions, channel names and permalinks in messages open here.
        .messageReferenceNavigation(store: store, open: show)
    }

    private func show(_ route: JumpRoute) {
        switch route {
        case .channel(let id), .message(let id, _), .file(let id, _, _): path = [.channel(id)]
        case .thread(let id, _, _): path = [.channel(id), route]
        default: break
        }
    }

    // Folds and sorting follow the Mac sidebar.
    private func section(_ group: SidebarGroup, channels: [MMChannel], badges: [String: WorkspaceTeam]) -> some View {
        let quiet = group == .channels ? Set(channels.filter(store.isQuiet).map(\.id)) : []
        let visible = group == .direct ? (showAllDirect ? channels : store.recentDirect(channels))
            : channels.filter { showQuiet || !quiet.contains($0.id) }
        return Section(isExpanded: expanded(group)) {
            ForEach(visible) { row($0, subdued: group == .channels, teamBadge: badges[$0.teamID]) }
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
                    SidebarSectionControls(layout: Binding(get: { layout }, set: { store.inbox.settings.sidebar = $0 }), group: group)
                } label: { Label("\(group.rawValue) actions", systemImage: "ellipsis") }
                .labelStyle(.iconOnly)
            }
        }
    }

    private var layout: SidebarPreferences { store.inbox.settings.sidebar ?? SidebarPreferences() }

    private func disclosure(_ title: LocalizedStringKey, open: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { Text(title) } icon: { Image(systemName: open ? "chevron.up" : "chevron.down") }.foregroundStyle(.secondary)
        }
    }

    private func row(_ channel: MMChannel, subdued: Bool, teamBadge: WorkspaceTeam?) -> some View {
        let activity = SidebarChannelActivity(channel: channel, inbox: store.inbox)
        return NavigationLink(value: JumpRoute.channel(channel.id)) {
            HStack {
                Label {
                    Text(verbatim: channel.workspaceTitle).fontWeight(activity.emphasized ? .semibold : .regular)
                } icon: {
                    if channel.isDM {
                        WorkspaceAvatar(name: channel.workspaceTitle, id: channel.id, size: 24,
                                        user: store.user.flatMap { channel.directPartnerID(for: $0.id) })
                    } else { Image(systemName: channel.channelSymbol) }
                }
                Spacer(minLength: 0)
                if let kind = activity.countBadge { UnreadBadge(kind, count: activity.messages, subdued: subdued) }
                if activity.showsMentionBadge { UnreadBadge(.mention, count: activity.mentions) }
                if let teamBadge { TeamIcon(team: teamBadge, size: 22) }
            }
        }
        .opacity(!channel.isDM && store.inbox.sidebarLevel(for: channel) == .muted ? 0.5 : 1)
        .accessibilityHint(Text(verbatim: teamBadge?.name ?? ""))
        // A direct message is a favorite per team: the chosen team's, or each team's from All Teams.
        .contextMenu { FavoriteControl(store: store, channel: channel, team: store.workspaceTeams.contains { $0.id == teamID } ? teamID : nil) }
    }

    private func expanded(_ group: SidebarGroup) -> Binding<Bool> {
        Binding {
            !collapsed.split(separator: ",").contains(Substring(group.rawValue))
        } set: { open in
            var groups = Set(collapsed.split(separator: ",").map(String.init))
            if open { groups.remove(group.rawValue) } else { groups.insert(group.rawValue) }
            collapsed = groups.sorted().joined(separator: ",")
        }
    }
}
