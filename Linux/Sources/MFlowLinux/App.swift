import CGtk
import Foundation
import MFlowChat
import MFlowCore

@main
final class App {
    static let shared = App()
    static let identifier = "com.paulgessinger.MFlow.Devel"

    private let application: UnsafeMutablePointer<AdwApplication>
    private var window: Widget!
    /// Where each window shows short messages.
    private var toasts: [OpaquePointer: Widget] = [:]
    private var workspace: Workspace?
    private var signIn: SignInPage?
    private(set) lazy var menu: UnsafeMutablePointer<GMenuModel> = {
        let menu = g_menu_new()!
        for entries in [[("Notifications", "app.notifications"), ("Keep Running in Background", "app.background"), ("Icon Next to the Clock", "app.tray"), ("Moving Emojis and GIFs", "app.animations")],
                        [("Sign Out…", "app.sign-out"), ("About MFlow", "app.about"), ("Quit", "app.quit")]] {
            let section = g_menu_new()!
            for (title, action) in entries { g_menu_append(section, title, action) }
            g_menu_append_section(menu, nil, cast(section))
            g_object_unref(cast(section).address)
        }
        return cast(menu)
    }()
    private let usesSample = SessionStore.isSample
    private lazy var desktop = Desktop(application: application, logo: Self.data("../Packaging/AppIcon/MFlow.png"))

    private init() {
        var isSeparate = usesSample
        #if DEBUG
        // Clicks on notifications only reach the one program that owns the app's name.
        let environment = ProcessInfo.processInfo.environment
        if environment["MFLOW_PREVIEW"] != nil { isSeparate = environment["MFLOW_UNIQUE"] == nil }
        #endif
        // The sample workspace is a separate program that may run next to the real one (G_APPLICATION_NON_UNIQUE).
        application = adw_application_new(Self.identifier, GApplicationFlags(rawValue: isSeparate ? 1 << 5 : 0))
    }

    static func main() {
        // Swift's main queue, and with it every main-actor task, runs inside GTK's event loop.
        g_unix_fd_add(_dispatch_get_main_queue_handle_4CF(), G_IO_IN, { descriptor, _, _ in
            var count: UInt64 = 0
            _ = read(descriptor, &count, MemoryLayout<UInt64>.size)
            _dispatch_main_queue_callback_4CF(nil)
            return 1
        }, nil)
        // Panels find the app that a window belongs to by this name.
        g_set_prgname(identifier)
        let app = shared
        connect(app.application, "activate") { app.activate() }
        exit(g_application_run(cast(app.application), 0, nil))
    }

    private func activate() {
        if window != nil { present(); return }
        Style.install()
        window = makeWindow(adw_spinner_new(), width: 1180, height: 780)
        gtk_window_set_title(cast(window), "MFlow")
        connect(window, "notify::is-active") { [weak self] in self?.updateActivity() }
        // MFlow keeps running for new messages, and for conversations in their own windows. Starting it again brings this window back.
        connect(window, "close-request") { [weak self] arguments in
            guard let self, let workspace = self.workspace, SessionStore.staysInBackground || workspace.hasWindows else { arguments.reply(false); return }
            self.putAway()
            arguments.reply(true)
        }
        addSetting("notifications", SessionStore.showsNotifications) { [weak self] in
            SessionStore.showsNotifications = $0
            if !$0 { self?.desktop.withdrawAll() }
        }
        addSetting("background", SessionStore.staysInBackground) { SessionStore.staysInBackground = $0 }
        addSetting("animations", SessionStore.playsAnimations) { SessionStore.playsAnimations = $0; Animation.isEnabled = $0 }
        addSetting("tray", SessionStore.showsTrayIcon) { [weak self] in SessionStore.showsTrayIcon = $0; self?.showTray($0) }
        showTray(SessionStore.showsTrayIcon)
        addAction("sign-out", []) { [weak self] in self?.confirmSignOut() }
        addAction("about", []) { [weak self] in self?.showAbout() }
        addAction("find", ["<Control>k"]) { [weak self] in self?.workspace?.focusFilter() }
        addAction("teams", ["<Control><Shift>t"]) { [weak self] in self?.workspace?.chooseTeam() }
        addAction("all-teams", ["<Control>0"]) { [weak self] in self?.workspace?.showTeam("") }
        addAction("search", ["<Control>f"]) { [weak self] in self?.workspace?.searchHere() }
        addAction("search-all", ["<Control><Shift>f"]) { [weak self] in self?.workspace?.showSearch("") }
        addAction("inbox", ["<Control>i"]) { [weak self] in self?.workspace?.showInbox() }
        addAction("quit", ["<Control>q"]) { [weak self] in self?.quit() }
        desktop.onOpen = { [weak self] post in
            guard let self, let workspace = self.workspace else { return }
            let root = post.rootID.isEmpty ? post.id : post.rootID
            if !workspace.hasWindow(for: root, of: post.channelID) { self.present() }
            workspace.showMessage(post.id, in: root, of: post.channelID)
        }
        addAction("mark-read") { [weak self] in self?.workspace?.model.markInboxRead($0) }
        addAction("read-conversation") { [weak self] in self?.workspace?.model.markConversationRead($0) }
        addAction("new-window", ["<Control><Shift>o"]) { [weak self] in self?.workspace?.openConversationInWindow() }
        addAction("close", ["<Control>w"]) { [weak self] in if let self { gtk_window_close(gtk_application_get_active_window(cast(self.application))) } }
        addAction("open-window") { [weak self] in self?.workspace?.openWindow($0, nil) }
        addAction("favorite") { [weak self] in if let self { self.workspace?.shared.toggleFavorite($0, over: self.window) } }
        gtk_window_present(cast(window))
        if usesSample {
            openWorkspace(SampleService(history: Int(ProcessInfo.processInfo.environment["MFLOW_HISTORY"] ?? "") ?? 0, picture: Self.data("../Packaging/AppIcon/MFlow.png")), gifs: SampleGIFs())
            runPreview()
            return
        }
        #if DEBUG
        if CommandLine.arguments.contains("--sign-in") { showSignIn(); runPreview(); return }
        #endif
        Task {
            if let saved = await SessionStore.load(), let client = try? MattermostClient(server: saved.server, token: saved.token) {
                openWorkspace(client, gifs: GiphySource(server: saved.server, token: saved.token))
            } else { showSignIn() }
        }
    }

