import AppKit
import MFlowCore
import SwiftUI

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

extension MMCustomStatus {
    var symbol: String {
        if emoji.isEmpty { return "💬" }
        if emoji.count == 1 { return emoji }
        return EmojiSearch.unicode(for: emoji) ?? ":\(emoji):"
    }
    var summary: String { text.isEmpty ? symbol : symbol + " " + text }
    var tooltip: String {
        guard let expiresAt else { return summary }
        return summary + "\n" + String(localized: "Until \(expiresAt.formatted(date: .abbreviated, time: .shortened))")
    }
}

extension View {
    // Direct messages have separate hover targets for the profile and status.
    @ViewBuilder func conversationHelp(_ text: Text, partner: String?) -> some View {
        if partner == nil { self.help(text) } else { self }
    }
}

struct CustomStatusBadge: View {
    let person: MMUser?
    @Environment(EmojiStore.self) private var emoji: EmojiStore?

    var body: some View {
        if let status = person?.customStatus {
            Group {
                if status.symbol.hasPrefix(":"), let artwork = emoji?.artwork(named: status.emoji) {
                    EmojiImage(artwork: artwork).frame(width: 15, height: 15)
                } else {
                    Text(verbatim: status.symbol).lineLimit(1).font(.callout)
                }
            }
            .help(status.tooltip).accessibilityLabel(status.tooltip)
        }
    }
}

private struct ProfileCard: View {
    let person: MMUser

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                WorkspaceAvatar(name: person.displayName, id: person.id, size: 48, user: person.id)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: person.displayName).font(.headline)
                    Text(verbatim: "@" + person.username).foregroundStyle(.secondary)
                }
            }
            if let status = person.customStatus { Text(verbatim: status.summary) }
            if person.isBot == true { Label("Bot", systemImage: "cpu") }
            else if person.roles?.contains("system_admin") == true { Label("System admin", systemImage: "person.badge.key") }
            else if person.roles?.contains("system_guest") == true { Label("Guest", systemImage: "person") }
            if let nickname = person.nickname, !nickname.isEmpty, nickname != person.displayName {
                Label(nickname, systemImage: "person.text.rectangle")
            }
            if let position = person.position, !position.isEmpty { Label(position, systemImage: "briefcase") }
            if let email = person.email, !email.isEmpty { Label(email, systemImage: "envelope") }
            if let zone = person.localTimeZone {
                Divider()
                TimelineView(.everyMinute) { context in
                    Label {
                        Text(context.date, format: .dateTime.weekday().hour().minute().timeZone(.specificName(.short)))
                            .environment(\.timeZone, zone)
                    } icon: { Image(systemName: "clock") }
                }
                Text(verbatim: zone.identifier.replacingOccurrences(of: "_", with: " "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout).padding(16).frame(width: 288, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: .rect(cornerRadius: 14))
    }
}

/// A non-interactive child panel keeps the pointer and first click on the name,
/// including when the name sits inside a row with its own click action.
@MainActor
final class ProfileHover {
    private var task: Task<Void, Never>?
    private var panel: NSPanel?

    func dismiss() {
        task?.cancel()
        task = nil
        if let panel { panel.parent?.removeChildWindow(panel) }
        panel?.orderOut(nil)
        panel = nil
    }

