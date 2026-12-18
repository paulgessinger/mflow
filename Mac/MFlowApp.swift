import AppKit
import CoreSpotlight
import MFlowCore
import SwiftUI

@main
@MainActor
enum MFlowLaunch {
    static func main() {
        guard isTranslocated(Bundle.main.bundleURL) else {
            MFlowApp.main()
            return
        }

        NSApplication.shared.activate()
        let alert = NSAlert()
        alert.messageText = "Move MFlow to Applications"
        alert.informativeText = "macOS is running MFlow from a temporary location that can disappear while the app is open. Quit MFlow, drag it to Applications in Finder, then open it from there."
        alert.addButton(withTitle: "Quit")
        alert.runModal()
    }

    // Match the system mount layout, so ordinary builds can run from any directory.
    nonisolated static func isTranslocated(_ bundle: URL) -> Bool {
        let mount = bundle.deletingLastPathComponent().deletingLastPathComponent()
        return mount.deletingLastPathComponent().lastPathComponent == "AppTranslocation"
            && UUID(uuidString: mount.lastPathComponent) != nil
            && bundle.deletingLastPathComponent().lastPathComponent == "d"
    }
}

@MainActor
struct MFlowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = ChatStore(disk: WorkspaceDisk())
    @State private var integration = WorkspaceIntegration.shared
    @State private var updates = UpdateCheck.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        workspaceWindows
            .commands {
                CommandGroup(after: .appInfo) {
                    Button("Check for Updates…") { updates.check() }
                        .disabled(!updates.canCheck)
                    Button("What’s New…") { openWindow(id: "release-notes") }
                }
                CommandGroup(after: .newItem) {
                    Button("New Direct Message") {
                        openWindow(id: "inbox")
                        NotificationCenter.default.post(name: .mflowCompose, object: nil)
                    }.keyboardShortcut("n")
                    .disabled(store.user == nil)
                    Button("New Channel…") {
                        openWindow(id: "inbox")
                        NotificationCenter.default.post(name: .mflowNewChannel, object: nil)
                    }.disabled(store.user == nil)
                    Button("New Conversation Window…") {
                        openWindow(id: "conversation")
                    }
                    .keyboardShortcut("n", modifiers: [.command, .option])
                    .disabled(store.user == nil)
                }
                CommandGroup(after: .sidebar) {
                    Button("Threads") { go(.threads) }.keyboardShortcut("2")
                    Button("Files") { if store.user != nil { integration.reveal(.files) } }.keyboardShortcut("3")
                    Button("Saved") { go(.saved) }.keyboardShortcut("4")
                    Button("Drafts") { go(.drafts) }.keyboardShortcut("5")
                    Divider()
                    TeamReadMenu(store: store)
                }
                CommandGroup(after: .appSettings) {
                    Button("Sign Out…") {
                        openWindow(id: "inbox")
                        NotificationCenter.default.post(name: .mflowSignOut, object: nil)
                    }.disabled(store.user == nil)
                }
            }
        Window("What’s New in MFlow", id: "release-notes") { ReleaseHistoryView() }
            .defaultSize(width: 560, height: 600)
        Settings { InboxSettingsView(workspace: store) }
    }

    private func go(_ destination: WorkspaceDestination) {
        guard store.user != nil else { return }
        openWindow(id: "inbox")
        store.navigate(destination)
    }

    @SceneBuilder private var workspaceWindows: some Scene {
        Window("MFlow", id: "inbox") {
            WorkspaceRoot(store: store, integration: integration)
                .background { WorkspaceWindowAnchor(main: true) }
                .modifier(WorkspaceStartup(store: store, integration: integration))
                .onOpenURL { integration.handle($0) }
                .onContinueUserActivity("com.apple.corespotlightitem") { activity in
                    if let key = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String, let url = URL(string: key) {
                        integration.handle(url)
                    }
                }
        }
        .defaultSize(width: 1240, height: 790)
        .defaultLaunchBehavior(.presented)
        WindowGroup("Conversation", id: "conversation", for: JumpRoute.self) { route in
            ConversationWindow(store: store, route: route)
                .frame(minWidth: 440, minHeight: 420)
                .modifier(WorkspaceStartup(store: store, integration: integration))
        }
        .defaultSize(width: 880, height: 690)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }
}

private struct ConversationWindow: View {
    let store: ChatStore
    @Binding var route: JumpRoute?
    @State private var ready = false

    var body: some View {
        ZStack {
            if ready || route != nil {
                if store.user != nil {
                    WorkspaceSecondaryView(store: store, route: route ?? .inbox, windowRoute: $route)
                        .attachmentPreview(store.attachments)
                        .environment(store.avatars)
                        .environment(store.emoji)
                } else { SignInView(store: store) }
            } else { Color.clear }
        }
        .background {
            WorkspaceWindowAnchor(route: route) { restored in
                if route == nil { route = restored }
                ready = true
            }
        }
    }
}

extension WorkspaceTeam {
    var markReadCommandTitle: String { "Mark \(name) as Read…" }
}

private struct TeamReadMenu: View {
    let store: ChatStore

    var body: some View {
        let teams = store.workspaceTeams
        Group {
            if teams.count == 1, let team = teams.first {
                Button(team.markReadCommandTitle) { store.requestTeamRead(team) }
            } else {
                Menu("Mark Team as Read") {
                    ForEach(teams, id: \.id) { team in
                        Button("\(team.name)…") { store.requestTeamRead(team) }
                    }
                }
            }
        }
        .disabled(teams.isEmpty || store.isOffline || store.markingTeamRead)
    }
}

private struct WorkspaceStartup: ViewModifier {
    let store: ChatStore
    let integration: WorkspaceIntegration
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            guard NSClassFromString("XCTestCase") == nil, !ProcessInfo.processInfo.environment.keys.contains("XCTestConfigurationFilePath") else { return }
            integration.openInbox = { openWindow(id: "inbox") }
            integration.start(store: store)
            UpdateCheck.shared.start()
            Task {
                await store.start()
                guard !store.isRestoring, let account = store.localAccount else { return }
                // Open a separate scene per saved frame, even for duplicate destinations.
                WorkspaceWindows.shared.restore(account: account) { openWindow(id: "conversation") }
            }
        }
    }
}

private struct WorkspaceRoot: View {
    let store: ChatStore
    @Bindable var integration: WorkspaceIntegration

    var body: some View {
        Group {
            if store.user == nil { SignInView(store: store) }
            else { ConversationView(store: store, requestedRoute: $integration.pendingRoute) }
        }
        .frame(minWidth: 720, minHeight: 480)
        .attachmentPreview(store.attachments)
        .environment(store.avatars)
        .environment(store.emoji)
        .task(id: store.selectionVersion) { if store.selectedID != nil { await store.reloadPosts() } }
        .sheet(isPresented: Binding(get: { integration.showShare && store.user != nil },
                                    set: { integration.showShare = $0 })) {
            DockShareSheet(store: store, integration: integration)
        }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        guard let store = WorkspaceIntegration.shared.store else { return }
        if let account = store.localAccount { WorkspaceWindows.shared.save(account: account) }
        try? store.saveNow()
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty { WorkspaceIntegration.shared.presentShare(files) }
        for url in urls where !url.isFileURL { WorkspaceIntegration.shared.handle(url) }
    }
}
