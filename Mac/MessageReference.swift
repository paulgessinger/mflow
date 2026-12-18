import MFlowCore
import SwiftUI

enum MessageReference: Equatable, Sendable {
    case person(String)
    case author(String)
    case channel(String)

    init?(token: Substring) {
        let name = String(token.dropFirst())
        guard !name.isEmpty else { return nil }
        switch token.first {
        case "@":
            guard !["all", "channel", "here"].contains(name.lowercased()) else { return nil }
            self = .person(name)
        case "#", "~":
            guard token.first != "#" || !name.allSatisfy(\.isNumber) else { return nil }
            self = .channel(name)
        default: return nil
        }
    }

    var url: URL {
        switch self {
        case let .author(id): URL(string: "mflow-reference://author")!.appending(component: id)
        case let .person(name): URL(string: "mflow-reference://user")!.appending(component: name)
        case let .channel(name): URL(string: "mflow-reference://channel")!.appending(component: name)
        }
    }

    // The navigation scheme is private to MFlow. Prefer a shareable workspace URL.
    @MainActor func copyURL(store: ChatStore?, teamID: String) -> URL {
        guard let store, let server = store.client?.server else { return url }
        let team = store.channels.first { $0.teamID == teamID && $0.teamSlug != nil }?.teamSlug
        switch self {
        case let .channel(name):
            let matches = store.channels.filter { !$0.isDM && $0.name.caseInsensitiveCompare(name) == .orderedSame }
            let slug = team ?? (teamID.isEmpty && matches.count == 1 ? matches.first?.teamSlug : nil)
            return server.appending(component: slug ?? "_redirect").appending(component: "channels").appending(component: name)
        case let .person(name):
            return server.appending(component: team ?? "_redirect").appending(component: "direct").appending(component: "@" + name)
        case let .author(id):
            guard let user = store.users[id] ?? store.inbox.authors[id] else { return url }
            return MessageReference.person(user.username).copyURL(store: store, teamID: teamID)
        }
    }

    var newWindowURL: URL { url.appending(queryItems: [.init(name: "window", value: "new")]) }

    init?(url: URL) {
        guard url.scheme == "mflow-reference", url.pathComponents.count == 2 else { return nil }
        let name = url.lastPathComponent
        switch url.host {
        case "author": self = .author(name)
        case "user": self = .person(name)
        case "channel": self = .channel(name)
        default: return nil
        }
    }
}

extension ChatStore {
    func profile(for reference: MessageReference) async throws -> MMUser? {
        switch reference {
        case .author(let id):
            if let known = users[id] ?? inbox.authors[id] ?? (user?.id == id ? user : nil) { return known }
            return try await client?.users(ids: [id])[id]
        case .person(let name):
            let matches: (MMUser) -> Bool = { $0.username.caseInsensitiveCompare(name) == .orderedSame }
            if let known = users.values.first(where: matches) ?? inbox.authors.values.first(where: matches) { return known }
            return try await client?.user(named: name)
        case .channel: return nil
        }
    }
}

struct OpenReferencedPost {
    let navigate: (JumpRoute) -> Void
}

extension EnvironmentValues {
    @Entry var openReferencedPost: OpenReferencedPost? = nil
    @Entry var profileStore: ChatStore? = nil
    @Entry var messageTeamID = ""
}

extension View {
    func messageReferenceNavigation(store: ChatStore, openInWindow: ((JumpRoute) -> Void)? = nil, open: @escaping (JumpRoute) -> Void) -> some View {
        modifier(MessageReferenceNavigation(store: store, openInWindow: openInWindow, open: open))
    }
}

private struct MessageReferenceNavigation: ViewModifier {
    let store: ChatStore
    let openInWindow: ((JumpRoute) -> Void)?
    let open: (JumpRoute) -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow
    @State private var choosingForWindow = false
    @State private var channelChoices: [MMChannel] = []
    @State private var choosingTeam = false
    @State private var openingReference: Task<Void, Never>?

