import MFlowCore
import SwiftUI

/// A thread's root message and its replies, above a reply composer. `Mac/ChannelThread.swift` is the full version.
struct ThreadView: View {
    let store: ChatStore
    let channel: MMChannel
    let rootID: String
    @Environment(\.scenePhase) private var scenePhase
    @State private var posts: [MMPost] = []
    @State private var loading = true
    @State private var errorText: String?
    @State private var bottomVisible = false
    @State private var readVisit = InboxReadVisit()
    @State private var openingUnread: ChannelUnreadRequest?
    @State private var unreadIDs: Set<String> = []
    @State private var checkedMembership = false
    @State private var followTeam: String?
    @State private var updatingFollow = false
    @State private var openingID: String?

    var body: some View {
        let reactions = store.reactions.overlay
        let firstUnreadID = posts.first { unreadIDs.contains($0.id) && $0.rootID == rootID && $0.userID != store.user?.id }?.id
        Transcript(store: store, channel: channel, rootID: rootID, enabled: true, posts: posts, lastRowID: posts.last?.id,
                   openingID: openingID, bottomVisible: $bottomVisible) {
            ForEach(Array(posts.enumerated()), id: \.element.id) { index, post in
                VStack(alignment: .leading, spacing: 0) {
                    if post.id == firstUnreadID { UnreadMessagesDivider() }
                    // The first reply sits below the divider, so it always shows its author.
                    MessageRow(store: store, post: reactions.displaying(post),
                               grouped: index > 1 && post.id != firstUnreadID && post.groups(with: posts[index - 1]), replies: 0)
                    if post.id == rootID {
                        HStack(spacing: 8) {
                            Text("^[\(posts.count - 1) reply](inflect: true)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Rectangle().fill(.quaternary).frame(height: 1)
                        }
                        .padding(.horizontal, 12).padding(.top, 10)
                    }
                }
            }
        }
        .overlay {
            if posts.isEmpty {
                if loading { ProgressView() }
                else if let errorText {
                    ContentUnavailableView("Couldn’t Load Thread", systemImage: "exclamationmark.triangle",
                                           description: Text(verbatim: errorText))
                }
            }
        }
        .navigationTitle("Thread")
        .navigationSubtitle((channel.isDM ? "" : "#") + channel.workspaceTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button(isFollowing ? "Unfollow Thread" : "Follow Thread", systemImage: isFollowing ? "bell.fill" : "bell") {
                Task { await toggleFollow() }
            }
            .disabled(updatingFollow || followTeam == nil || store.isOffline)
        }
        .onAppear {
            if openingUnread == nil { openingUnread = unreadRequest() }
            store.openedThread(rootID, in: channel.id)
        }
        .onChange(of: loading) { _, loading in if !loading { openingID = firstUnreadID } }
        .onReceive(store.reactions.confirmed) { $0.apply(to: &posts) }
        .onReceive(store.sentPosts) { post in
            if post.channelID == channel.id, post.rootID == rootID { posts = store.merged(posts, [post]) }
        }
        .task(id: store.revision(in: channel.id)) { await refresh() }
        .task(id: visibleLatestReply?.id) {
            guard let latest = visibleLatestReply else { return }
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard visibleLatestReply?.id == latest.id else { return }
            await store.inbox.viewedThread(rootID, in: channel, through: latest.createdAt, visit: readVisit)
        }
        .task(id: FollowRequest(user: store.user?.id, inboxUser: store.inbox.snapshot.userID, offline: store.isOffline,
                                revision: store.threadFollowRevision)) {
            await verifyFollow()
        }
    }

    private struct FollowRequest: Equatable {
        let user: String?
        let inboxUser: String
        let offline: Bool
        let revision: Int
    }

    private var isFollowing: Bool { store.inbox.isFollowing(thread: rootID) }
    private var visibleLatestReply: MMPost? {
        guard checkedMembership, bottomVisible, scenePhase == .active, !loading, errorText == nil, !store.isOffline else { return nil }
        return posts.last
    }

    private func unreadRequest() -> ChannelUnreadRequest? {
        let inbox = store.inbox
        guard inbox.unread(in: channel) > 0 || inbox.mentions(in: channel) > 0 ||
                (inbox.snapshot.threads[rootID]?.unreadReplies ?? 0) > 0 else { return nil }
        return ChannelUnreadRequest(store: store, channel: channel)
    }

    /// Keep the replies that were unread on opening, after reading them clears the thread's badge.
    private func rememberUnread(in transcript: [MMPost], from request: ChannelUnreadRequest?) {
        guard let request, request.snapshot.userID == store.user?.id, !transcript.isEmpty else { return }
        let activity = UnreadActivityRows(request: request, posts: transcript).threads.first { $0.id == rootID }
        if let activity { unreadIDs.formUnion(activity.unreadReplyIDs) }
    }

    private func verifyFollow() async {
        followTeam = nil
        do { followTeam = try await store.refreshThreadMembership(rootID, in: channel) }
        catch { if !Task.isCancelled { store.showError(error) } }
        if !Task.isCancelled, !checkedMembership {
            rememberUnread(in: posts, from: unreadRequest())
            checkedMembership = true
        }
    }

    private func toggleFollow() async {
        guard !updatingFollow, let client = store.client, let me = store.user, let followTeam else { return }
        updatingFollow = true
        defer { updatingFollow = false }
        do {
            try await client.setThreadFollowing(!isFollowing, rootID: rootID, teamID: followTeam, userID: me.id)
            guard store.client === client else { return }
            await verifyFollow()
            guard store.client === client else { return }
            await store.inbox.refresh(client: client, user: me, channels: store.channels)
        } catch { if store.client === client { store.showError(error) } }
    }

    private func refresh() async {
        guard let client = store.client else { return }
        if posts.isEmpty {
            let cached = await store.cachedThread(rootID, in: channel.id)
            guard !Task.isCancelled, store.client === client else { return }
            posts = store.merged(cached, posts)
            rememberUnread(in: posts, from: openingUnread)
        }
        do {
            let known = Set(posts.map(\.id))
            let fetched = try await client.thread(rootID)
            try Task.checkCancellation()
            guard store.client === client else { return }
            // Keep replies that arrived during the fetch, such as one just sent.
            let refreshed = store.merged(posts.filter { !known.contains($0.id) }, fetched.filter { $0.channelID == channel.id })
            if loading {
                rememberUnread(in: refreshed, from: openingUnread)
                if checkedMembership { rememberUnread(in: refreshed, from: unreadRequest()) }
            }
            if refreshed != posts || errorText != nil {
                posts = refreshed
                try await store.retainThread(refreshed, rootID: rootID, in: channel.id)
                try Task.checkCancellation()
            }
            await store.resolveAuthors(posts)
            errorText = nil
        } catch { if !Task.isCancelled { errorText = error.localizedDescription } }
        if !Task.isCancelled { loading = false }
    }
}
