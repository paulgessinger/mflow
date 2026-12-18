import AppKit
import MFlowCore
import SwiftUI

private enum JumpSection: String, CaseIterable { case conversations = "Conversations", files = "Files", messages = "Messages", commands = "Commands" }
private enum JumpAction {
    case open(JumpRoute)
    case follow(MMChannel)
    case markTeamRead(WorkspaceTeam)
}
private struct JumpHit: Identifiable {
    let id: String
    let section: JumpSection
    let title: String
    var detail = ""
    let icon: String
    let action: JumpAction
    var authorID = ""
    var file: MMFile?
    var enabled = true
}

struct JumpOverlay: View {
    let store: ChatStore
    let close: () -> Void
    let open: (JumpRoute, OpenLocation) -> Void

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.12).ignoresSafeArea().onTapGesture(perform: close)
            JumpPalette(store: store, close: close, open: open)
                .messageReferenceNavigation(store: store) { close(); open($0, .current) }
                .frame(maxWidth: 720).padding(.horizontal, 28).padding(.top, 32)
        }
    }
}

struct JumpPalette: View {
    @Environment(\.attachmentWindow) private var attachmentWindow
    let store: ChatStore
    let close: () -> Void
    let open: (JumpRoute, OpenLocation) -> Void
    @State private var input = ""
    @State private var section: JumpSection?
    @State private var localPosts: [MMPost] = []
    @State private var remotePosts: [MMPost] = []
    @State private var localFiles: [AttachmentRecord] = []
    @State private var remoteFiles: Set<String> = []
    @State private var chosen: String?
    @State private var searching = false
    @State private var errorText: String?

