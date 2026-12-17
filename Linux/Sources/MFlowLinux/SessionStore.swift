import CGtk
import Foundation

/// The sign-in session, kept in the desktop's keyring.
nonisolated struct SavedSession: Codable, Sendable {
    let server: URL
    let token: String
}

enum SessionStore {
    /// The sample workspace must never touch the real session, settings or files.
    nonisolated static let isSample = CommandLine.arguments.contains("--sample")
    nonisolated static let folder = isSample ? "mflow-sample" : "mflow"

    // The keyring may wait for the person to unlock it, so stay off the main thread.
    @concurrent static func load() async -> SavedSession? {
        guard !isSample, let secret = mflow_session_lookup() else { return nil }
        defer { secret_password_free(secret) }
        return try? JSONDecoder().decode(SavedSession.self, from: Data(String(cString: secret).utf8))
    }

    @concurrent static func save(_ session: SavedSession) async -> Bool {
        guard !isSample, let data = try? JSONEncoder().encode(session) else { return false }
        return mflow_session_store(String(decoding: data, as: UTF8.self)) != 0
    }

    @concurrent static func clear() async { if !isSample { mflow_session_clear() } }

    private static var settings: URL { URL(filePath: String(cString: g_get_user_config_dir())).appending(path: folder) }
    private static func setting(_ name: String) -> String { (try? String(contentsOf: settings.appending(path: name), encoding: .utf8)) ?? "" }
    private static func set(_ name: String, _ value: String) {
        try? FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        try? value.write(to: settings.appending(path: name), atomically: true, encoding: .utf8)
    }

    /// The last server, to fill in the sign-in page.
    static var lastServer: String {
        get { setting("server") }
        set { set("server", newValue) }
    }

    /// Emoji picked lately, newest first.
    static var recentEmoji: [String] {
        get { setting("emoji").split(separator: "\n").map(String.init) }
        set { set("emoji", newValue.joined(separator: "\n")) }
    }

    static func noteEmoji(_ name: String) { recentEmoji = Array(([name] + recentEmoji.filter { $0 != name }).prefix(16)) }

    static var showsNotifications: Bool {
        get { setting("notifications") != "off" }
        set { set("notifications", newValue ? "on" : "off") }
    }

    /// Whether emoji and GIFs move.
    static var playsAnimations: Bool {
        get { setting("animations") != "off" }
        set { set("animations", newValue ? "on" : "off") }
    }

    /// Whether there is an icon next to the clock.
    static var showsTrayIcon: Bool {
        get { setting("tray") != "off" }
        set { set("tray", newValue ? "on" : "off") }
    }

    /// Whether closing the main window only minimizes it.
    static var staysInBackground: Bool {
        get { setting("background") != "off" }
        set { set("background", newValue ? "on" : "off") }
    }

    /// The team shown in the sidebar. Empty for all teams.
    static var lastTeam: String {
        get { setting("team") }
        set { set("team", newValue) }
    }
}
