import MFlowCore
import SwiftUI

struct PendingFavorite {
    let id = UUID()
    let adding: Bool
}

extension ChatStore {
    /// The optimistic overlay is never persisted or used to send read receipts.
    var visibleFavorites: FavoriteDirectory {
        var result = inbox.favorites
        for (team, changes) in pendingFavorites {
            for (channel, change) in changes {
                if change.adding { result.byTeam[team, default: []].insert(channel) }
                else { result.byTeam[team]?.remove(channel) }
            }
        }
        return result
    }

    func resetFavoriteWrites() {
        for task in favoriteWrites.values { task.cancel() }
        favoriteWrites = [:]
        pendingFavorites = [:]
    }

    var favoriteTeams: [WorkspaceTeam] {
        let known = Set(workspaceTeams.map(\.id))
        let other = inbox.favorites.names.filter { !known.contains($0.key) }
            .map { WorkspaceTeam(id: $0.key, name: $0.value) }
        return (workspaceTeams + other).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func changeFavorite(_ channel: MMChannel, teams: [String], adding: Bool) async {
        guard let client, let user, !isOffline, channel.isDM || teams == [channel.teamID] else { return }
        let change = PendingFavorite(adding: adding)
        var writes = [Task<Void, Never>]()
        for team in Set(teams) {
            pendingFavorites[team, default: [:]][channel.id] = change
            // The PUT replaces whole categories. Serialize the read-modify-write
            // cycle for this team only, including edits to different channels.
            let previous = favoriteWrites[team]
            let task = Task { [weak self] in
                await previous?.value
                guard let self, self.client === client, !Task.isCancelled else { return }
                await self.writeFavorite(change, channel: channel, team: team, client: client, userID: user.id)
            }
            favoriteWrites[team] = task
            writes.append(task)
        }
        for task in writes { await task.value }
    }

    private func writeFavorite(_ change: PendingFavorite, channel: MMChannel, team: String,
                               client: MattermostClient, userID: String) async {
        func current() -> Bool {
            self.client === client && pendingFavorites[team]?[channel.id]?.id == change.id
        }
        guard current() else { return }
        defer {
            if current() {
                pendingFavorites[team]?[channel.id] = nil
                if pendingFavorites[team]?.isEmpty == true {
                    pendingFavorites[team] = nil
                    favoriteWrites[team] = nil
                }
            }
        }
        let name = favoriteTeams.first { $0.id == team }?.name ?? team
        do {
            let move = try await client.favoriteMove(userID: userID, teamID: team, channel: channel, adding: change.adding)
            guard current() else { return }
            if let move {
                if move.previousCustomCategory != nil || move.changesMuteTo != nil {
                    guard await confirmMove(move, channel: channel, team: name), current() else { return }
                }
                let confirmed = try await client.applyFavoriteMove(move)
                // Even a superseded PUT is the rollback point for the next edit.
                guard self.client === client else { return }
                inbox.acceptFavorites(confirmed, team: team)
            } else {
                // Another client already made the requested change.
                var confirmed = inbox.favorites.byTeam[team] ?? []
                if change.adding { confirmed.insert(channel.id) } else { confirmed.remove(channel.id) }
                inbox.acceptFavorites(confirmed, team: team)
            }
        } catch {
            if current() {
                showError(TransferFailure("Couldn’t update Favorites in \(name) — \(error.localizedDescription)"))
            }
        }
    }

    private func confirmMove(_ move: MMFavoriteMove, channel: MMChannel, team: String) async -> Bool {
        var details = [String]()
        if let name = move.previousCustomCategory {
            details.append("Mattermost will remove this conversation from “\(name)”. Removing the favorite later won’t restore that placement.")
        }
        if let muted = move.changesMuteTo {
            details.append("Mattermost will also \(muted ? "mute" : "unmute") this conversation.")
        }
        let title = "Move \(channel.workspaceTitle) in \(team)?"
        let message = details.joined(separator: "\n\n")
        #if os(iOS)
        return await Confirmation.ask(title, message: message, action: "Move")
        #else
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Move")
        return alert.runModal() == .alertSecondButtonReturn
        #endif
    }
}

struct FavoriteControl: View {
    let store: ChatStore
    let channel: MMChannel
    var team: String?
    var compact = false
    @State private var choosingTeams = false

    var body: some View {
        let selected = store.visibleFavorites.teams(for: channel.id)
        let scope = channel.isDM ? team : channel.teamID
        let starred = scope.map(selected.contains) ?? !selected.isEmpty
        let icon = starred ? "star.fill" : "star"
        let action = starred ? "Remove from Favorites" : "Add to Favorites"
        Group {
            if compact {
                // Keep one toolbar button as the destination changes. Dismiss only the
                // team chooser when its conversation or the sidebar scope changes.
                Button(scope == nil ? "Favorites by Team" : action, systemImage: icon) {
                    if let scope { change([scope], adding: !starred) }
                    else { choosingTeams = true }
                }
                    .help(scope == nil ? "Choose the teams where this conversation is a favorite" : action)
                    .onChange(of: scope == nil ? channel.id : nil) { if choosingTeams { choosingTeams = false } }
                    .popover(isPresented: $choosingTeams) {
                        // The team chooser uses the AppKit search field in SearchPicker; iOS has no compact control.
                        #if os(macOS)
                        VStack(spacing: 0) {
                            SearchChoiceList(prompt: "Find a team", choices: store.favoriteTeams.map {
                                PickerChoice(id: $0.id, title: $0.name, enabled: store.inbox.favorites.byTeam[$0.id] != nil)
                            }, selected: Set(selected)) { id in
                                change([id], adding: !selected.contains(id))
                            }
                            if !selected.isEmpty {
                                Divider()
                                Button("Remove from All Favorites", role: .destructive) {
                                    change(selected, adding: false)
                                    choosingTeams = false
                                }
                                .disabled(store.inbox.favoritesIncomplete).padding(10)
                            }
                        }
                        #endif
                    }
            } else if let scope {
                Button(action, systemImage: icon) { change([scope], adding: !starred) }
                    .help(action)
            } else {
                Menu {
                    Section("Favorite in Teams") {
                        ForEach(store.favoriteTeams) { team in
                            Toggle(team.name, isOn: Binding(get: { selected.contains(team.id) },
                                set: { change([team.id], adding: $0) }))
                            .disabled(store.inbox.favorites.byTeam[team.id] == nil)
                        }
                    }
                    if !selected.isEmpty {
                        Divider()
                        Button("Remove from All Favorites", role: .destructive) { change(selected, adding: false) }
                            .disabled(store.inbox.favoritesIncomplete)
                    }
                } label: { Label("Favorites by Team", systemImage: icon) }
                .menuIndicator(.hidden)
                .help("Choose the teams where this conversation is a favorite")
            }
        }
        .disabled(store.isOffline || (scope.map { store.inbox.favorites.byTeam[$0] == nil } ?? store.favoriteTeams.isEmpty))
        .labelStyle(FavoriteLabelStyle(compact: compact, starred: starred))
    }

    private func change(_ teams: [String], adding: Bool) {
        Task { await store.changeFavorite(channel, teams: teams, adding: adding) }
    }
}

private struct FavoriteLabelStyle: LabelStyle {
    let compact: Bool
    let starred: Bool
    func makeBody(configuration: Configuration) -> some View {
        if compact {
            Label(configuration).labelStyle(.iconOnly).foregroundStyle(starred ? AnyShapeStyle(.yellow) : AnyShapeStyle(.primary))
        } else { Label(configuration).labelStyle(.titleAndIcon) }
    }
}