    private var query: JumpQuery { JumpQuery(input) }
    private var hits: [JumpHit] {
        let q = query
        let terms = q.text.lowercased()
        let matches: (String) -> Bool = { terms.isEmpty || $0.localizedCaseInsensitiveContains(terms) }
        var list: [JumpHit] = []
        if !q.commandsOnly {
            if q.author == nil && q.fileKind == nil && q.before == nil {
                let channels = store.channels.filter { ch in
                    matches(ch.workspaceTitle + " " + ch.name) && (q.channel.map { $0.isEmpty || ch.name.localizedCaseInsensitiveContains($0) } ?? true)
                }
                list += channels.prefix(12).map { .init(id: "c" + $0.id, section: .conversations, title: $0.workspaceTitle,
                                                        detail: $0.teamDisplayName ?? "", icon: $0.channelSymbol, action: .open(.channel($0.id))) }
            }
            let fileMatches = localFiles.filter { entry in
                let f = entry.file
                let info = store.attachments.info(for: f)
                guard q.fileKind != "plot" || f.isImage || info?.isPlot == true else { return false }
                guard q.fileKind != "pdf" || f.isPDF else { return false }
                guard qualifies(q, channelID: entry.channelID, userID: entry.userID, date: entry.createdAt, remote: remoteFiles.contains(entry.id)) else { return false }
                return true
            }.sorted { $0.createdAt > $1.createdAt }
            list += fileMatches.prefix(12).map { entry in
                .init(id: "f" + entry.id, section: .files, title: entry.file.name,
                      detail: store.channels.first(where: { $0.id == entry.channelID })?.workspaceTitle ?? "",
                      icon: entry.file.isImage ? "photo" : "doc", action: .open(.file(channelID: entry.channelID, postID: entry.postID, fileID: entry.id)), file: entry.file)
            }
            let known = (localPosts + remotePosts).sorted { $0.createdAt > $1.createdAt }
            let remoteIDs = Set(remotePosts.map(\.id))
            var seen = Set<String>()
            for post in known {
                guard list.filter({ $0.section == .messages }).count < 12 else { break }
                guard !q.serverTerms.isEmpty || q.fileKind != nil,
                      seen.insert(post.id).inserted,
                      qualifies(q, channelID: post.channelID, userID: post.userID, date: post.createdAt, remote: remoteIDs.contains(post.id)),
                      matches(post.message) || remoteIDs.contains(post.id) else { continue }
                if q.fileKind == "pdf" && !post.files.contains(where: \.isPDF) { continue }
                if q.fileKind == "plot" && !post.files.contains(where: { $0.isImage || store.attachments.info(for: $0)?.isPlot == true }) { continue }
                list.append(.init(id: "p" + post.id, section: .messages, title: post.message.isEmpty ? "Attachment" : post.message,
                                  detail: store.users[post.userID]?.displayName ?? "Member", icon: "bubble.left",
                                  action: .open(.message(channelID: post.channelID, postID: post.id)), authorID: post.userID))
            }
        }
        let destinations: [(String, String, JumpRoute)] = [("Inbox", "tray", .inbox), ("Files", "paperclip", .files), ("Threads", "bubble.left.and.bubble.right", .threads),
                                                           ("Drafts", "square.and.pencil", .drafts), ("Saved", "bookmark", .saved)]
        if q.channel == nil && q.author == nil && q.fileKind == nil && q.before == nil {
            for (name, symbol, route) in destinations where matches("Go to " + name) {
                list.append(.init(id: "go" + name, section: .commands, title: "Go to " + name, icon: symbol, action: .open(route)))
            }
            if let ch = store.channels.first(where: { !$0.isDM && (q.text.isEmpty ? $0.id == store.selectedID : matches("Include all messages in Inbox for " + $0.workspaceTitle)) }) {
                list.append(.init(id: "follow" + ch.id, section: .commands, title: "Include all messages in Inbox for #\(ch.workspaceTitle)", icon: "tray", action: .follow(ch)))
            }
            let words = terms.split(whereSeparator: \.isWhitespace)
            for team in store.workspaceTeams {
                let title = team.markReadCommandTitle
                let searchable = title + " team"
                guard words.allSatisfy({ searchable.localizedCaseInsensitiveContains(String($0)) }) else { continue }
                let detail = store.isOffline ? "Available when online" : store.markingTeamRead ? "Marking a team as read…" : ""
                list.append(.init(id: "readteam" + team.id, section: .commands, title: title, detail: detail, icon: "checkmark.circle",
                                  action: .markTeamRead(team), enabled: !store.isOffline && !store.markingTeamRead))
            }
        }
        return list.filter { section == nil || $0.section == section }
    }
    private var selected: JumpHit? { hits.first { $0.id == chosen } ?? hits.first }

    private func keyboardHints(for item: JumpHit?) -> String {
        switch item?.action {
        case .markTeamRead: "↑ ↓ move     ↩ review     Tab narrow"
        default: "↑ ↓ move     ↩ open     ⌘↩ new window     ⌥↩ beside     Tab narrow"
        }
    }