    func body(content: Content) -> some View {
        content.environment(\.profileStore, store).environment(\.openReferencedPost, OpenReferencedPost(navigate: open))
            .environment(\.openURL, OpenURLAction { url in
            if let client = store.client, let id = MessagePermalink.postID(url, server: client.server) {
                openingReference?.cancel()
                openingReference = Task {
                    let post = try? await client.singlePost(id)
                    guard !Task.isCancelled, store.client === client else { return }
                    if let post, post.id == id, !post.isDeleted, store.channel(withID: post.channelID) != nil {
                        open(.message(channelID: post.channelID, postID: post.id))
                    } else { openURL(url) }
                }
                return .handled
            }
            guard let reference = MessageReference(url: url) else {
                openURL(url)
                return .handled
            }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let teamID = items.first { $0.name == "team" }?.value ?? ""
            let newWindow = items.contains { $0.name == "window" && $0.value == "new" }
            openingReference?.cancel()
            switch reference {
            case .person, .author:
                openingReference = Task { await openPerson(reference, newWindow: newWindow) }
            case let .channel(name):
                let matches = store.channels.filter {
                    !$0.isDM && (teamID.isEmpty || teamID == $0.teamID) && $0.name.caseInsensitiveCompare(name) == .orderedSame
                }
                if matches.count == 1, let channel = matches.first { show(channel, newWindow: newWindow) }
                else if matches.count > 1 {
                    choosingForWindow = newWindow
                    channelChoices = matches.sorted { ($0.teamDisplayName ?? $0.teamID) < ($1.teamDisplayName ?? $1.teamID) }
                    choosingTeam = true
                } else if let server = store.client?.server, !teamID.isEmpty,
                          let slug = store.channels.first(where: { $0.teamID == teamID && $0.teamSlug != nil })?.teamSlug {
                    openURL(server.appending(component: slug).appending(component: "channels").appending(component: name))
                } else { store.showError(TransferFailure("Couldn’t find the channel ~\(name) in this workspace.")) }
            }
            return .handled
        })
        .confirmationDialog("Choose a team for this channel", isPresented: $choosingTeam, titleVisibility: .visible) {
            ForEach(channelChoices) { channel in
                Button(channel.teamDisplayName ?? channel.teamSlug ?? channel.teamID) { show(channel, newWindow: choosingForWindow) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onDisappear { openingReference?.cancel() }
    }

    private func show(_ channel: MMChannel, newWindow: Bool) {
        let route = JumpRoute.channel(channel.id)
        if !newWindow { open(route) }
        else if let openInWindow { openInWindow(route) }
        else { openWindow(id: "conversation", value: route) }
    }

    private func openPerson(_ reference: MessageReference, newWindow: Bool) async {
        guard let me = store.user, let client = store.client else { return }
        do {
            let id: String
            switch reference {
            case .author(let userID): id = userID
            case .person(let username):
                guard let person = try await store.profile(for: reference) else {
                    throw TransferFailure("Couldn’t find @\(username) in this workspace.")
                }
                id = person.id
            case .channel: return
            }
            try Task.checkCancellation()
            guard store.client === client else { return }
            if let channel = store.sidebarDirect.first(where: { $0.directPartnerID(for: me.id) == id }) {
                show(channel, newWindow: newWindow)
                return
            }
            let channel = try await client.openDirectMessage(with: id, userID: me.id)
            try Task.checkCancellation()
            guard store.client === client else { return }
            await store.reloadChannels()
            try Task.checkCancellation()
            if store.client === client, store.channel(withID: channel.id) != nil { show(channel, newWindow: newWindow) }
        } catch {
            if !Task.isCancelled, store.client === client { store.showError(error) }
        }
    }
}

enum MessagePermalink {
    static func postID(_ url: URL, server: URL) -> String? {
        guard url.host?.lowercased() == server.host?.lowercased() else { return nil }
        return candidateID(url)
    }

    static func candidateID(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.host != nil,
              url.port == nil || url.port == 443, url.user == nil, url.password == nil else { return nil }
        let path = url.pathComponents
        guard path.count == 4, path[2] == "pl", path[3].utf8.count == 26,
              path[3].utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) }) else { return nil }
        return path[3]
    }

    @MainActor static func ids(in markdown: String, server: URL) -> [String] {
        var seen = Set<String>()
        return MessageInline.attributed(markdown).runs.compactMap { run in
            guard let id = run.link.flatMap({ postID($0, server: server) }), seen.insert(id).inserted else { return nil }
            return id
        }
    }
}

struct LinkedMessagePreview: View {
    let id: String
    @Environment(\.profileStore) private var store
    @Environment(\.openReferencedPost) private var open
    @Environment(\.postActions) private var actions
    @State private var post: MMPost?

    var body: some View {
        if let store, let client = store.client, let open, actions?.active != false {
            Group {
                if let post, post.id == id, let channel = store.channel(withID: post.channelID) {
                    Button { open.navigate(.message(channelID: post.channelID, postID: id)) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                let author = store.users[post.userID] ?? store.inbox.authors[post.userID]
                                if let author {
                                    WorkspaceAvatar(name: author.displayName, id: post.userID, size: 18, user: post.userID)
                                    Text(verbatim: author.displayName).fontWeight(.semibold)
                                }
                                Text(verbatim: channel.workspaceTitle).foregroundStyle(.secondary)
                                Text(post.createdAt, format: .dateTime.month().day().hour().minute()).foregroundStyle(.secondary)
                                Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                            }.font(.caption).lineLimit(1)
                            if !post.message.isEmpty { MessageInline.text(post.message).lineLimit(4) }
                            ForEach(post.files.prefix(3)) { file in Label(file.name, systemImage: "paperclip").font(.caption) }
                        }
                        .padding(10).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
                        .overlay(alignment: .leading) { Capsule().fill(Color.accentColor).frame(width: 3) }
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Open original message")
                    .contextMenu { CopyLinkButton(url: channel.permalink(to: id, on: client.server)) }
                } else { Color.clear.frame(height: 0) }
            }
            .task(id: id) {
                guard post?.id != id, let result = try? await client.singlePost(id), result.id == id,
                      !Task.isCancelled, store.client === client, !result.isDeleted,
                      store.channel(withID: result.channelID) != nil else { return }
                post = result
                await store.resolveAuthors([result])
            }
        }
    }
}
