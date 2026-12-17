import CGtk

enum Style {
    static let teamColors = ["#0a7285", "#2f6fd0", "#8a4bc4", "#b3540c", "#2e7d46", "#c23a72", "#4b4fc0", "#7a5a43"]

    /// The teal of the app icon, as on the Mac.
    private static func css(isDark: Bool) -> String { """
    :root { --accent-bg-color: #0a7285; --accent-fg-color: #ffffff; --accent-color: \(isDark ? "#5cc3d6" : "#0a7285"); }
    .messages { background: transparent; }
    .messages > row { padding: 0; background: transparent; }
    .messages > row:hover { background: alpha(currentColor, 0.03); }
    .sidebar-list > row { padding: 0 10px; min-height: 34px; border-radius: 8px; margin: 0 8px; }
    .sidebar-header { font-weight: bold; font-size: 0.85em; opacity: 0.6; }
    .unread { font-weight: bold; }
    .muted { opacity: 0.5; }
    .count { font-size: 0.8em; font-weight: bold; min-width: 12px; padding: 1px 7px; border-radius: 99px; background: alpha(currentColor, 0.1); }
    .count.mention { background: #b3540c; color: white; }
    .team-icon { border-radius: 6px; color: white; font-weight: bold; }
    .team-icon.small { font-size: 0.6em; border-radius: 5px; }
    .team-icon.large { font-size: 0.72em; }
    .all-teams { background: alpha(currentColor, 0.1); border-radius: 6px; }
    \(teamColors.enumerated().map { ".tint\($0) { background: \($1); }" }.joined(separator: " "))
    .team-button > button { padding: 4px 8px; }
    .news { color: var(--accent-color); font-size: 0.7em; }
    .teams { background: transparent; }
    .teams > row { border-radius: 8px; padding: 6px 8px; }
    .attachment { padding: 4px 4px 4px 10px; border-radius: 10px; background: alpha(currentColor, 0.07); }
    .attachment picture { border-radius: 5px; }
    .picture-action { margin: 8px; min-height: 28px; min-width: 28px; padding: 0; opacity: 0; }
    .messages > row:hover .picture-action, .picture-action:focus { opacity: 1; }
    .chip { padding: 4px 12px; border-radius: 99px; border: 1px solid alpha(currentColor, 0.15); }
    .replies { color: var(--accent-color); font-weight: bold; font-size: 0.92em; }
    button.reaction, .reaction > button { font-size: 0.9em; font-weight: normal; padding: 1px 9px; min-height: 22px; min-width: 0; border-radius: 99px; background: alpha(currentColor, 0.07); }
    button.reaction:hover, .reaction > button:hover { background: alpha(currentColor, 0.14); }
    button.reaction.mine { background: alpha(var(--accent-bg-color), 0.2); box-shadow: inset 0 0 0 1px var(--accent-color); }
    .reaction > button { opacity: 0.6; }
    .emoji { font-size: 1.45em; }
    .large-emoji { font-size: 2.2em; }
    .emoji-preview { font-size: 2.3em; }
    .suggestions > contents { padding: 4px; }
    .suggestion { padding: 3px 10px 3px 6px; min-height: 26px; font-weight: normal; border-radius: 7px; }
    .suggestion.selected { background: alpha(var(--accent-bg-color), 0.18); }
    .emoji-grid { background: transparent; }
    .emoji-grid > child { padding: 4px; border-radius: 8px; }
    .emoji-button { padding: 2px; min-height: 0; min-width: 0; }
    .saved-mark { color: var(--accent-color); }
    .code { font-family: monospace; font-size: 0.92em; padding: 10px 12px; border-radius: 8px; background: alpha(currentColor, 0.06); }
    .quote { padding-left: 12px; border-left: 3px solid alpha(currentColor, 0.2); opacity: 0.75; }
    .file { padding: 8px 12px; border-radius: 10px; border: 1px solid alpha(currentColor, 0.15); }
    .picture { padding: 0; min-width: 0; min-height: 0; border-radius: 10px; background: alpha(currentColor, 0.05); }
    .day { font-size: 0.85em; font-weight: bold; opacity: 0.6; }
    .new-line separator { background: #c0392b; opacity: 0.6; }
    .new-line label { color: \(isDark ? "#ff8a7a" : "#c0392b"); font-weight: bold; font-size: 0.85em; }
    .found { background: alpha(var(--accent-bg-color), 0.16); transition: background 200ms; }
    .inbox-heading { padding: 8px 4px 8px 12px; border-radius: 10px; background: alpha(currentColor, 0.05); }
    .news-bar { padding: 4px 6px 4px 14px; border-radius: 99px; background: alpha(var(--accent-bg-color), 0.14); }
    .pages { padding: 6px; }
    .page { border-radius: 4px; box-shadow: 0 0 0 1px alpha(currentColor, 0.15); }
    .editing { border-color: var(--accent-color); }
    .new-mark { color: \(isDark ? "#ff8a7a" : "#c0392b"); font-weight: bold; }
    .nested { border-left: 2px solid alpha(currentColor, 0.12); }
    .message-actions { opacity: 0; padding: 2px; border-radius: 10px; background: var(--popover-bg-color); border: 1px solid alpha(currentColor, 0.12); }
    .message-actions button { min-height: 24px; min-width: 28px; padding: 0; }
    .messages > row:hover .message-actions, .message-actions:focus-within, .message-actions.open { opacity: 1; }
    .composer { padding: 8px 8px 8px 14px; border-radius: 16px; border: 1px solid alpha(currentColor, 0.18); background: var(--view-bg-color); }
    .composer textview, .composer textview text, .composer undershoot { background: transparent; box-shadow: none; }
    """ }

    static func install() {
        let provider = gtk_css_provider_new()!
        let manager = adw_style_manager_get_default()!
        let load = { gtk_css_provider_load_from_string(provider, css(isDark: adw_style_manager_get_dark(manager) != 0)) }
        load()
        connect(manager, "notify::dark", load)
        gtk_style_context_add_provider_for_display(gdk_display_get_default(), cast(provider), guint(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION))
    }
}