    private func runPreview() {
        #if DEBUG
        if let script = ProcessInfo.processInfo.environment["MFLOW_PREVIEW"] { Preview(window: window, workspace: workspace, signIn: signIn).run(script) }
        #endif
    }

    /// Files installed with the app, or found next to the sources while developing.
    private static func data(_ name: String) -> URL {
        let file = URL(filePath: name).lastPathComponent
        let installed = URL(filePath: "/app/share/mflow").appending(path: file)
        if FileManager.default.fileExists(atPath: installed.path) { return installed }
        return URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").appending(path: name).standardizedFileURL
    }

    private func addAction(_ name: String, _ keys: [String], _ body: @escaping () -> Void) {
        let action = g_simple_action_new(name, nil)!
        connect(action, "activate", body)
        g_action_map_add_action(cast(application), cast(action))
        var accelerators: [UnsafePointer<CChar>?] = keys.map { UnsafePointer(g_intern_string($0)) } + [nil]
        gtk_application_set_accels_for_action(cast(application), "app." + name, &accelerators)
    }

    /// A switch in the main menu.
    private func addSetting(_ name: String, _ isOn: Bool, _ change: @escaping (Bool) -> Void) {
        let action = g_simple_action_new_stateful(name, nil, g_variant_new_boolean(isOn ? 1 : 0))!
        connect(action, "change-state") { arguments in
            guard let value = g_value_get_variant(arguments.values + 1) else { return }
            g_simple_action_set_state(action, value)
            change(g_variant_get_boolean(value) != 0)
        }
        g_action_map_add_action(cast(application), cast(action))
    }

    /// Brings the main window to the front.
    func present() { mflow_window_present(cast(window)) }

    /// Takes the main window away while MFlow keeps running. A minimized one stays in the panel's list of windows.
    /// Other desktops than those on X11 may have no place for it.
    private func putAway() {
        if mflow_is_x11() != 0, SessionStore.staysInBackground { gtk_window_minimize(cast(window)) } else { gtk_widget_set_visible(window, 0) }
    }

    private func showTray(_ isShown: Bool) {
        desktop.setTray(isShown) { [weak self] entry in
            guard let self else { return }
            switch entry {
            case .open: if gtk_window_is_active(cast(self.window)) != 0 { self.putAway() } else { self.present() }
            case .inbox: self.present(); self.workspace?.showInbox()
            case .separator: break
            case .quit: self.quit()
            }
        }
    }

    func showCount(_ count: Int) { gtk_window_set_title(cast(window), count > 0 ? "(\(count)) MFlow" : "MFlow") }

    private func quit() {
        // Nobody could answer clicks on them any more.
        desktop.withdrawAll()
        desktop.setTray(false) { _ in }
        g_application_quit(cast(application))
    }

    /// An action about one conversation or message, given by its ID.
    private func addAction(_ name: String, _ body: @escaping (String) -> Void) {
        let type = g_variant_type_new("s")
        defer { g_variant_type_free(type) }
        let action = g_simple_action_new(name, type)!
        connect(action, "activate") { arguments in
            if let value = g_value_get_variant(arguments.values + 1), let text = g_variant_get_string(value, nil) { body(String(cString: text)) }
        }
        g_action_map_add_action(cast(application), cast(action))
    }

