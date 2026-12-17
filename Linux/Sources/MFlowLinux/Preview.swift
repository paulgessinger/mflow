#if DEBUG
import CGtk
import Foundation
import MFlowChat

/// Drives the sample workspace from a script and saves pictures of the window, for checking the
/// interface without a desktop: MFLOW_PREVIEW="open tracking; wait 500; shot /tmp/channel.png; quit"
struct Preview {
    let window: Widget
    let workspace: Workspace?
    let signIn: SignInPage?

    func run(_ script: String) {
        Task {
            for step in script.split(separator: ";") {
                let words = step.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).map(String.init)
                let argument = words.count > 1 ? words[1] : ""
                switch words.first {
                case "open": workspace?.open(argument)
                case "thread": workspace?.conversation.openThread(argument)
                case "send": workspace?.conversation.send(argument)
                case "fail": await (workspace?.model.service as? SampleService)?.setFailsToSend(argument == "on")
                case "receive": try? await (workspace?.model.service as? SampleService)?.simulate(argument, from: "lena", in: workspace?.conversation.channelID ?? "tracking")
                case "receive-in":
                    let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
                    try? await (workspace?.model.service as? SampleService)?.simulate(words[1], from: "aiko", in: words[0])
                case "fold":
                    for case .post(let row)? in workspace?.conversation.timelineRows() ?? [] where row.post.id == argument { workspace?.model.toggleReplies(to: row.post) }
                case "reply-to":
                    let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
                    try? await (workspace?.model.service as? SampleService)?.simulate(words[1], from: "marco", in: workspace?.conversation.channelID ?? "tracking", rootID: words[0])
                case "sidebar": print("sidebar:", workspace?.previewSidebar ?? "")
                case "active": workspace?.conversation.isActive = true
                case "server": signIn?.preview(server: argument)
                case "choose": signIn?.preview(choice: argument)
                case "input": try? FileHandle(forWritingTo: URL(filePath: "/tmp/input")).write(contentsOf: Data((argument + "\n").utf8))
                case "type": workspace?.previewType(argument)
                case "drafts": print("composers:", workspace?.previewDrafts ?? "")
                case "close-thread": workspace?.conversation.closeThread()
                case "scroll": workspace?.previewScroll(Double(argument) ?? 0)
                case "page": signIn?.previewPage(argument)
                case "status": print("sign-in:", signIn?.previewStatus ?? "")
                case "keyring":
                    let saved = await SessionStore.save(SavedSession(server: URL(string: "https://chat.example.com")!, token: "preview"))
                    let loaded = await SessionStore.load()
                    await SessionStore.clear()
                    print("keyring: saved", saved, "loaded", loaded?.token ?? "nothing", "after clearing", await SessionStore.load()?.token ?? "nothing")
                case "action-on":
                    let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
                    g_action_group_activate_action(cast(gtk_window_get_application(cast(window))!), words[0], g_variant_new_string(words[1]))
                case "action": g_action_group_activate_action(cast(gtk_window_get_application(cast(window))!), argument, nil)
                case "expire": workspace?.model.onSessionExpired()
                case "older": workspace?.conversation.loadOlder()
                case "dark": adw_style_manager_set_color_scheme(adw_style_manager_get_default(), ADW_COLOR_SCHEME_FORCE_DARK)
                case "size":
                    let size = argument.split(separator: "x").compactMap { Int32($0) }
                    gtk_window_set_default_size(cast(window), size[0], size[1])
                case "wait": try? await Task.sleep(for: .milliseconds(Int(argument) ?? 0))
                case "shot": await save(argument, of: window)
                case "shot-teams": if let workspace { await save(argument, of: workspace.previewTeamMenu) }
                case "team": workspace?.showTeam(argument)
                case "window":
                    let places = argument.split(separator: " ").map(String.init)
                    workspace?.openWindow(places[0], places.count > 1 ? places[1] : nil)
                case "windows":
                    var item = gtk_application_get_windows(gtk_window_get_application(cast(window)))
                    var titles: [String] = []
                    while let current = item {
                        let window = UnsafeMutablePointer<GtkWindow>(OpaquePointer(current.pointee.data!))
                        titles.append(String(cString: gtk_window_get_title(window)) + (gtk_widget_get_visible(cast(window)) == 0 ? " (hidden)" : ""))
                        item = current.pointee.next
                    }
                    print("windows:", titles)
                case "shot-window": if let open = workspace?.previewWindow(argument.split(separator: " ")[0].description) { await save(argument.split(separator: " ")[1].description, of: open) }
                case "close-window": if let open = workspace?.previewWindow(argument) { gtk_window_close(cast(open)) }
                case "close-main": gtk_window_close(cast(window))
                case "shot-popover":
                    // Whichever popover is open under the window.
                    func find(_ widget: Widget) -> Widget? {
                        var child = gtk_widget_get_first_child(widget)
                        while let current = child {
                            if g_type_check_instance_is_a(UnsafeMutablePointer<GTypeInstance>(OpaquePointer(current)), gtk_popover_get_type()) != 0, gtk_widget_get_mapped(current) != 0 { return current }
                            if let found = find(current) { return found }
                            child = gtk_widget_get_next_sibling(current)
                        }
                        return nil
                    }
                    if let popover = find(window) { await save(argument, of: popover) } else { print("No popover is open") }
                case "delete": try? await (workspace?.model.service as? SampleService)?.simulateDeletion(of: argument, in: workspace?.conversation.channelID ?? "tracking")
                case "present": gtk_window_present(cast(window))
                case "window-drafts": print("window:", workspace?.previewWindowDrafts(argument) ?? "none")
                case "window-type": workspace?.previewWindowType(argument)
                case "saved": workspace?.showSaved()
                case "inbox": workspace?.showInbox()
                case "search": workspace?.showSearch(argument)
                case "show":
                    let ids = argument.split(separator: " ").map(String.init)
                    workspace?.showMessage(ids[0], in: ids.count > 2 ? ids[2] : ids[0], of: ids[1])
                case "edit", "remove":
                    let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
                    for case .post(let row)? in workspace?.conversation.timelineRows() ?? [] where row.post.id == words[0] {
                        if step.contains("remove") { await workspace?.model.delete(row.post) } else { _ = await workspace?.model.edit(row.post, to: words[1]) }
                    }
                case "follow": await (workspace?.model.service as? SampleService)?.follow(argument)
                case "presence": try? await (workspace?.model.service as? SampleService)?.setPresence(argument == "dnd" ? .dnd : .online)
                case "away": workspace?.isActive = false
                case "counts":
                    let model = workspace?.model
                    print("title: \(String(cString: gtk_window_get_title(cast(window)))), inbox: \(model?.inboxCount ?? 0), news: \(model?.hasNews ?? false), visible: \(gtk_widget_get_visible(window) != 0)")
                case "copy-files":
                    let file = g_file_new_for_path(argument)
                    var files = [file]
                    let list = gdk_file_list_new_from_array(&files, 1)
                    var value = GValue()
                    g_value_init(&value, gdk_file_list_get_type())
                    g_value_take_boxed(&value, UnsafeRawPointer(list))
                    gdk_clipboard_set_value(gtk_widget_get_clipboard(window), &value)
                case "copy-text": gdk_clipboard_set_text(gtk_widget_get_clipboard(window), argument)
                case "quit": exit(0)
                default: print("Unknown step: \(step)")
                }
            }
        }
    }

    private func save(_ path: String, of widget: Widget) async {
        let width = gtk_widget_get_width(widget), height = gtk_widget_get_height(widget)
        var found: OpaquePointer?
        // There is nothing to draw while GTK is still laying out a change.
        for _ in 0..<10 where found == nil {
            let paintable = gtk_widget_paintable_new(widget), snapshot = gtk_snapshot_new()
            gdk_paintable_snapshot(paintable, snapshot, Double(width), Double(height))
            found = gtk_snapshot_free_to_node(snapshot)
            if found == nil { try? await Task.sleep(for: .milliseconds(50)) }
        }
        guard let node = found else { print("Nothing to draw"); return }
        let renderer = gsk_cairo_renderer_new()
        gsk_renderer_realize_for_display(renderer, gdk_display_get_default(), nil)
        let texture = gsk_renderer_render_texture(renderer, node, nil)
        print("\(path) \(width)x\(height)", gdk_texture_save_to_png(texture, path) != 0 ? "saved" : "failed")
        gsk_renderer_unrealize(renderer)
    }
}
#endif