    var body: some View {
        let options = hits
        let active = options.first(where: { $0.id == chosen }) ?? options.first
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                PaletteField(text: $input, activate: activate, move: move, nextSection: narrow, escape: close, preview: preview)
                    .frame(height: 32)
                if searching { ProgressView().controlSize(.small) }
                Button("esc", action: close).buttonStyle(.plain).foregroundStyle(.secondary)
            }.padding(.horizontal, 16).padding(.vertical, 7)
            Divider()
            HStack(spacing: 6) {
                if let section { Button(section.rawValue + " ×") { self.section = nil }.buttonStyle(.borderedProminent).controlSize(.small) }
                ForEach(["from:", "in:", "has:pdf", "has:plot", "before:", ">"], id: \.self) { op in
                    Button(op == ">" ? "> commands" : op) {
                        if op == ">" { input = "> " } else { input = (input.isEmpty ? "" : input.trimmingCharacters(in: .whitespaces) + " ") + op }
                    }.buttonStyle(.bordered).controlSize(.small)
                }
            }.padding(.horizontal, 16).padding(.vertical, 7)
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(JumpSection.allCases, id: \.self) { s in
                            let entries = options.filter { $0.section == s }
                            if !entries.isEmpty {
                                Text(s.rawValue).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 10).padding(.top, 9).padding(.bottom, 3)
                                ForEach(entries) { hit in row(hit, active: active?.id == hit.id).id(hit.id) }
                            }
                        }
                        if options.isEmpty && !searching { Text(errorText ?? "No results").foregroundStyle(.secondary).padding(16) }
                    }.padding(.horizontal, 6).padding(.bottom, 8)
                }.frame(maxHeight: 440).onChange(of: chosen) { _, id in if let id { reader.scrollTo(id) } }
            }
            Divider()
            Text(keyboardHints(for: active))
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 7)
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.94), in: .rect(cornerRadius: 18))
            .glassEffect(.regular, in: .rect(cornerRadius: 18)).shadow(color: .black.opacity(0.12), radius: 18, y: 8)
        .task(id: input) { await searchRemote() }
        .task(id: FileSearch(input: input, remote: remoteFiles, revision: store.attachments.libraryRevision)) {
            let q = query
            guard !q.commandsOnly else { localFiles = []; return }
            var filter = LibraryFilter(text: q.text, remote: remoteFiles)
            if q.fileKind == "plot" { filter.kind = .pictures }
            if let author = q.author, !author.isEmpty {
                filter.sender = store.users.values.first { $0.username.caseInsensitiveCompare(author) == .orderedSame }?.id ?? ""
            }
            if let name = q.channel, !name.isEmpty {
                filter.channels = store.channels.filter {
                    $0.name.localizedCaseInsensitiveContains(name) || $0.workspaceTitle.localizedCaseInsensitiveContains(name)
                }.map(\.id)
            }
            filter.before = q.dateLimit
            filter.pdfOnly = q.fileKind == "pdf"
            let result = try? await store.attachments.libraryPage(filter, limit: 12)
            if !Task.isCancelled { localFiles = result?.entries ?? [] }
        }
        .task(id: LocalSearch(input: input, account: store.user?.id, revision: store.contentRevision)) {
            localPosts = []
            let q = query
            guard !q.commandsOnly, !q.serverTerms.isEmpty || q.fileKind != nil else { return }
            let posts = await store.cachedPosts(matching: q)
            if !Task.isCancelled { localPosts = posts }
        }
    }
    private struct FileSearch: Equatable {
        let input: String
        let remote: Set<String>
        let revision: Int
    }
    private struct LocalSearch: Equatable {
        let input: String
        let account: String?
        let revision: Int
    }

    private func row(_ item: JumpHit, active: Bool) -> some View {
        return Button {
            chosen = item.id
            activate(item, at: .current)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: item.icon).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.title).fontWeight(.medium).lineLimit(1)
                    if !item.detail.isEmpty { Text(verbatim: item.detail).authorLink(item.authorID).font(.caption).lineLimit(1).opacity(0.75) }
                }
                Spacer()
                if active && item.file != nil { Text(chosen != nil || input.isEmpty ? "Space to preview" : "↓ to select").font(.caption) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5).padding(.horizontal, 9)
                .contentShape(Rectangle()).foregroundStyle(active ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .background(active ? Color.accentColor : .clear, in: .rect(cornerRadius: 7))
        }.buttonStyle(.plain).disabled(!item.enabled)
            .contextMenu {
                if case .open(.channel) = item.action {
                    Button("Open in New Window", systemImage: "macwindow.badge.plus") { activate(item, at: .window) }
                }
            }
            .background {
                if let file = item.file {
                    Color.clear.attachmentPreviewSource(file, preferred: active)
                }
            }
    }
    private func qualifies(_ q: JumpQuery, channelID: String, userID: String, date: Date, remote: Bool) -> Bool {
        if let name = q.channel, !name.isEmpty {
            guard let c = store.channels.first(where: { $0.id == channelID }),
                  c.name.localizedCaseInsensitiveContains(name) || c.workspaceTitle.localizedCaseInsensitiveContains(name) else { return false }
        }
        if let username = q.author, !username.isEmpty {
            if let user = store.users[userID] {
                guard user.username.caseInsensitiveCompare(username) == .orderedSame else { return false }
            } else if !remote { return false }
        }
        if let limit = q.dateLimit, date >= limit { return false }
        return true
    }
    private func activate(_ location: OpenLocation) {
        if let selected { activate(selected, at: location) }
    }
    private func activate(_ hit: JumpHit, at location: OpenLocation) {
        guard hit.enabled else { return }
        switch hit.action {
        case .open(let route): open(route, location)
        case .follow(let channel):
            Task { await store.inbox.setRule(.all, for: channel) }
            open(.channel(channel.id), location)
        case .markTeamRead(let team):
            close()
            store.requestTeamRead(team)
        }
    }
    private func preview() -> Bool {
        guard chosen != nil || input.isEmpty, let file = selected?.file else { return false }
        store.attachments.quickLook(file, among: hits.compactMap(\.file), in: attachmentWindow); return true
    }
    private func move(_ amount: Int) {
        let options = hits
        guard !options.isEmpty else { return }
        let index = options.firstIndex { $0.id == selected?.id } ?? 0
        chosen = options[(index + amount + options.count) % options.count].id
    }
    private func narrow() {
        if section != nil { section = nil } else { section = selected?.section ?? .conversations }
        chosen = nil
    }
    private func searchRemote() async {
        chosen = nil; remotePosts = []; remoteFiles = []; searching = false; errorText = nil
        let q = query
        guard !q.commandsOnly, !q.serverTerms.isEmpty || !q.fileTerms.isEmpty, let client = store.client else { return }
        searching = true
        do {
            try await Task.sleep(for: .milliseconds(220))
            async let searchPosts = q.serverTerms.isEmpty ? [] : client.searchMessages(q.serverTerms)
            async let searchFiles = q.fileTerms.isEmpty ? [] : store.attachments.search(q.fileTerms)
            do {
                let posts = try await searchPosts
                try Task.checkCancellation()
                remotePosts = posts
                await store.resolveAuthors(posts)
            } catch { if !Task.isCancelled { errorText = error.localizedDescription } }
            let files = try await searchFiles
            try Task.checkCancellation()
            remoteFiles = Set(files.map(\.id))
        } catch { if !Task.isCancelled { errorText = error.localizedDescription } }
        if !Task.isCancelled { searching = false }
    }
}