    func makeWindow(_ child: Widget, width: Int32, height: Int32) -> Widget {
        let window = adw_application_window_new(cast(application))!
        gtk_window_set_default_size(cast(window), width, height)
        gtk_widget_set_size_request(window, 360, 400)
        let overlay = adw_toast_overlay_new()!
        adw_toast_overlay_set_child(cast(overlay), child)
        adw_application_window_set_content(cast(window), overlay)
        let key: OpaquePointer = cast(window)
        toasts[key] = overlay
        connect(window, "destroy") { [weak self] in self?.toasts[key] = nil }
        desktop.add(window)
        return window
    }

    private func show(_ child: Widget?) { if let overlay = toasts[cast(window)] { adw_toast_overlay_set_child(cast(overlay), child) } }

    /// A short message in the window that is being used.
    func toast(_ message: String) {
        let active = gtk_application_get_active_window(cast(application)).flatMap { toasts[cast($0)] }
        guard let overlay = active ?? toasts[cast(window)] else { return }
        adw_toast_overlay_add_toast(cast(overlay), adw_toast_new(MessageText.escape(message)))
    }

    private func updateActivity() { workspace?.isActive = gtk_window_is_active(cast(window)) != 0 }

    // MARK: - Session

    private func showSignIn(_ message: String? = nil) {
        workspace?.close()
        workspace = nil
        signIn = SignInPage(window: window, message: message) { [weak self] server, token in self?.signedIn(server, token) }
        show(signIn!.widget)
        gtk_window_present(cast(window))
    }

    private func signedIn(_ server: URL, _ token: String) {
        do {
            openWorkspace(try MattermostClient(server: server, token: token), gifs: GiphySource(server: server, token: token))
            Task {
                if await !SessionStore.save(SavedSession(server: server, token: token)) {
                    toast("The keyring is unavailable, so you will need to sign in again next time")
                }
            }
        } catch { showSignIn(ErrorText.describe(error)) }
    }

    private func openWorkspace(_ service: any ChatService, gifs: any GIFSource) {
        signIn = nil
        let table = (try? String(contentsOf: Self.data("../Mac/StandardEmoji.tsv"), encoding: .utf8)) ?? ""
        let workspace = Workspace(service: service, gifs: gifs, emoji: EmojiTable(table), desktop: desktop)
        self.workspace = workspace
        workspace.model.onSessionExpired = { [weak self] in
            Task {
                await SessionStore.clear()
                self?.showSignIn("Your session has expired. Sign in again.")
            }
        }
        workspace.onWindowClosed = { [weak self] in
            guard let self, self.workspace?.hasWindows == false, gtk_widget_get_visible(self.window) == 0 else { return }
            if !SessionStore.staysInBackground { self.quit() }
        }
        workspace.addBreakpoints(to: window)
        show(workspace.widget)
        updateActivity()
    }

    private func confirmSignOut() {
        guard let workspace else { return }
        let dialog = adw_alert_dialog_new("Sign out?", "This ends your session and removes downloaded files from this computer. Unsent text is lost.")!
        adw_alert_dialog_add_response(cast(dialog), "cancel", "Cancel")
        adw_alert_dialog_add_response(cast(dialog), "sign-out", "Sign Out")
        adw_alert_dialog_set_response_appearance(cast(dialog), "sign-out", ADW_RESPONSE_DESTRUCTIVE)
        connect(dialog, "response") { [weak self] arguments in
            guard arguments.string(1) == "sign-out" else { return }
            let service = workspace.model.service
            Task {
                await SessionStore.clear()
                var message: String?
                do { try await service.logout() }
                catch { message = "Signed out here, but the server could not be told. You can end the session in Mattermost's security settings." }
                self?.showSignIn(message)
            }
        }
        adw_dialog_present(cast(dialog), window)
    }

    private func showAbout() {
        let about = adw_about_dialog_new()!
        adw_about_dialog_set_application_name(cast(about), "MFlow")
        adw_about_dialog_set_application_icon(cast(about), Self.identifier)
        adw_about_dialog_set_developer_name(cast(about), "Paul Gessinger and contributors")
        adw_about_dialog_set_version(cast(about), "Linux preview")
        adw_about_dialog_set_comments(cast(about), "An independent client for Mattermost. Not affiliated with Mattermost, Inc. or CERN.")
        adw_about_dialog_set_website(cast(about), "https://github.com/paulgessinger/mflow")
        adw_about_dialog_set_license_type(cast(about), GTK_LICENSE_MIT_X11)
        adw_dialog_present(cast(about), window)
    }
}