    func show(_ reference: MessageReference, store: ChatStore, anchor: NSView, rect: CGRect) {
        task = Task { [weak self, weak anchor] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let client = store.client,
                  let cached = try? await store.profile(for: reference), !Task.isCancelled else { return }
            let person = await store.refreshedProfile(cached)
            guard !Task.isCancelled, store.client === client, let self, let anchor,
                  let window = anchor.window, let screen = window.screen else { return }
            let view = NSHostingView(rootView: ProfileCard(person: person).environment(store.avatars))
            let size = view.fittingSize
            let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
            let name = window.convertToScreen(anchor.convert(rect, to: nil))
            let x = min(max(bounds.minX, name.minX), bounds.maxX - size.width)
            let below = name.minY - size.height - 6
            let y = below < bounds.minY ? name.maxY + 6 : below
            let panel = NSPanel(contentRect: NSRect(origin: CGPoint(x: x, y: y), size: size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.hidesOnDeactivate = true
            panel.ignoresMouseEvents = true
            panel.contentView = view
            window.addChildWindow(panel, ordered: .above)
            self.panel = panel
        }
    }
}

struct AccountStatusButton: View {
    let store: ChatStore
    let user: MMUser
    @Binding var editing: Bool

    var body: some View {
        Button { editing = true } label: {
            WorkspaceAvatar(name: user.displayName, id: user.id, size: 26, user: user.id)
                .overlay(alignment: .bottomTrailing) { PresenceDot(store: store, userID: user.id) }
        }
        .buttonStyle(.plain)
        .help("Set your status")
        .accessibilityLabel("Set your status")
        .disabled(store.isOffline || store.client == nil)
        .popover(isPresented: $editing) {
            AccountStatusEditor(store: store, user: user)
                .environment(store.emoji)
        }
    }
}

private struct AccountStatusEditor: View {
    let store: ChatStore
    let user: MMUser
    @Environment(\.dismiss) private var dismiss
    @State private var emoji: String
    @State private var message: String
    @State private var expires: Bool
    @State private var expiration: Date
    @AppStorage private var presetData: Data
    @State private var editingPreset: StatusPreset?

    private var presets: [StatusPreset] {
        (try? JSONDecoder().decode([StatusPreset].self, from: presetData)) ?? StatusPreset.defaults
    }
    @State private var saving = false
    @State private var failure: String?

    init(store: ChatStore, user: MMUser) {
        self.store = store
        self.user = user
        _presetData = AppStorage(wrappedValue: Data(), "statusPresets." + (store.localAccount ?? user.id))
        let status = user.customStatus
        _emoji = State(initialValue: status?.emoji ?? "")
        _message = State(initialValue: status?.text ?? "")
        _expires = State(initialValue: status?.expiresAt != nil)
        _expiration = State(initialValue: status?.expiresAt ?? .now.addingTimeInterval(3600))
    }

    var body: some View {
        if let editingPreset {
            StatusPresetEditor(preset: editingPreset, catalog: store.emoji,
                               existing: presets.contains { $0.id == editingPreset.id }) { updated in
                var list = presets
                if let index = list.firstIndex(where: { $0.id == editingPreset.id }) {
                    if let updated { list[index] = updated }
                    else { list.remove(at: index) }
                } else if let updated {
                    list.append(updated)
                }
                presetData = try JSONEncoder().encode(list)
                self.editingPreset = nil
            } cancel: {
                self.editingPreset = nil
            }
        } else {
            statusForm
        }
    }

    private var statusForm: some View {
        let draft = MMCustomStatus(emoji: emoji, text: message, expiresAt: expires ? expiration : nil)
        let count = draft.text.unicodeScalars.count
        return VStack(alignment: .leading, spacing: 12) {
            if let client = store.client {
                let entry = store.presence.entry(for: user.id, using: client)
                Menu {
                    ForEach([MMPresence.online, .away, .dnd, .offline], id: \.self) { status in
                        Button {
                            perform { try await store.setPresence(status) }
                        } label: {
                            if entry.status == status { Label(status.label, systemImage: "checkmark") }
                            else { Text(status.label) }
                        }
                    }
                } label: {
                    HStack {
                        PresenceDot(store: store, userID: user.id)
                        Text(entry.status?.label ?? "Set availability")
                        Spacer()
                    }
                }.accessibilityLabel("Availability")
            }
            Divider()
            HStack {
                Text("Custom status").font(.headline)
                Spacer()
                Menu("Presets") {
                    ForEach(presets) { preset in
                        Button(preset.title) {
                            let status = preset.status()
                            emoji = status.emoji
                            message = status.text
                            expires = status.expiresAt != nil
                            expiration = status.expiresAt ?? .now.addingTimeInterval(3600)
                            failure = nil
                        }
                    }
                    Divider()
                    Button("New Preset…") {
                        editingPreset = StatusPreset(name: "", emoji: emoji, message: message,
                                                     duration: expires ? .today : .never)
                    }
                    if !presets.isEmpty {
                        Menu("Edit Preset") {
                            ForEach(presets) { preset in
                                Button(preset.title) { editingPreset = preset }
                            }
                        }
                    }
                }.fixedSize()
            }
            StatusFields(emoji: $emoji, message: $message, catalog: store.emoji)
            if count > 100 { Text("Status is too long (\(count)/100)").foregroundStyle(.red) }
            Toggle("Clear automatically", isOn: $expires)
            if expires {
                DatePicker("Clear at", selection: $expiration, in: Date.now...)
            }
            if let failure { Text(verbatim: failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if user.customStatus != nil {
                    Button("Clear status") { save(nil) }
                }
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled((emoji.isEmpty && draft.text.isEmpty) || count > 100 || draft == user.customStatus ||
                              (expires && expiration <= .now))
            }
        }
        .padding(16).frame(width: 330)
        .disabled(saving || store.isOffline)
    }

    private func save(_ status: MMCustomStatus?) {
        perform {
            try await store.setCustomStatus(status)
            dismiss()
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do { try await action() }
            catch { failure = error.localizedDescription }
        }
    }
}

private struct StatusFields: View {
    @Binding var emoji: String
    @Binding var message: String
    let catalog: EmojiStore
    @State private var choosingEmoji = false

    var body: some View {
        HStack {
            Button { choosingEmoji = true } label: {
                if emoji.isEmpty { Image(systemName: "face.smiling") }
                else { EmojiGlyph(name: emoji, size: 18, store: catalog) }
            }
            .accessibilityLabel("Choose emoji")
            .popover(isPresented: $choosingEmoji) {
                EmojiChooser { emoji = $0; choosingEmoji = false }
            }
            TextField("What’s your status?", text: $message)
            if !emoji.isEmpty {
                Button("Remove emoji", systemImage: "xmark.circle.fill") { emoji = "" }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove emoji")
            }
        }
    }
}

struct StatusPreset: Codable, Identifiable, Equatable {
    enum Duration: String, Codable {
        case today, oneHour, fourHours, never
    }

    var id = UUID()
    var name: String
    var emoji: String
    var message: String
    var duration: Duration

    static let defaults = [
        StatusPreset(name: "Telework today", emoji: "house", message: "Telework today", duration: .today),
        StatusPreset(name: "Vacation today", emoji: "palm_tree", message: "Vacation today", duration: .today)
    ]

    var title: String {
        guard !emoji.isEmpty else { return name }
        return EmojiSearch.insertion(for: emoji) + " " + name
    }

    func status(now: Date = .now, calendar: Calendar = .current) -> MMCustomStatus {
        let expiration: Date? = switch duration {
        case .today: calendar.dateInterval(of: .day, for: now)?.end
        case .oneHour: now.addingTimeInterval(3600)
        case .fourHours: now.addingTimeInterval(14400)
        case .never: nil
        }
        return MMCustomStatus(emoji: emoji, text: message, expiresAt: expiration)
    }
}

private struct StatusPresetEditor: View {
    @State var preset: StatusPreset
    let catalog: EmojiStore
    let existing: Bool
    let commit: (StatusPreset?) throws -> Void
    let cancel: () -> Void
    @State private var failure: String?

    var body: some View {
        let name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = preset.message.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 12) {
            Text(existing ? "Edit preset" : "New preset").font(.headline)
            TextField("Preset name", text: $preset.name)
            StatusFields(emoji: $preset.emoji, message: $preset.message, catalog: catalog)
            if text.unicodeScalars.count > 100 { Text("Use at most 100 characters.").foregroundStyle(.red) }
            Picker("Clear", selection: $preset.duration) {
                Text("At the end of the day").tag(StatusPreset.Duration.today)
                Text("After 1 hour").tag(StatusPreset.Duration.oneHour)
                Text("After 4 hours").tag(StatusPreset.Duration.fourHours)
                Text("Never").tag(StatusPreset.Duration.never)
            }
            if let failure { Text(verbatim: failure).foregroundStyle(.red) }
            HStack {
                if existing { Button("Delete", role: .destructive) { save(nil) } }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Save Preset") {
                    preset.name = name
                    preset.message = text
                    save(preset)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || (text.isEmpty && preset.emoji.isEmpty) || text.unicodeScalars.count > 100)
            }
        }
        .padding(16).frame(width: 330)
    }

    private func save(_ value: StatusPreset?) {
        do { try commit(value) }
        catch { failure = error.localizedDescription }
    }
}
