import Combine
import CryptoKit
import Foundation
import MFlowCore
import Observation
import OSLog

/// Correlate opening stages without logging conversation identifiers or content.
@MainActor final class ConversationOpening {
    static let log = Logger(subsystem: "com.paulgessinger.MFlow", category: "ConversationOpen")
    private let start = ContinuousClock.now
    private let token = UUID().uuidString.prefix(8).description
    private var stages: Set<String> = []

    #if MFLOW_TRANSCRIPT_BENCHMARK
    var reusedTranscript: Bool { stages.contains("reused transcript") }
    #endif

    func record(_ stage: String) {
        guard stages.insert(stage).inserted else { return }
        let duration = start.duration(to: .now)
        Self.log.info("\(self.token, privacy: .public) \(stage, privacy: .public) after \(duration.description, privacy: .public)")
    }
}

struct WorkspaceTeam: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
}

/// Store the sidebar order alongside the channel lookup table.
private final class ChannelDirectory: Sendable {
    let channels: [MMChannel]
    let byID: [String: MMChannel]
    let teams: [WorkspaceTeam]
    let sidebarChannels: [MMChannel]
    let sidebarDirect: [MMChannel]

    init(_ channels: [MMChannel]) {
        self.channels = channels
        byID = Dictionary(channels.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        sidebarChannels = channels.filter { !$0.isDM }.sorted {
            $0.workspaceTitle.localizedStandardCompare($1.workspaceTitle) == .orderedAscending
        }
        sidebarDirect = channels.filter(\.isDM).sorted { $0.lastPostAt > $1.lastPostAt }
        let owned = channels.filter { !$0.teamID.isEmpty && !$0.isDM }
        let teams = Dictionary(owned.map { ($0.teamID, $0) }, uniquingKeysWith: { first, _ in first })
        func name(_ channel: MMChannel) -> String {
            channel.teamDisplayName ?? channel.teamSlug ?? "Team …\(channel.teamID.suffix(6))"
        }
        let byName = Dictionary(grouping: teams.values, by: name)
        self.teams = teams.map { id, channel in
            let title = name(channel)
            let ambiguous = byName[title, default: []].count > 1
            return WorkspaceTeam(id: id, name: ambiguous ? "\(title) (\(channel.teamSlug ?? id))" : title)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @concurrent func refresh(using client: MattermostClient, user: MMUser) async throws -> (ChannelDirectory, [String: MMUser]) {
        let (updated, partners) = try await client.channelsWithPartners(for: user.id, username: user.username)
        return (channels == updated ? self : ChannelDirectory(updated), partners)
    }
}

struct WorkspaceReadScope: Identifiable {
    let id = UUID()
    let name: String
    let teamIDs: Set<String>
    let channelIDs: Set<String>?

    init(team: WorkspaceTeam) {
        name = team.name
        teamIDs = [team.id]
        channelIDs = nil
    }

    init(channels: [MMChannel], team: WorkspaceTeam?) {
        let included = channels.filter { !$0.isDM && !$0.teamID.isEmpty && (team == nil || $0.teamID == team?.id) }
        name = team.map { "channels in \($0.name)" } ?? "channels in all teams"
        teamIDs = Set(included.map(\.teamID))
        channelIDs = Set(included.map(\.id))
    }
}

struct ReactionChange {
    let postID: String
    let userID: String
    let name: String
    let added: Bool

    func apply(to posts: inout [MMPost]) {
        guard let index = posts.firstIndex(where: { $0.id == postID }) else { return }
        posts[index] = posts[index].settingReaction(name, userID: userID, added: added)
    }
}

/// Pending choices overlay the latest server row, including any concurrent reactions from others.
@MainActor @Observable
final class ReactionState {
    private var pending: [String: [String: Bool]] = [:]
    let confirmed = PassthroughSubject<ReactionChange, Never>()
    let userID: String
    private static let fallback = ["thumbsup", "heart", "eyes"]
    private var quick = ReactionState.fallback
    private var channelQuick: [String: [String]] = [:]
    private struct Use: Codable {
        let name: String
        let date: Date
    }
    private let defaults: UserDefaults
    private let preferencesID: String
    private var key: String { "quickReactions." + preferencesID }
    @ObservationIgnored private var uses: [Use] = []
    @ObservationIgnored private var channelUses: [String: [Use]] = [:]
    private var channelKey: String { "channelQuickReactions." + preferencesID }
    private static let channelLimit = 50

    init(userID: String, defaults: UserDefaults = .standard, preferencesID: String? = nil) {
        self.preferencesID = preferencesID ?? userID
        self.userID = userID
        self.defaults = defaults
        if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode([Use].self, from: data) {
            uses = saved
            quick = Self.rank(saved, fillingWith: Self.fallback)
        }
        if let data = defaults.data(forKey: channelKey),
           let saved = try? JSONDecoder().decode([String: [Use]].self, from: data) {
            channelUses = saved
        }
        refreshChannels()
    }

    func quick(in channelID: String) -> [String] {
        channelQuick[channelID] ?? quick
    }

    func seed(from history: [String: [MMPost]]) {
        let seedGlobal = uses.isEmpty
        // Cached reactions have no timestamp. Use their post dates only for the initial estimate.
        for (channelID, page) in history where seedGlobal || channelUses[channelID] == nil {
            var cached: [Use] = []
            for post in page where !post.isDeleted {
                for reaction in post.reactions where reaction.userID == userID {
                    cached.append(Use(name: reaction.emojiName, date: post.createdAt))
                }
            }
            guard !cached.isEmpty else { continue }
            if seedGlobal { uses.append(contentsOf: cached) }
            if channelUses[channelID] == nil {
                channelUses[channelID] = Array(cached.sorted { $0.date > $1.date }.prefix(Self.channelLimit))
            }
        }
        if seedGlobal {
            uses = Array(uses.sorted { $0.date > $1.date }.prefix(150))
            quick = Self.rank(uses, fillingWith: Self.fallback)
        }
        refreshChannels()
    }

    func record(_ name: String, in channelID: String, at date: Date = .now) {
        let use = Use(name: name, date: date)
        uses.insert(use, at: 0)
        if uses.count > 150 { uses.removeLast() }
        let recent: [Use] = [use] + channelUses[channelID, default: []].prefix(Self.channelLimit - 1)
        channelUses[channelID] = recent
        defaults.set(try? JSONEncoder().encode(uses), forKey: key)
        defaults.set(try? JSONEncoder().encode(channelUses), forKey: channelKey)
        let updated = Self.rank(uses, fillingWith: Self.fallback)
        if updated == quick {
            channelQuick[channelID] = Self.rank(recent, fillingWith: quick)
        } else {
            quick = updated
            refreshChannels()
        }
    }

    private func refreshChannels() {
        channelQuick = channelUses.mapValues { Self.rank($0, fillingWith: quick) }
    }

    private static func rank(_ uses: [Use], fillingWith fallback: [String]) -> [String] {
        guard let latest = uses.first else { return fallback }
        var scores: [String: Double] = [:]
        var names: [String: String] = [:]
        for use in uses {
            let id = EmojiSearch.unicode(for: use.name) ?? use.name
            if names[id] == nil { names[id] = use.name }
            // A use two weeks ago counts half as much as a new one.
            scores[id, default: 0] += exp2(use.date.timeIntervalSince(latest.date) / (14 * 86400))
        }
        var ranked = scores.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.key < $1.key
        }.compactMap { names[$0.key] }
        for name in fallback where scores[EmojiSearch.unicode(for: name) ?? name] == nil {
            ranked.append(name)
        }
        return Array(ranked.prefix(3))
    }

    // Read observable state once per transcript, outside the row loop.
    var overlay: Overlay { Overlay(userID: userID, pending: pending) }

    struct Overlay {
        let userID: String
        let pending: [String: [String: Bool]]

        func displaying(_ post: MMPost) -> MMPost {
            guard !pending.isEmpty, let choices = pending[post.id] else { return post }
            return choices.reduce(post) { $0.settingReaction($1.key, userID: userID, added: $1.value) }
        }
    }

    // One writer per post and emoji. A second click changes the desired result immediately.
    func set(_ name: String, on post: MMPost, added: Bool,
             write: (Bool) async throws -> Void, commit: (ReactionChange) -> Void) async throws {
        let postID = post.id
        let writing = pending[postID]?[name] != nil
        pending[postID, default: [:]][name] = added
        guard !writing else { return }
        defer {
            pending[postID]?[name] = nil
            if pending[postID]?.isEmpty == true { pending[postID] = nil }
        }
        var target = added
        while true {
            do { try await write(target) }
            catch {
                if pending[postID]?[name] == target { throw error }
                return
            }
            let change = ReactionChange(postID: postID, userID: userID, name: name, added: target)
            commit(change)
            confirmed.send(change)
            guard let desired = pending[postID]?[name], desired != target else {
                if target { record(name, in: post.channelID) }
                return
            }
            target = desired
        }
    }
}

@MainActor
@Observable
final class ChatStore {
    let presence = PresenceDirectory()
    let inbox = InboxStore()
    var pendingFavorites: [String: [String: PendingFavorite]] = [:]
    @ObservationIgnored var favoriteWrites: [String: Task<Void, Never>] = [:]
    let attachments: AttachmentStore
    let avatars = AvatarStore()
    let sentPosts = PassthroughSubject<MMPost, Never>()
    let emoji = EmojiStore()
    private(set) var reactions = ReactionState(userID: "")

    func react(_ name: String, on post: MMPost, added: Bool) async throws {
        guard let client else { return }
        let state = reactions
        try await state.set(name, on: post, added: added) { target in
            try await client.react(name, add: target, postID: post.id, userID: state.userID)
            guard self.client === client, self.reactions === state else { throw CancellationError() }
        } commit: { change in
            if post.channelID == selectedID { change.apply(to: &posts) }
        }
    }
    var navigation = WorkspaceDestination.inbox
    private(set) var jumpPostID: String?
    private(set) var isViewingHistory = false
    private(set) var isConnected = false
    private(set) var isOffline = false
    private(set) var contentRevision = 0
    private(set) var threadFollowRevision = 0
    private var channelRevisions: [String: Int] = [:]
    func revision(in channelID: String) -> Int { channelRevisions[channelID, default: 0] }
    private var confirmedMemberships = false
    private var teamReadTask: Task<Void, Error>?
    var markingTeamRead: Bool { teamReadTask != nil }
    var teamReadRequest: WorkspaceReadScope?
    var teamReadStatus: String?
    private(set) var retryTeamRead: WorkspaceReadScope?
    private var directory = ChannelDirectory([])
    var channels: [MMChannel] { directory.channels }
    var workspaceTeams: [WorkspaceTeam] { directory.teams }
    var sidebarChannels: [MMChannel] { directory.sidebarChannels }
    var sidebarDirect: [MMChannel] { directory.sidebarDirect }
    func channel(withID id: String) -> MMChannel? { directory.byID[id] }

    private(set) var queuedMessages: [QueuedMessage] = []

    func queuedPosts(in channelID: String, rootID: String?, excluding confirmed: [MMPost]) -> [QueuedMessage] {
        let matching = queuedMessages.filter { $0.channelID == channelID && $0.rootID == rootID }
        guard !matching.isEmpty else { return [] }
        // A websocket echo can arrive before the POST response removes the outbox entry.
        let confirmedIDs = Set(confirmed.compactMap(\.pendingPostID))
        return matching.filter { !confirmedIDs.contains($0.id) }
    }
    var queuedCount: Int { queuedMessages.count }
    var unsentSummary: String? {
        let staged = attachments.stagingKeys.reduce(0) { $0 + attachments.staged(for: $1).count }
        let counts = [(drafts.values.filter { $0.needsSync && !$0.isEmpty }.count, "draft"), (staged, "staged file"), (queuedCount, "queued message")]
        let items = counts.filter { $0.0 > 0 }.map { count, name in "\(count) \(name)\(count == 1 ? "" : "s")" }
        return items.isEmpty ? nil : items.formatted(.list(type: .and))
    }
    var draftChannelIDs: [String] {
        return Set(drafts.keys.filter { drafts[$0]?.isEmpty == false }).union(attachments.stagingKeys).filter { key in
            let parts = key.split(separator: ":", maxSplits: 1)
            return parts.first.map { directory.byID[String($0)] != nil } == true
        }.sorted()
    }
    func setDraftText(_ text: String, in key: String) {
        guard text != draftText(in: key) else { return }
        var draft = drafts[key] ?? MessageDraft(text: "")
        draft.text = text
        editDraft(draft, in: key)
    }
    @ObservationIgnored var presentBroadcastWarning = BroadcastWarning.present
    private var submittingKeys = Set<String>()
    func isSubmittingDraft(_ key: String) -> Bool { submittingKeys.contains(key) }
    func draftText(in channelID: String) -> String { drafts[channelID]?.text ?? "" }
    private(set) var lastThreads: [String: String] = [:]
    private var history: [String: [MMPost]] = [:]
    @ObservationIgnored private var historyVersions: [String: UUID] = [:]
    private var historyHasOlder: [String: Bool] = [:]
    private(set) var latestFetchedIDs: [String: String] = [:]
    private(set) var recentThreads: [String: [TransferThread]] = [:]
    @ObservationIgnored private var changes = WorkspaceChanges()
    private var activeDeliveries = Set<String>()
    func isDelivering(_ id: String) -> Bool { activeDeliveries.contains(id) }
    private let keychain: SessionKeychain
    private let baseDisk: WorkspaceDisk?
    private var disk: WorkspaceDisk?
    private var started = false
    private var draining = false
    private var socket: MMLiveConnection?
    private var socketTask: Task<Void, Never>?
    private var reconcileTask: Task<Void, Never>?
    private var eventRefresh: Task<Void, Never>?
    private var reconcileAgain = false
    private var diskWrite: Task<Void, Never>?
    private var recentEvents: [String: MMPost] = [:]
    private var typingExpiry: [String: Date] = [:]
    private var lastTyping: [String: Date] = [:]
    var typingUsers: [String] {
        selectedID.map { typingUsers(in: $0) } ?? []
    }
    func typingUsers(in channelID: String) -> [String] {
        typingPeople(in: channelID).map(\.displayName)
    }
    func typingPeople(in channelID: String) -> [MMUser] {
        typingExpiry.compactMap { key, expires in
            guard key.hasPrefix(channelID + "/"), expires > .now,
                  let id = key.split(separator: "/").last else { return nil }
            return users[String(id)]
        }.sorted { $0.displayName < $1.displayName }
    }

    init(disk: WorkspaceDisk? = nil, attachments: AttachmentStore = AttachmentStore(),
         keychain: SessionKeychain = SessionKeychain()) {
        self.keychain = keychain
        self.baseDisk = disk
        self.disk = disk
        self.attachments = attachments
        avatars.knownUser = { [weak self] id in self?.users[id] ?? self?.inbox.authors[id] }
        if let disk { attachments.useWorkspaceDisk(disk) }
        isRestoring = disk != nil
    }

    private(set) var user: MMUser?
    private(set) var selectedID: String?
    private(set) var posts: [MMPost] = []
    private(set) var users: [String: MMUser] = [:]
    @ObservationIgnored private var profileChecks: [String: Date] = [:]

    func setPresence(_ status: MMPresence) async throws {
        guard let client, let id = user?.id, !isOffline else { throw URLError(.notConnectedToInternet) }
        let updated = try await client.setPresence(status, userID: id)
        guard self.client === client, user?.id == id else { return }
        presence.update(id, updated)
    }

    func setCustomStatus(_ status: MMCustomStatus?) async throws {
        guard let client, let id = user?.id, !isOffline else { throw URLError(.notConnectedToInternet) }
        try await client.setCustomStatus(status, userID: id)
        guard self.client === client, let user, user.id == id else { return }
        self.user = user.settingCustomStatus(status)
        users[id] = (users[id] ?? user).settingCustomStatus(status)
        changes.users = true
        scheduleSave()
    }

    // Older workspace snapshots have names but no profile fields.
    func refreshedProfile(_ person: MMUser) async -> MMUser {
        guard let client, !isOffline else { return person }
        let lastCheck = profileChecks[person.id] ?? (person.localTimeZone == nil ? .distantPast : .now)
        profileChecks[person.id] = lastCheck
        guard lastCheck.timeIntervalSinceNow < -300,
              let fresh = try? await client.users(ids: [person.id])[person.id],
              self.client === client, !Task.isCancelled else { return person }
        profileChecks[person.id] = .now
        users[person.id] = fresh
        changes.users = true
        scheduleSave()
        return fresh
    }
    private(set) var isSigningIn = false
    /// True from launch until the saved session has been looked up, so the sign-in prompt does not flash.
    private(set) var isRestoring = false
    private(set) var isLoadingChannels = false
    private(set) var isLoadingPosts = false
    private(set) var isLoadingOlder = false
    private(set) var canLoadOlder = false
    private(set) var errorMessage: String? {
        didSet { retryTeamRead = nil }
    }

    var drafts: [String: MessageDraft] = [:]
    @ObservationIgnored private let draftSync = DraftSyncScheduler()
    var draftConflicts: [String: DraftConflict] = [:]
    var draftSyncError: String?
    private var sending: Set<String> = []
    private(set) var client: MattermostClient?
    private(set) var selectionVersion = 0
    @ObservationIgnored private(set) var opening = ConversationOpening()
    @ObservationIgnored private var selectedCacheRead: Task<Void, Never>?
    private var fetchingRecent = false
    @ObservationIgnored private var latestRequests: [String: Task<MMPostPage, Error>] = [:]
    private(set) var hasLoadedTimeline = false
    private let browser = BrowserSignIn()
    private var signInTask: Task<Void, Never>?

    var isSending: Bool { selectedID.map(sending.contains) ?? false }
    var draft: String {
        get { selectedID.flatMap { drafts[$0]?.text } ?? "" }
        set {
            guard let selectedID, newValue != draft else { return }
            setDraftText(newValue, in: selectedID)
        }
    }

    private var accountPrefix = ""
    var localAccount: String? { user.map { accountPrefix + $0.id } }

    func selectWorkspace(for server: URL) {
        guard let baseDisk else { return }
        let legacy = UserDefaults.standard.string(forKey: "legacyWorkspaceServer") == server.absoluteString
        let directory = legacy ? nil : "server-" + SHA256.hash(data: Data(server.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined()
        accountPrefix = directory.map { $0 + "." } ?? ""
        inbox.accountPrefix = accountPrefix
        avatars.serverDirectory = directory
        let workspace = directory.map { baseDisk.scoped(to: $0) } ?? baseDisk
        disk = workspace
        attachments.useWorkspaceDisk(workspace, serverDirectory: directory)
    }

    func signIn(server: URL, provider: DesktopLogin.Provider) {
        guard !isSigningIn, user == nil else { return }
        isSigningIn = true
        errorMessage = nil
        signInTask = Task {
            defer { isSigningIn = false; signInTask = nil }
            do {
                let token = try await browser.signIn(server: server, provider: provider)
                try Task.checkCancellation()
                let client = try MattermostClient(server: server, token: token)
                selectWorkspace(for: server)
                try await connect(client)
                if disk != nil, let user {
                    try await keychain.save(SessionCredential(server: server, account: user.id, token: token))
                    try saveNow()
                }
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        browser.cancel()
    }

    func connect(_ client: MattermostClient) async throws {
        let me = try await client.currentUser()
        try Task.checkCancellation()
        if var saved = try disk?.load(me.id) {
            saved.user = me
            apply(saved, client: client)
        } else { activate(client, user: me) }
        isOffline = false
        if started { startServices(client) }
    }

    func signOut() async {
        guard let client else { return }
        await clearSession()
        do {
            try await client.logout()
        } catch {
            if self.client == nil, !isSigningIn, (error as? MattermostError)?.isUnauthorized != true {
                errorMessage = "Signed out on this Mac. The server could not confirm that the server session was revoked."
            }
        }
    }

    func dismissError() { errorMessage = nil }

    private func clearSession(preserveUnsent: Bool = false) async {
        teamReadTask?.cancel()
        teamReadTask = nil
        teamReadRequest = nil
        teamReadStatus = nil
        retryTeamRead = nil
        socketTask?.cancel()
        socket?.close()
        socket = nil
        reconcileTask?.cancel()
        eventRefresh?.cancel()
        eventRefresh = nil
        reconcileAgain = false
        diskWrite?.cancel()
        diskWrite = nil
        draftSync.cancel()
        draftConflicts = [:]
        draftSyncError = nil
        let keepWork = preserveUnsent && (unsentSummary != nil || drafts.values.contains(where: \.needsSync))
        let oldAccount = user?.id
        var eraseError: Error?
        presence.reset()
        reactions = ReactionState(userID: "")
        client = nil
        resetFavoriteWrites()
        avatars.configure(client: nil)
        emoji.configure(client: nil)
        #if os(macOS)
        MessageInline.clearCache()
        #endif
        if let oldAccount, let disk {
            do {
                if keepWork, let user {
                    try disk.save(WorkspaceSnapshot(user: user, drafts: drafts.filter { $0.value.needsSync }, outbox: queuedMessages))
                    await attachments.purgeCachedAttachments()
                } else {
                    await attachments.purgeCurrentAccount()
                    try disk.remove(oldAccount)
                }
            } catch { eraseError = error }
            if started { WorkspaceIntegration.shared.clear(account: oldAccount) }
        }
        inbox.reset()
        attachments.configure(client: nil, accountID: nil)
        navigation = .inbox
        recentEvents = [:]
        history = [:]
        historyVersions = [:]
        historyHasOlder = [:]
        latestFetchedIDs = [:]
        recentThreads = [:]
        changes = WorkspaceChanges()
        activeDeliveries = []
        latestRequests.values.forEach { $0.cancel() }
        latestRequests = [:]
        confirmedMemberships = false
        channelRevisions = [:]
        lastThreads = [:]
        lastTyping = [:]
        queuedMessages = []
        typingExpiry = [:]
        isConnected = false
        isOffline = false
        draining = false
        user = nil
        directory = ChannelDirectory([])
        users = [:]
        profileChecks = [:]
        drafts = [:]
        sending = []
        submittingKeys = []
        isLoadingChannels = false
        errorMessage = nil
        changeSelection(to: nil)
        if oldAccount != nil && disk != nil {
            do { try await keychain.clear() } catch { eraseError = error }
        }
        if let eraseError, user == nil { showError(eraseError) }
    }

    func select(_ channelID: String) {
        guard directory.byID[channelID] != nil else { return }
        navigation = .channel(channelID)
        if selectedID != channelID || isViewingHistory { changeSelection(to: channelID) }
        else { jumpPostID = nil }
    }

    private func changeSelection(to channelID: String?) {
        opening = ConversationOpening()
        let cached = channelID.flatMap { openingTimeline(in: $0) }
        if channelID != nil { opening.record(cached == nil ? "memory miss" : "memory hit") }
        let hasOlder = channelID.flatMap { historyHasOlder[$0] }
        selectedCacheRead?.cancel()
        selectedCacheRead = nil
        selectionVersion += 1
        selectedID = channelID
        jumpPostID = nil
        isViewingHistory = false
        posts = cached ?? []
        fetchingRecent = false
        hasLoadedTimeline = false
        isLoadingPosts = channelID != nil && posts.isEmpty && (cached == nil || hasOlder != false)
        canLoadOlder = hasOlder ?? false
        isLoadingOlder = false
        errorMessage = nil
        if let channelID, cached == nil, hasOlder != nil {
            // Start decoding a known disk page as soon as the sidebar selection changes.
            let version = selectionVersion
            selectedCacheRead = Task {
                await restoreSelectedTimeline(in: channelID, version: version)
                if selectionVersion == version { selectedCacheRead = nil }
            }
        }
    }

    func navigate(_ destination: WorkspaceDestination) {
        if case .channel(let id) = destination {
            select(id)
        } else {
            navigation = destination
            if selectedID != nil { changeSelection(to: nil) }
        }
    }

    func jump(channelID: String, postID: String?) {
        select(channelID)
        guard let postID, let client, selectedID == channelID else { return }
        jumpPostID = postID
        guard !posts.contains(where: { $0.id == postID }) else { return }
        let version = selectionVersion
        isViewingHistory = true
        Task {
            do {
                let cached = await loadCachedTimeline(in: channelID)
                guard version == selectionVersion, jumpPostID == postID, self.client === client else { return }
                if cached.contains(where: { $0.id == postID }) {
                    posts = cached
                    isViewingHistory = false
                    isLoadingPosts = false
                    await reloadPosts()
                    return
                }
                let context = try await client.context(around: postID, in: channelID)
                guard version == selectionVersion, jumpPostID == postID else { return }
                posts = context
                canLoadOlder = !context.isEmpty
                isLoadingPosts = false
                attachments.ingest(context)
                await resolveAuthors(context)
            } catch { if version == selectionVersion { await report(error, from: client) } }
        }
    }

    func returnToLatest() async {
        changeSelection(to: selectedID)
        await reloadPosts()
    }

    func showUnreadContext(_ context: [MMPost], in channelID: String) {
        guard selectedID == channelID, jumpPostID == nil, !context.isEmpty else { return }
        isViewingHistory = true
        posts = context
        canLoadOlder = true
        attachments.ingest(context)
    }

    func appendHistory(_ newer: [MMPost], after postID: String, in channelID: String) {
        guard isViewingHistory, selectedID == channelID, posts.last?.id == postID else { return }
        posts = merged(posts, newer)
        attachments.ingest(newer)
    }

    func refresh() async {
        inbox.invalidateFavorites()
        dismissError()
        await reloadChannels()
        await reloadPosts()
        if started {
            await reloadInbox()
            scheduleDraftSync()
        }
    }

    func requestTeamRead(_ team: WorkspaceTeam) {
        requestRead(WorkspaceReadScope(team: team))
    }

    func requestRead(_ scope: WorkspaceReadScope) {
        guard !isOffline, !markingTeamRead, !scope.teamIDs.isEmpty,
              scope.teamIDs.isSubset(of: workspaceTeams.map(\.id)) else { return }
        teamReadRequest = scope
        WorkspaceIntegration.shared.showWorkspace()
    }

    func markRead(_ plans: [MMTeamReadPlan], scope: WorkspaceReadScope, using client: MattermostClient) async {
        guard !markingTeamRead, !isOffline, self.client === client, !plans.isEmpty,
              plans.allSatisfy({ $0.userID == user?.id }), Set(plans.map(\.teamID)) == scope.teamIDs,
              scope.teamIDs.isSubset(of: workspaceTeams.map(\.id)) else { return }
        dismissError()
        teamReadStatus = "Marking \(scope.name) as read…"
        let collapsed = inbox.snapshot.collapsed
        let started = ContinuousClock.now
        let task = Task {
            for plan in plans { try await client.markTeamRead(plan, collapsed: collapsed) }
        }
        teamReadTask = task
        defer { if self.client === client { teamReadTask = nil } }
        let result = await task.result
        guard self.client === client, !task.isCancelled else { return }
        if case .success = result { inbox.didMarkRead(in: scope, started: started) }
        // A failed batch may already have updated some channels on the server.
        await reloadChannels()
        guard self.client === client else { return }
        await reloadInbox()
        guard self.client === client else { return }
        if case let .failure(error) = result {
            teamReadStatus = nil
            await report(error, from: client, context: "Couldn’t finish marking \(scope.name) as read.")
            if self.client === client { retryTeamRead = scope }
        } else {
            teamReadStatus = "Marked \(scope.name) as read"
        }
    }

    func reloadChannels() async {
        guard let client, let user, !isLoadingChannels else { return }
        isLoadingChannels = true
        defer { if self.client === client { isLoadingChannels = false } }
        do {
            let (refreshed, partners) = try await directory.refresh(using: client, user: user)
            let updated = refreshed.channels
            guard self.client === client, !Task.isCancelled else { return }
            if partners.contains(where: { users[$0.key] != $0.value }) {
                users.merge(partners) { _, fresh in fresh }
                changes.users = true
            }
            let allowed = Set(updated.map(\.id))
            let lost = Set(directory.byID.keys).subtracting(allowed)
            if !lost.isEmpty {
                for (key, draft) in drafts where !draft.needsSync {
                    let channelID = key.split(separator: ":", maxSplits: 1).first.map(String.init) ?? key
                    if lost.contains(channelID) {
                        drafts.removeValue(forKey: key)
                        draftConflicts.removeValue(forKey: key)
                        changes.draftKeys.insert(key)
                    }
                }
                for channel in lost {
                    if started { WorkspaceIntegration.shared.removeChannelFromIndex(channel, account: user.id) }
                }
                lastThreads = lastThreads.filter { allowed.contains($0.key) }
                changes.lastThreads = true
                recentThreads = recentThreads.filter { allowed.contains($0.key) }
                historyVersions = historyVersions.filter { allowed.contains($0.key) }
                historyHasOlder = historyHasOlder.filter { allowed.contains($0.key) }
                latestFetchedIDs = latestFetchedIDs.filter { allowed.contains($0.key) }
                changes.historyChannels.subtract(lost)
                inbox.prune(keeping: updated)
                changes.inbox = true
            }
            attachments.prune(keepingChannels: allowed)
            if started { attachments.syncLibrary() }
            confirmedMemberships = true
            if directory !== refreshed {
                directory = refreshed
                changes.channels = true
            }
            isOffline = false
            history = history.filter { allowed.contains($0.key) }
            if let selectedID, !allowed.contains(selectedID) {
                navigate(.inbox)
            } else if !started, selectedID == nil {
                changeSelection(to: updated.first?.id)
            }
            if lost.isEmpty { scheduleSave() } else { try saveNow() }
        } catch { await report(error, from: client) }
    }

    private func fetchLatest(in id: String, using client: MattermostClient) async throws -> MMPostPage {
        let start = ContinuousClock.now
        let page = try await client.postPage(in: id)
        let elapsed = start.duration(to: .now)
        ConversationOpening.log.debug("HTTP and decode: \(page.posts.count) posts in \(elapsed.description, privacy: .public)")
        return page
    }

    // All windows share the latest-page request and a single contiguous cached timeline.
    func latestPageRequest(in id: String, using client: MattermostClient) -> Task<MMPostPage, Error> {
        if let request = latestRequests[id] { return request }
        let request = Task { () throws -> MMPostPage in
            defer { if self.client === client { latestRequests[id] = nil } }
            try Task.checkCancellation()
            guard self.client === client, directory.byID[id] != nil else { throw CancellationError() }
            // Start the HTTP request while the disk queue restores the cached transcript.
            async let response = fetchLatest(in: id, using: client)
            let initial = await loadCachedTimeline(in: id)
            try Task.checkCancellation()
            guard self.client === client, channels.contains(where: { $0.id == id }) else { throw CancellationError() }
            let boundary = timelineBoundary(for: initial, in: id)
            let page = try await response
            let cached = await loadCachedTimeline(in: id)
            try Task.checkCancellation()
            guard self.client === client, channels.contains(where: { $0.id == id }) else { throw CancellationError() }
            let updated = reconcile(page, with: cached, boundary: boundary)
            let overlaps = boundary.overlaps(page)
            let hasOlder = page.hasOlder && (!overlaps || (historyHasOlder[id] ?? true))
            let latestID = page.posts.last?.id
            if updated != cached || historyHasOlder[id] != hasOlder || latestFetchedIDs[id] != latestID {
                latestFetchedIDs[id] = latestID
                retainPosts(updated, in: id, hasOlder: hasOlder)
            }
            return page
        }
        latestRequests[id] = request
        return request
    }

    struct TimelineBoundary {
        let knownIDs: Set<String>
        let fetchedIDs: Set<String>
        func overlaps(_ page: MMPostPage) -> Bool { page.posts.contains { fetchedIDs.contains($0.id) } }
    }

    func timelineBoundary(for posts: [MMPost], in channel: String) -> TimelineBoundary {
        // A live post received after reconnect cannot establish continuity with the last fetched page.
        let anchor = posts.lastIndex { $0.id == latestFetchedIDs[channel] }
        let fetched = anchor.map { Set(posts[...$0].map(\.id)) } ?? []
        return TimelineBoundary(knownIDs: Set(posts.map(\.id)), fetchedIDs: fetched)
    }

    func reconcile(_ page: MMPostPage, with current: [MMPost], boundary: TimelineBoundary) -> [MMPost] {
        let recent = page.posts
        let overlaps = boundary.overlaps(page)
        let previous = current.filter { post in
            if page.hasOlder, overlaps, let oldest = recent.first,
               (post.createdAt, post.id) < (oldest.createdAt, oldest.id) { return true }
            // A send or websocket event can arrive after the request started.
            return !boundary.knownIDs.contains(post.id) && (recent.last.map { post.createdAt >= $0.createdAt } ?? true)
        }
        return merged(previous, recent)
    }

    func cachedHasOlder(in channel: String) -> Bool? { historyHasOlder[channel] }

    func retainOlderPage(_ page: MMPostPage, before first: MMPost) {
        guard disk != nil else { return }
        let current = cachedPosts(in: first.channelID)
        guard current.first?.id == first.id else { return }
        retainPosts(merged(current, page.posts), in: first.channelID, hasOlder: page.hasOlder)
    }

    private func restoreSelectedTimeline(in id: String, version: Int) async {
        guard selectionVersion == version, !isViewingHistory, !Task.isCancelled else { return }
        let cached = await loadCachedTimeline(in: id)
        guard selectionVersion == version, !isViewingHistory, !Task.isCancelled else { return }
        opening.record(cached.isEmpty ? "disk miss" : "disk ready")
        if !cached.isEmpty { posts = posts.isEmpty ? cached : merged(cached, posts) }
        if !posts.isEmpty || historyHasOlder[id] == false { isLoadingPosts = false }
    }

    func reloadPosts() async {
        guard let client, let id = selectedID, !isViewingHistory, !fetchingRecent else { return }
        let version = selectionVersion
        fetchingRecent = true
        defer {
            if selectionVersion == version { fetchingRecent = false; isLoadingPosts = false }
        }
        do {
            let request = latestPageRequest(in: id, using: client)
            if let selectedCacheRead { await selectedCacheRead.value }
            else if posts.isEmpty { await restoreSelectedTimeline(in: id, version: version) }
            guard selectionVersion == version, !isViewingHistory, !Task.isCancelled else { return }
            let boundary = timelineBoundary(for: posts, in: id)
            let page = try await request.value
            guard selectionVersion == version, !isViewingHistory, !Task.isCancelled else { return }
            let recent = page.posts
            if !page.hasOlder || !boundary.overlaps(page) { canLoadOlder = page.hasOlder }
            opening.record("latest page ready")
            hasLoadedTimeline = true
            let refreshed = reconcile(page, with: posts, boundary: boundary)
            if posts != refreshed { posts = refreshed }
            isLoadingPosts = false
            await loadAuthors(of: recent, client: client)
        } catch { if selectionVersion == version { await report(error, from: client) } }
    }

    func loadOlder() async {
        guard let client, let id = selectedID, let first = posts.first, canLoadOlder, !isLoadingOlder else { return }
        let version = selectionVersion
        isLoadingOlder = true
        defer { if selectionVersion == version { isLoadingOlder = false } }
        do {
            let page = try await client.postPage(in: id, before: first.id)
            guard selectionVersion == version, posts.contains(where: { $0.id == first.id }), !Task.isCancelled else { return }
            posts = merged(posts, page.posts)
            if !isViewingHistory { retainOlderPage(page, before: first) }
            attachments.ingest(page.posts)
            canLoadOlder = page.hasOlder
            await loadAuthors(of: page.posts, client: client)
        } catch { if selectionVersion == version { await report(error, from: client) } }
    }

    // Notify only the initiating composer, once the draft has actually been
    // accepted. A later server acknowledgement must not pull the reader back.
    enum Submission: Equatable {
        case queued(String), delivered(String)
    }

    @discardableResult
    func send(accepted: (Submission) -> Void = { _ in }) async -> MMPost? {
        guard let client, let id = selectedID, !sending.contains(id) else { return nil }
        let submitted = drafts[id] ?? MessageDraft(text: "")
        let files = attachments.staged(for: id)
        guard !submitted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty || !submitted.fileIDs.isEmpty else { return nil }
        sending.insert(id)
        defer { if self.client === client { sending.remove(id) } }
        errorMessage = nil
        do {
            return try await submit(text: submitted.text, channelID: id, rootID: nil, key: id, id: submitted.pendingID, accepted: accepted)
        } catch is BroadcastCancelled { return nil }
        catch {
            let name = channels.first(where: { $0.id == id })?.displayName ?? "the conversation"
            await report(error, from: client, context: "Send to \(name) was not confirmed. Check the conversation before retrying.")
            return nil
        }
    }

    func post(text: String, channelID: String, rootID: String? = nil, stagingKey: String? = nil,
              unreadInboxItemID: String? = nil, accepted: (Submission) -> Void = { _ in }) async throws -> MMPost {
        let id = stagingKey.flatMap { drafts[$0] }.flatMap { $0.text == text ? $0.pendingID : nil } ?? UUID().uuidString
        return try await submit(text: text, channelID: channelID, rootID: rootID, key: stagingKey, id: id,
                                unreadInboxItemID: unreadInboxItemID, accepted: accepted)
    }

    func submit(text: String, channelID: String, rootID: String?, key: String?, id: String,
                unreadInboxItemID: String? = nil, accepted: (Submission) -> Void = { _ in }) async throws -> MMPost {
        guard let client, let user else { throw MattermostError.invalidToken }
        if let key, draftRequiresMattermost(in: key) {
            throw TransferFailure("Open this draft in Mattermost to send it with its original message options.")
        }
        if let key, !submittingKeys.insert(key).inserted { throw TransferFailure("This draft is already being sent.") }
        defer { if let key, self.client === client { submittingKeys.remove(key) } }

        if let channel = channel(withID: channelID), !channel.isDM, let mention = BroadcastWarning.mention(in: text) {
            let pendingID = key.flatMap { drafts[$0]?.pendingID }
            try await confirmBroadcast(mention, in: channel, client: client)
            guard self.client === client, self.channel(withID: channelID) != nil,
                  key.flatMap({ drafts[$0]?.pendingID }) == pendingID else { throw BroadcastCancelled() }
        }
        let submitted = key.flatMap { drafts[$0] }
        if let submitted, submitted.text != text {
            throw TransferFailure("The draft changed before sending. Review it and send again.")
        }
        let files = key.map { attachments.staged(for: $0) } ?? []
        let remoteFiles = key.map { draftFileIDs(in: $0) } ?? []
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty || !remoteFiles.isEmpty else {
            throw MattermostError.emptyMessage
        }

        if disk == nil {
            let uploaded = try await attachments.uploadStaged(files, in: channelID)
            guard self.client === client else { throw CancellationError() }
            let post = try await deliverPost(text, in: channelID, pendingID: id, rootID: rootID,
                                             fileIDs: remoteFiles + uploaded, unreadItem: unreadInboxItemID, client: client)
            guard self.client === client else { throw CancellationError() }
            if let key {
                if let submitted { clearSubmittedDraft(in: key, pendingID: submitted.pendingID) }
                attachments.removeStaged(files, for: key)
            }
            didSend(post)
            accepted(.delivered(post.id))
            return post
        }

        var entry = QueuedMessage(id: id, channelID: channelID, rootID: rootID, text: text, files: files, uploadedIDs: [])
        entry.remoteFileIDs = remoteFiles
        entry.unreadInboxItemID = unreadInboxItemID
        try enqueue(entry, replacing: submitted, key: key)
        accepted(.queued(id))

        let pending = entry.pendingPost(userID: user.id)
        guard !isOffline, confirmedMemberships else { return pending }
        do { return try await deliverQueued(entry, with: client) }
        catch let error as URLError where Self.couldNotConnect(error) && self.client === client {
            isOffline = true
            return pending
        }
    }

    private func deliverPost(_ text: String, in channelID: String, pendingID: String, rootID: String?,
                             fileIDs: [String], unreadItem: String?, client: MattermostClient) async throws -> MMPost {
        if unreadItem != nil, !inbox.hasSession(client), let user {
            // A restored outbox may start draining before the first Inbox refresh.
            await inbox.refresh(client: client, user: user, channels: channels)
        }
        guard self.client === client else { throw CancellationError() }
        return try await inbox.sendPreservingUnread(itemID: unreadItem, rootID: rootID) {
            try await client.send(text, in: channelID, pendingPostID: pendingID, rootID: rootID, fileIDs: fileIDs)
        }
    }

    private func enqueue(_ entry: QueuedMessage, replacing draft: MessageDraft?, key: String?) throws {
        guard !queuedMessages.contains(where: { $0.id == entry.id }) else { throw TransferFailure("This message is already queued.") }
        let previousChanges = changes
        queuedMessages.append(entry)
        if let key, let draft { clearSubmittedDraft(in: key, pendingID: draft.pendingID) }
        changes.detachedFileIDs.formUnion(entry.files.map { $0.id.uuidString })
        do { try saveOutbox() }
        catch {
            queuedMessages.removeAll { $0.id == entry.id }
            if let key, let draft { drafts[key] = draft }
            changes = previousChanges
            scheduleSave()
            throw error
        }
        if let key { attachments.didEnqueue(entry.files, for: key) }
    }

    private func saveOutbox() throws {
        changes.outbox = true
        try saveNow()
    }

    private func didSend(_ post: MMPost) {
        if selectedID == post.channelID && !isViewingHistory { posts = merged(posts, [post]) }
        retainPosts(merged(cachedPosts(in: post.channelID), [post]), in: post.channelID)
        sentPosts.send(post)
        contentRevision += 1
    }

    func resolveAuthors(_ page: [MMPost]) async {
        guard let client else { return }
        await loadAuthors(of: page, client: client)
    }

    func openedThread(_ rootID: String, in channelID: String) {
        guard lastThreads[channelID] != rootID else { return }
        lastThreads[channelID] = rootID
        changes.lastThreads = true
        scheduleSave()
        if started { WorkspaceIntegration.shared.update(self) }
    }

    func cachedPosts(in channelID: String) -> [MMPost] {
        guard directory.byID[channelID] != nil else { return [] }
        if let page = warmTimeline(in: channelID) { return page }
        guard let disk, let user else { return [] }
        do { return try disk.history(user.id, channelID: channelID) }
        catch { showError(error); return [] }
    }

    private func warmTimeline(in channelID: String) -> [MMPost]? {
        if let page = history[channelID] { return page }
        guard let disk, let user else { return nil }
        return disk.warmHistory(user.id, channelID: channelID)
    }

    /// Only read decoded rows here. Opening a popout can reuse the main window's current page.
    func openingTimeline(in channelID: String) -> [MMPost]? {
        guard directory.byID[channelID] != nil else { return nil }
        if selectedID == channelID, !isViewingHistory, !posts.isEmpty { return posts }
        return warmTimeline(in: channelID)
    }

    func loadCachedTimeline(in channelID: String) async -> [MMPost] {
        guard directory.byID[channelID] != nil else { return [] }
        if let page = warmTimeline(in: channelID) { return page }
        guard let disk, let user, let client else { return [] }
        do {
            let page = try await disk.loadHistory(user.id, channelID: channelID)
            guard self.client === client, !Task.isCancelled, channels.contains(where: { $0.id == channelID }) else { return [] }
            return warmTimeline(in: channelID) ?? page
        } catch {
            if self.client === client, !Task.isCancelled { showError(error) }
            return []
        }
    }

    func cachedThread(_ rootID: String, in channel: String) async -> [MMPost] {
        guard channels.contains(where: { $0.id == channel }) else { return [] }
        var saved: [MMPost] = []
        if let disk, let user, let client {
            do {
                saved = try await Task.detached(priority: .userInitiated) {
                    try disk.thread(user.id, channelID: channel, rootID: rootID)
                }.value
            } catch { if self.client === client, !Task.isCancelled { showError(error) } }
            guard self.client === client, !Task.isCancelled, channels.contains(where: { $0.id == channel }) else { return [] }
        }
        let recent = (warmTimeline(in: channel) ?? []).filter { $0.id == rootID || $0.rootID == rootID }
        return merged(saved, recent)
    }

    func retainThread(_ page: [MMPost], rootID: String, in channel: String) async throws {
        guard let disk, let user, let session = client, channels.contains(where: { $0.id == channel }) else { return }
        // Commit this channel’s pending timeline alongside its sparse rows. Other conversations and drafts
        // can keep their ordinary batched save, and edits arriving during this write keep their own batch.
        let pending = history[channel] == nil ? nil : snapshot(user)
        changes.historyChannels.remove(channel)
        // A send can merge into the timeline while SQLite is writing. Give it the latest edits and
        // deletions for rows already in the timeline without inserting sparse replies into that history.
        if let timeline = warmTimeline(in: channel) {
            let byID = Dictionary(page.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            history[channel] = timeline.compactMap { post in
                post.id == rootID || post.rootID == rootID ? byID[post.id] : post
            }
        }
        let version = UUID()
        historyVersions[channel] = version
        attachments.ingest(page)
        if started { WorkspaceIntegration.shared.index(page, in: self) }
        do {
            let state = try await disk.saveThread(page, account: user.id, channelID: channel, rootID: rootID, pendingTimeline: pending)
            guard client === session, channels.contains(where: { $0.id == channel }) else { throw CancellationError() }
            if historyVersions[channel] == version {
                history[channel] = nil
                historyHasOlder[channel] = state.hasOlder
                recentThreads[channel] = state.threads
            }
        } catch {
            if client === session, historyVersions[channel] == version, history[channel] != nil {
                changes.historyChannels.insert(channel)
                scheduleSave()
            }
            throw error
        }
    }

    func cachedPosts(matching query: JumpQuery) async -> [MMPost] {
        let allowedChannels = Set(channels.filter { channel in
            guard let name = query.channel, !name.isEmpty else { return true }
            return channel.name.localizedCaseInsensitiveContains(name) || channel.workspaceTitle.localizedCaseInsensitiveContains(name)
        }.map(\.id))
        let authors = users
        let details = attachments.details
        @Sendable func matches(_ post: MMPost) -> Bool {
            guard allowedChannels.contains(post.channelID),
                  query.dateLimit.map({ post.createdAt < $0 }) ?? true,
                  query.text.isEmpty || post.message.localizedCaseInsensitiveContains(query.text) else { return false }
            if let author = query.author, !author.isEmpty,
               authors[post.userID]?.username.caseInsensitiveCompare(author) != .orderedSame { return false }
            if query.fileKind == "pdf" { return post.files.contains(where: \.isPDF) }
            if query.fileKind == "plot" { return post.files.contains { $0.isImage || details[$0.id]?.isPlot == true } }
            return true
        }
        let memory = history
        let disk = self.disk
        let account = user?.id
        do {
            return try await Task.detached(priority: .userInitiated) {
                var hits = memory.values.flatMap { $0.filter(matches) }
                if let disk, let account {
                    hits += try disk.searchPosts(account, text: query.text, before: query.dateLimit,
                                                 excludingTimelineChannels: Set(memory.keys), matching: matches)
                }
                return Array(hits.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }.prefix(12))
            }.value
        } catch {
            if user?.id == account { showError(error) }
            return []
        }
    }

    func showError(_ error: Error) { errorMessage = error.localizedDescription }

    private func loadAuthors(of page: [MMPost], client: MattermostClient) async {
        var participants = Set(page.map(\.userID))
        for post in page {
            participants.formUnion(post.reactions.map(\.userID))
        }
        guard self.client === client else { return }
        await resolveUsers(participants)
    }

    func resolveUsers(_ participants: Set<String>) async {
        guard let client else { return }
        let missing = participants.subtracting(users.keys).filter { !$0.isEmpty }
        guard !missing.isEmpty else { return }
        do {
            let authors = try await client.users(ids: Array(missing))
            guard self.client === client else { return }
            users.merge(authors) { _, new in new }
            changes.users = true
            scheduleSave()
        } catch {
            // Missing names can be retried on the next refresh without hiding messages.
            if (error as? MattermostError)?.isUnauthorized == true { await report(error, from: client) }
        }
    }

    func merged(_ existing: [MMPost], _ incoming: [MMPost]) -> [MMPost] {
        var byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        for post in incoming { byID[post.id] = post }
        return byID.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    private func report(_ error: Error, from source: MattermostClient, context: String? = nil) async {
        guard client === source, !Task.isCancelled else { return }
        if (error as? MattermostError)?.isUnauthorized == true {
            await clearSession(preserveUnsent: true)
            guard user == nil else { return }
            errorMessage = "Your Mattermost session expired. Sign in again to continue."
        } else {
            if Self.networkUnavailable(error) { isOffline = true }
            errorMessage = [context, error.localizedDescription].compactMap { $0 }.joined(separator: " ")
        }
    }
}

enum WorkspaceDestination: Hashable {
    case inbox, threads, files, drafts, saved, channel(String)
}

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

struct JumpQuery: Equatable {
    let text: String
    let channel: String?
    let author: String?
    let before: String?
    let fileKind: String?
    let dateLimit: Date?
    let commandsOnly: Bool

    init(_ input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        commandsOnly = trimmed.first == ">"
        var channel: String?, author: String?, before: String?, kind: String?
        var words: [String] = []
        let body = commandsOnly ? String(trimmed.dropFirst()) : trimmed
        for token in body.split(whereSeparator: \.isWhitespace).map(String.init) {
            if token.hasPrefix("in:") { channel = String(token.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: "#")) }
            else if token.hasPrefix("from:") { author = String(token.dropFirst(5)).trimmingCharacters(in: CharacterSet(charactersIn: "@")) }
            else if token.hasPrefix("before:") { before = String(token.dropFirst(7)) }
            else if token == "has:pdf" || token == "has:plot" { kind = String(token.dropFirst(4)) }
            else { words.append(token) }
        }
        if let before {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            dateLimit = formatter.date(from: before)
        } else { dateLimit = nil }
        self.channel = channel; self.author = author; self.before = before; self.fileKind = kind
        text = words.joined(separator: " ")
    }
    var serverTerms: String {
        [text, channel.flatMap { $0.isEmpty ? nil : "in:" + $0 }, author.flatMap { $0.isEmpty ? nil : "from:" + $0 },
         before.flatMap { $0.isEmpty ? nil : "before:" + $0 }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }
    var fileTerms: String {
        if fileKind == "plot" && serverTerms.isEmpty { return "after:1970-01-01" }
        return [serverTerms, fileKind == "pdf" ? "ext:pdf" : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

extension MMChannel {
    var isDM: Bool { type == "D" || type == "G" }
    var workspaceTitle: String { displayName.isEmpty ? name : displayName }
    var channelSymbol: String { isDM ? "person.2" : (type == "P" ? "lock" : "number") }
}

extension ChatStore {
    func start() async {
        guard !started else { return }
        started = true
        inbox.sendReply = { [weak self] text, channel, root, key, unreadItem in
            guard let self else { throw CancellationError() }
            return try await self.post(text: text, channelID: channel, rootID: root, stagingKey: key,
                                       unreadInboxItemID: unreadItem)
        }
        inbox.onChange = { [weak self] in
            guard let self, client != nil, user != nil else { return }
            changes.inbox = true
            scheduleSave()
            WorkspaceIntegration.shared.update(self)
        }
        guard disk != nil else { return }
        defer { isRestoring = false }
        do {
            guard let credential = try await keychain.read(), self.client == nil, !isSigningIn else { return }
            let client = try MattermostClient(server: credential.server, token: credential.token)
            selectWorkspace(for: credential.server)
            if let cached = try disk?.load(credential.account) {
                apply(cached, client: client)
                startServices(client)
            } else {
                do { try await connect(client) }
                catch {
                    if (error as? MattermostError)?.isUnauthorized == true { try await keychain.clear() }
                    throw error
                }
            }
        } catch { showError(error) }
    }

    private func activate(_ client: MattermostClient, user me: MMUser) {
        if self.client !== client {
            resetFavoriteWrites()
            draftSync.cancel()
            draftConflicts = [:]
            draftSyncError = nil
            teamReadTask?.cancel()
            teamReadTask = nil; teamReadRequest = nil; teamReadStatus = nil; retryTeamRead = nil
        }
        if self.client !== client || reactions.userID != me.id {
            presence.reset()
            reactions = ReactionState(userID: me.id, preferencesID: accountPrefix + me.id)
        }
        self.client = client
        users[me.id] = me
        user = me
        attachments.configure(client: client, accountID: me.id)
        avatars.configure(client: client)
        emoji.configure(client: client)
    }

    func apply(_ state: WorkspaceSnapshot, client: MattermostClient) {
        activate(client, user: state.user)
        directory = ChannelDirectory(state.channels)
        isOffline = disk != nil
        lastThreads = state.lastThreads ?? [:]
        users.merge(state.users) { current, _ in current }
        history = state.history
        reactions.seed(from: state.history)
        historyVersions = [:]
        historyHasOlder = state.historyHasOlder
        latestFetchedIDs = state.latestFetchedIDs
        do { recentThreads = try disk?.recentThreads(state.user.id) ?? [:] }
        catch { showError(error) }
        for (channel, page) in history { recentThreads[channel] = Self.transferThreads(in: page) }
        drafts = state.drafts
        queuedMessages = state.outbox
        if let snapshot = state.inbox { inbox.restore(snapshot) }
        for page in history.values { attachments.ingest(page) }
    }

    private func snapshot(_ user: MMUser) -> WorkspaceSnapshot {
        var state = WorkspaceSnapshot(user: user, channels: channels, users: users, history: history,
                                      drafts: drafts, outbox: queuedMessages, inbox: inbox.snapshot, lastThreads: lastThreads)
        state.historyHasOlder = historyHasOlder
        state.latestFetchedIDs = latestFetchedIDs
        return state
    }

    func saveNow() throws {
        diskWrite?.cancel()
        diskWrite = nil
        guard let disk, let user else { return }
        let saved = snapshot(user)
        let states = try disk.save(saved, changes: changes)
        changes = WorkspaceChanges()
        releaseHistory(states, versions: historyVersions)
    }

    func draftChanged(_ key: String) {
        changes.draftKeys.insert(key)
        scheduleSave()
    }

    private func scheduleSave() {
        guard diskWrite == nil, let disk, let user, let session = client else { return }
        diskWrite = Task {
            do {
                try await Task.sleep(for: .milliseconds(450))
                guard client === session else { return }
                diskWrite = nil
                guard !changes.isEmpty else { return }
                let batch = changes
                changes = WorkspaceChanges()
                let saved = snapshot(user)
                let versions = historyVersions
                do {
                    let states = try await disk.saveInBackground(saved, changes: batch)
                    if client === session { releaseHistory(states, versions: versions) }
                }
                catch {
                    guard client === session else { return }
                    var outstanding = batch
                    outstanding.historyChannels = batch.historyChannels.filter { historyVersions[$0] == versions[$0] }
                    changes.formUnion(outstanding)
                    showError(error)
                }
            } catch { return }
        }
    }

    private func releaseHistory(_ states: [String: WorkspaceDisk.TimelineState], versions: [String: UUID]) {
        for (id, state) in states where historyVersions[id] == versions[id] {
            // The disk writer already read these committed bounds and summaries on its serial queue.
            history.removeValue(forKey: id)
            historyHasOlder[id] = state.hasOlder
            recentThreads[id] = state.threads
        }
    }

    func retainPosts(_ page: [MMPost], in channelID: String, hasOlder: Bool? = nil) {
        if disk != nil {
            historyVersions[channelID] = UUID()
            let retained = Array(page.suffix(400))
            history[channelID] = retained
            historyHasOlder[channelID] = page.count > retained.count || (hasOlder ?? historyHasOlder[channelID] ?? true)
            changes.historyChannels.insert(channelID)
            recentThreads[channelID] = Self.transferThreads(in: retained)
        }
        attachments.ingest(page)
        if started, disk != nil { WorkspaceIntegration.shared.index(page, in: self) }
        scheduleSave()
    }

    private static func transferThreads(in posts: [MMPost]) -> [TransferThread] {
        let titles = Dictionary(posts.map { ($0.id, $0.message) }, uniquingKeysWith: { _, new in new })
        var seen = Set<String>()
        var threads: [TransferThread] = []
        for post in posts.reversed() where post.replyCount > 0 || !post.rootID.isEmpty {
            let root = post.rootID.isEmpty ? post.id : post.rootID
            guard seen.insert(root).inserted else { continue }
            let title = titles[root] ?? post.message
            threads.append(TransferThread(id: root, title: title.isEmpty ? "Thread " + root : String(title.prefix(80))))
            if threads.count == 20 { break }
        }
        return threads
    }

    private func startServices(_ client: MattermostClient) {
        socketTask?.cancel()
        socket?.close()
        reconcileTask?.cancel()
        socketTask = Task { await listen(client) }
        reconcileTask = Task {
            while self.client === client && !Task.isCancelled {
                await self.refresh()
                if !self.isOffline {
                    self.presence.refresh(using: client)
                    await self.drainQueue()
                }
                do { try await Task.sleep(for: .seconds(self.isConnected ? 120 : 45)) } catch { break }
            }
        }
    }

    private func listen(_ client: MattermostClient) async {
        var retry = 1
        while self.client === client, !Task.isCancelled {
            do {
                let live = try client.openLiveConnection()
                socket = live
                defer { live.close() }
                while !Task.isCancelled {
                    let event = try await live.receive()
                    guard self.client === client, !Task.isCancelled else { return }
                    if !isConnected {
                        isConnected = true
                        isOffline = false
                        retry = 1
                        // Initial channel discovery already schedules a full refresh.
                        if confirmedMemberships { inbox.invalidateFavorites(); scheduleReconcile() }
                        Task { await self.drainQueue() }
                    }
                    await receive(event)
                }
            } catch {
                guard self.client === client, !Task.isCancelled else { return }
                isConnected = false
                if Self.networkUnavailable(error) { isOffline = true }
            }
            do { try await Task.sleep(for: .seconds(retry)) } catch { return }
            retry = min(60, retry * 2)
        }
    }

    func editMessage(_ text: String, postID: String) async throws {
        guard let client else { throw MattermostError.invalidToken }
        let updated = try await client.editMessage(text, postID: postID)
        guard self.client === client else { throw CancellationError() }
        await applyPostEvent(updated, event: "post_edited")
        guard self.client === client else { throw CancellationError() }
        contentRevision += 1
    }

    func deleteMessage(_ post: MMPost) async throws {
        guard let client else { throw MattermostError.invalidToken }
        try await client.deleteMessage(post.id)
        guard self.client === client else { throw CancellationError() }
        await applyPostEvent(post, event: "post_deleted")
        guard self.client === client else { throw CancellationError() }
        contentRevision += 1
    }

    private func applyPostEvent(_ post: MMPost, event: String) async {
        guard let session = client else { return }
        // Activity in a different channel must not decode its entire history on the UI thread.
        let prior = await loadCachedTimeline(in: post.channelID)
        guard client === session, channels.contains(where: { $0.id == post.channelID }) else { return }
        channelRevisions[post.channelID, default: 0] += 1
        let removed = event == "post_deleted"
        if removed || event == "post_edited" { inbox.updateSentReply(post, removed: removed) }
        if removed {
            if started { WorkspaceIntegration.shared.removeIndex(for: post) }
            attachments.removeAttachments(forPostID: post.id)
            recentEvents.removeValue(forKey: post.id)
        }
        let isNew = event == "posted"
        func applyingEvent(to previous: [MMPost]) -> [MMPost] {
            if removed { return previous.filter { $0.id != post.id } }
            if isNew || previous.contains(where: { $0.id == post.id }) { return merged(previous, [post]) }
            return previous
        }
        if selectedID == post.channelID && (!isViewingHistory || !isNew) { posts = applyingEvent(to: posts) }
        let changedTimeline = isNew || prior.contains(where: { $0.id == post.id })
        if changedTimeline { retainPosts(applyingEvent(to: prior), in: post.channelID) }
        if isNew && post.userID != user?.id { recentEvents[post.id] = post }
        Task { await resolveAuthors([post]) }

        if (removed || !changedTimeline), let disk, let user {
            let version = historyVersions[post.channelID]
            do {
                let threads = try await disk.updateCachedPost(post, removed: removed, account: user.id)
                if client === session, historyVersions[post.channelID] == version,
                   channels.contains(where: { $0.id == post.channelID }) {
                    recentThreads[post.channelID] = threads
                }
            } catch { if client === session { showError(error) } }
        }
    }

    func receive(_ event: MMLiveEvent) async {
        switch event.event {
        case "sidebar_category_updated":
            guard let categories = event.updatedCategories else {
                inbox.invalidateFavorites()
                scheduleReconcile()
                return
            }
            for category in categories where category.userID == user?.id && category.type == "favorites" {
                inbox.acceptFavorites(Set(category.channelIDs ?? []), team: category.teamID)
            }
        case "sidebar_category_created", "sidebar_category_deleted", "added_to_team", "leave_team":
            inbox.invalidateFavorites()
            scheduleReconcile()
        case "emoji_added", "emoji_deleted":
            emoji.reset()
        case "user_updated":
            if let profile = event.updatedUser, users[profile.id] != nil || inbox.authors[profile.id] != nil {
                users[profile.id] = profile
                if user?.id == profile.id { user = user?.settingCustomStatus(profile.customStatus) }
                changes.users = true
                scheduleSave()
            }
        case "status_change":
            if let id = event.userID, let status = event.presence { presence.update(id, status) }
        case "typing":
            guard let channel = event.channelID, let author = event.userID, author != user?.id else { return }
            let key = channel + "/" + author
            let expiry = Date.now.addingTimeInterval(5)
            typingExpiry[key] = expiry
            Task {
                try? await Task.sleep(for: .seconds(5))
                if typingExpiry[key] == expiry { typingExpiry.removeValue(forKey: key) }
            }
        case "posted", "post_edited", "post_deleted":
            if let post = event.post, channels.contains(where: { $0.id == post.channelID }) {
                let session = client
                await applyPostEvent(post, event: event.event ?? "")
                guard client === session else { return }
            }
            contentRevision += 1
            scheduleReconcile()
        case "draft_created", "draft_deleted", "preference_changed", "preferences_deleted":
            scheduleDraftSync()
        case "channel_viewed", "channel_updated", "channel_member_updated", "user_added", "user_removed",
             "thread_updated", "thread_read_changed", "thread_follow_changed", "preferences_changed",
             "reaction_added", "reaction_removed", "post_unread", "channel_created", "direct_added", "group_added":
            if event.event == "thread_follow_changed" { threadFollowRevision += 1 }
            if event.event == "preferences_changed" { scheduleDraftSync() }
            if let id = event.channelID { channelRevisions[id, default: 0] += 1 }
            contentRevision += 1
            scheduleReconcile()
        default: break
        }
    }

    func scheduleDraftSync() {
        guard started, !isOffline else { return }
        draftSync.schedule(self)
    }

    private func scheduleReconcile() {
        guard started, let session = client else { return }
        reconcileAgain = true
        guard eventRefresh == nil else { return }
        eventRefresh = Task {
            defer { if client === session { eventRefresh = nil } }
            repeat {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                guard client === session else { return }
                reconcileAgain = false
                await reloadChannels()
                await reloadInbox()
                await reloadPosts()
            } while reconcileAgain && !Task.isCancelled && client === session
        }
    }

    private func reloadInbox() async {
        guard let client, let user, confirmedMemberships || !channels.isEmpty else { return }
        let pending = recentEvents
        recentEvents = [:]
        await inbox.refresh(client: client, user: user, channels: channels)
        guard self.client === client else { return }
        let unread = inbox.items.flatMap(\.posts)
        attachments.ingest(unread)
        await resolveAuthors(unread)
        guard self.client === client else { return }
        WorkspaceIntegration.shared.update(self)
        if inbox.lastRefreshFailed {
            recentEvents.merge(pending) { newer, _ in newer }
        }
        await WorkspaceIntegration.shared.notify(pending: Array(pending.values), store: self)
        guard self.client === client else { return }
        changes.inbox = true
        scheduleSave()
    }

    func publishTyping(channelID: String, rootID: String? = nil) {
        guard let socket, isConnected else { return }
        let key = rootID ?? channelID
        guard lastTyping[key].map({ Date.now.timeIntervalSince($0) > 3 }) ?? true else { return }
        lastTyping[key] = .now
        Task { try? await socket.typing(channelID: channelID, rootID: rootID) }
    }

    static func networkUnavailable(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                .dnsLookupFailed, .dataNotAllowed].contains(urlError.code)
    }

    func retryQueued(_ id: String) async {
        guard !activeDeliveries.contains(id), confirmedMemberships, !isOffline, !isLoadingChannels,
              let i = queuedMessages.firstIndex(where: { $0.id == id }) else { return }
        queuedMessages[i].failure = nil
        await drainQueue()
    }

    func discardQueued(_ id: String) {
        guard !activeDeliveries.contains(id), let i = queuedMessages.firstIndex(where: { $0.id == id }) else { return }
        let entry = queuedMessages.remove(at: i)
        do {
            try saveOutbox()
            attachments.discardSubmitted(entry.files)
        } catch { queuedMessages.insert(entry, at: i); showError(error) }
    }

    private func drainQueue() async {
        guard !draining, let client, confirmedMemberships, !isOffline, !isLoadingChannels else { return }
        draining = true
        defer { if self.client === client { draining = false } }
        for id in queuedMessages.map(\.id) {
            guard self.client === client, !Task.isCancelled else { return }
            guard !activeDeliveries.contains(id), let entry = queuedMessages.first(where: { $0.id == id }), entry.failure == nil else { continue }
            do { _ = try await deliverQueued(entry, with: client) }
            catch { await report(error, from: client); return }
        }
    }

    private static func couldNotConnect(_ error: URLError) -> Bool {
        [.cannotConnectToHost, .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed].contains(error.code)
    }

    private func deliverQueued(_ entry: QueuedMessage, with client: MattermostClient) async throws -> MMPost {
        guard activeDeliveries.insert(entry.id).inserted else { throw TransferFailure("Delivery is already in progress.") }
        defer { if self.client === client { activeDeliveries.remove(entry.id) } }
        func update(_ edit: (inout QueuedMessage) -> Void) throws {
            guard self.client === client, let index = queuedMessages.firstIndex(where: { $0.id == entry.id }) else { throw CancellationError() }
            edit(&queuedMessages[index])
            try saveOutbox()
        }
        do {
            guard channels.contains(where: { $0.id == entry.channelID }) else {
                throw TransferFailure("You no longer have access to this conversation.")
            }
            var ids = entry.uploadedIDs
            for file in entry.files.dropFirst(ids.count) {
                ids += try await attachments.uploadStaged([file], in: entry.channelID)
                try update { $0.uploadedIDs = ids }
            }
            try update { $0.failure = "Delivery is unconfirmed. Check the conversation before retrying." }
            let post = try await deliverPost(entry.text, in: entry.channelID, pendingID: entry.id, rootID: entry.rootID,
                                             fileIDs: entry.remoteFileIDs + ids, unreadItem: entry.unreadInboxItemID, client: client)
            guard self.client === client, let i = queuedMessages.firstIndex(where: { $0.id == entry.id }) else {
                throw CancellationError()
            }
            let confirmed = queuedMessages.remove(at: i)
            didSend(post)
            do { try saveOutbox() }
            catch { queuedMessages.insert(confirmed, at: i); throw error }
            attachments.discardSubmitted(entry.files)
            return post
        } catch {
            guard self.client === client else { throw error }
            try update { queued in
                if let network = error as? URLError, Self.couldNotConnect(network) { queued.failure = nil }
                else if queued.failure == nil || !(error is URLError) { queued.failure = error.localizedDescription }
            }
            throw error
        }
    }
}

/// One observable per person so a status change only invalidates their indicators.
@MainActor
final class PresenceDirectory {
    @Observable final class Entry {
        var status: MMPresence?
        @ObservationIgnored var revision = 0
    }

    private var entries: [String: Entry] = [:]
    private var pending = Set<String>()
    private var worker: Task<Void, Never>?

    func entry(for id: String, using client: MattermostClient) -> Entry {
        if let existing = entries[id] { return existing }
        let entry = Entry()
        entries[id] = entry
        pending.insert(id)
        schedule(client)
        return entry
    }

    func update(_ id: String, _ status: MMPresence?) {
        guard let entry = entries[id] else { return }
        entry.revision += 1
        if entry.status != status { entry.status = status }
    }

    func refresh(using client: MattermostClient) {
        pending.formUnion(entries.keys)
        schedule(client)
    }

    func reset() {
        worker?.cancel()
        worker = nil
        entries.removeAll()
        pending.removeAll()
    }

    private func schedule(_ client: MattermostClient) {
        guard worker == nil, !pending.isEmpty else { return }
        worker = Task {
            while !pending.isEmpty {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                let ids = pending.sorted()
                pending.removeAll()
                let revisions = entries.mapValues(\.revision)
                let result = try? await client.statuses(for: ids)
                guard !Task.isCancelled else { return }
                // A websocket event during the request is newer than the snapshot.
                for id in ids where entries[id]?.revision == revisions[id] { update(id, result?[id]) }
            }
            worker = nil
        }
    }
}