// A field editor owns the keyboard while this palette is open. Only intercept
// palette shortcuts in this field's window; normal text editing stays native.
private struct PaletteField: NSViewRepresentable {
    @Binding var text: String
    var activate: (OpenLocation) -> Void
    var move: (Int) -> Void
    var nextSection: () -> Void
    var escape: () -> Void
    var preview: () -> Bool

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: PaletteField
        var monitor: Any?
        weak var field: NSTextField?
        init(_ owner: PaletteField) { self.owner = owner }
        func controlTextDidChange(_ obj: Notification) { if let field { owner.text = field.stringValue } }
        func attach(to field: NSTextField) {
            self.field = field
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let field = self.field, let window = field.window, event.window === window,
                      window.firstResponder === field.currentEditor(), !event.isARepeat || [125,126].contains(event.keyCode) else { return event }
                switch event.keyCode {
                case 125: self.owner.move(1)
                case 126: self.owner.move(-1)
                case 36, 76:
                    self.owner.activate(event.modifierFlags.contains(.command) ? .window : (event.modifierFlags.contains(.option) ? .beside : .current))
                case 48: self.owner.nextSection()
                case 53: self.owner.escape()
                case 49: if !self.owner.preview() { return event }
                default: return event
                }
                return nil
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.font = .systemFont(ofSize: 17); field.placeholderString = "Jump to a conversation, file, or message"
        field.setAccessibilityLabel("Jump to"); field.delegate = context.coordinator
        context.coordinator.attach(to: field)
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.owner = self
        if field.stringValue != text { field.stringValue = text }
    }
    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor); coordinator.monitor = nil }
    }
}
