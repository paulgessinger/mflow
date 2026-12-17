import CGtk
import Foundation
import FoundationNetworking
import MFlowChat
import MFlowCore

/// Asks for a server, then signs in through its single sign-on page.
final class SignInPage {
    let widget: Widget
    private let window: Widget
    private let entry = adw_entry_row_new()!
    private let choices = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8)!
    private let status = label("", "dimmed").aligned(GTK_ALIGN_CENTER)
    private let next: Widget
    private let onToken: (URL, String) -> Void
    private var work: Task<Void, Never>?
    private var dialog: WebSignIn?

    init(window: Widget, message: String?, onToken: @escaping (URL, String) -> Void) {
        self.window = window
        self.onToken = onToken
        let page = adw_status_page_new()!
        widget = adw_toolbar_view_new()!
        next = gtk_button_new_with_label("Continue")!
        next.styled(["suggested-action", "pill"]).aligned(GTK_ALIGN_CENTER)

        adw_preferences_row_set_title(cast(entry), "Mattermost server")
        gtk_editable_set_text(cast(entry), SessionStore.lastServer)
        let list = gtk_list_box_new()!.styled(["boxed-list"])
        gtk_list_box_set_selection_mode(cast(list), GTK_SELECTION_NONE)
        gtk_list_box_append(cast(list), entry)
        gtk_label_set_wrap(cast(status), 1)
        gtk_label_set_justify(cast(status), GTK_JUSTIFY_CENTER)
        gtk_label_set_text(cast(status), message ?? "For example chat.example.com")

        let form = vertical(list, status, next, choices, spacing: 18)
        let clamp = adw_clamp_new()!
        adw_clamp_set_maximum_size(cast(clamp), 380)
        adw_clamp_set_child(cast(clamp), form)
        adw_status_page_set_icon_name(cast(page), App.identifier)
        adw_status_page_set_title(cast(page), "Welcome to MFlow")
        adw_status_page_set_child(cast(page), clamp)
        adw_toolbar_view_add_top_bar(cast(widget), adw_header_bar_new())
        adw_toolbar_view_set_content(cast(widget), page)

        connect(next, "clicked") { [weak self] in self?.findProviders() }
        connect(entry, "changed") { [weak self] in self?.serverChanged() }
        connect(entry, "entry-activated") { [weak self] in self?.findProviders() }
    }

    private func show(_ message: String, isError: Bool = false) {
        gtk_label_set_text(cast(status), message)
        if isError { gtk_widget_add_css_class(status, "error") } else { gtk_widget_remove_css_class(status, "error") }
    }

    /// A different server needs its own list of sign-in methods.
    private func serverChanged() {
        work?.cancel()
        clearChoices()
        gtk_widget_set_visible(next, 1)
        show("For example chat.example.com")
    }

    private func clearChoices() { while let child = gtk_widget_get_first_child(choices) { gtk_box_remove(cast(choices), child) } }

    #if DEBUG
    func preview(server: String) { gtk_editable_set_text(cast(entry), server); findProviders() }
    func previewPage(_ html: String) { dialog?.previewPage(html) }
    var previewStatus: String { String(cString: gtk_label_get_text(cast(status))) }
    func preview(choice: String) {
        guard let server = DesktopLogin.serverURL(String(cString: gtk_editable_get_text(cast(entry)))),
              let option = DesktopLogin.Option.manual.first(where: { $0.label == choice }) else { return }
        signIn(server, option)
    }
    #endif

    private func findProviders() {
        guard let server = DesktopLogin.serverURL(String(cString: gtk_editable_get_text(cast(entry)))) else {
            show("Enter the address of your Mattermost server.", isError: true)
            return
        }
        work?.cancel()
        clearChoices()
        show("Looking up \(server.host ?? "")…")
        work = Task {
            var found: [DesktopLogin.Option]?
            do { found = try await DesktopLogin.providers(for: server) }
            catch let error as URLError where !Task.isCancelled { show(ErrorText.describe(error), isError: true); return }
            catch {}
            guard !Task.isCancelled else { return }
            if let found, found.count == 1 { signIn(server, found[0]); return }
            gtk_widget_set_visible(next, 0)
            show(found?.isEmpty == false ? "Choose how to sign in" : "The server did not list its sign-in methods. Choose the one you use.")
            for option in found?.isEmpty == false ? found! : DesktopLogin.Option.manual {
                gtk_box_append(cast(choices), button(option.label, "pill") { [weak self] in self?.signIn(server, option) }.aligned(GTK_ALIGN_CENTER))
            }
        }
    }

    private func signIn(_ server: URL, _ option: DesktopLogin.Option) {
        let login = DesktopLogin(server: server, provider: option.provider)
        show("Sign in with \(option.label) to continue")
        let dialog = WebSignIn(login: login, server: server) { [weak self] callback in
            self?.dialog = nil
            guard let callback else { self?.show("Sign-in was cancelled."); return }
            self?.finish(login, callback, server)
        }
        self.dialog = dialog
        dialog.present(over: window)
    }

    private func finish(_ login: DesktopLogin, _ callback: URL, _ server: URL) {
        show("Signing in…")
        work = Task {
            do {
                let token = try await login.exchange(callback: callback)
                SessionStore.lastServer = server.host ?? ""
                onToken(server, token)
            } catch { show(ErrorText.describe(error), isError: true) }
        }
    }
}

/// Shows the sign-in pages inside MFlow and catches Mattermost's final desktop link.
final class WebSignIn {
    private let dialog = adw_dialog_new()!
    private let view = mflow_private_web_view()!
    private let title = adw_window_title_new("Sign in", "")!
    private var onFinish: ((URL?) -> Void)?

    init(login: DesktopLogin, server: URL, onFinish: @escaping (URL?) -> Void) {
        self.onFinish = onFinish
        let content = adw_toolbar_view_new()!
        let header = adw_header_bar_new()!
        adw_header_bar_set_title_widget(cast(header), title)
        adw_toolbar_view_add_top_bar(cast(content), header)
        adw_toolbar_view_set_content(cast(content), view.expanding(true, true))
        adw_toolbar_view_add_bottom_bar(cast(content), fallback(login, server))
        adw_dialog_set_child(cast(dialog), content)
        adw_dialog_set_content_width(cast(dialog), 560)
        adw_dialog_set_content_height(cast(dialog), 720)

        connect(view, "decide-policy") { [weak self] arguments in
            let kind = arguments.values[2].policyDecision
            guard kind != WEBKIT_POLICY_DECISION_TYPE_RESPONSE else { arguments.reply(false); return }
            let action = webkit_navigation_policy_decision_get_navigation_action(cast(arguments.object(1)))
            let request = webkit_navigation_action_get_request(action)
            let address = String(cString: webkit_uri_request_get_uri(request))
            guard let url = URL(string: address), let scheme = url.scheme?.lowercased() else { arguments.reply(false); return }
            if scheme == DesktopLogin.callbackScheme {
                webkit_policy_decision_ignore(cast(arguments.object(1)))
                arguments.reply(true)
                self?.finish(url)
            } else if !["https", "about", "blob", "data"].contains(scheme) {
                // Credentials are typed here, so nothing may leave the encrypted web.
                webkit_policy_decision_ignore(cast(arguments.object(1)))
                arguments.reply(true)
            } else if kind == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION {
                // There is only this one page, so continue in it.
                webkit_policy_decision_ignore(cast(arguments.object(1)))
                arguments.reply(true)
                if let self { webkit_web_view_load_request(cast(self.view), request) }
            } else { arguments.reply(false) }
        }
        // Always show which site is asking for credentials.
        connect(view, "notify::uri") { [weak self] in
            guard let self, let uri = webkit_web_view_get_uri(cast(self.view)) else { return }
            adw_window_title_set_subtitle(cast(self.title), URL(string: String(cString: uri))?.host ?? "")
        }
        connect(dialog, "closed") { [weak self] in self?.finish(nil) }
        webkit_web_view_load_uri(cast(view), login.browserURL.absoluteString)
    }

    func present(over window: Widget) { adw_dialog_present(cast(dialog), window) }

    private func finish(_ url: URL?) {
        guard let onFinish else { return }
        self.onFinish = nil
        // Let WebKit and the dialog finish their own callbacks first.
        afterLayout { [dialog] in
            if url != nil { adw_dialog_force_close(cast(dialog)) }
            onFinish(url)
        }
    }

    #if DEBUG
    func previewPage(_ html: String) { webkit_web_view_load_html(cast(view), html, "https://chat.example.com/") }
    #endif

    /// Security keys and passkeys need a full browser. Its final address can be pasted back.
    private func fallback(_ login: DesktopLogin, _ server: URL) -> Widget {
        let entry = gtk_entry_new()!.expanding()
        gtk_entry_set_placeholder_text(cast(entry), "Paste the final address, which contains /login/desktop")
        let use = button("Sign in", "suggested-action") { [weak self] in
            let text = String(cString: gtk_editable_get_text(cast(entry))).trimmingCharacters(in: .whitespacesAndNewlines)
            guard var parts = URLComponents(string: text), parts.host?.lowercased() == server.host, parts.path == "/login/desktop",
                  parts.queryItems?.contains(where: { $0.name == "server_token" }) == true else { gtk_widget_add_css_class(entry, "error"); return }
            parts.scheme = DesktopLogin.callbackScheme
            self?.finish(parts.url)
        }
        let paste = horizontal(entry, use, spacing: 8)
        gtk_widget_set_visible(paste, 0)
        let browser = button("Security key or passkey? Use your browser", "flat") { [weak self] in
            guard let self else { return }
            gtk_widget_set_visible(paste, 1)
            openInBrowser(login.browserURL.absoluteString, over: cast(self.dialog))
        }
        return vertical(browser, paste, spacing: 6).margins(top: 6, bottom: 10, start: 12, end: 12)
    }
}

private extension GValue {
    var policyDecision: WebKitPolicyDecisionType {
        var value = self
        return WebKitPolicyDecisionType(rawValue: UInt32(g_value_get_enum(&value)))
    }
}

/// Opens a web page in the default browser.
func openInBrowser(_ address: String, over widget: Widget) {
    let launcher = gtk_uri_launcher_new(address)
    let root = gtk_widget_get_root(widget).map { UnsafeMutablePointer<GtkWindow>(cast($0)) }
    gtk_uri_launcher_launch(launcher, root, nil, nil, nil)
    g_object_unref(launcher?.address)
}
