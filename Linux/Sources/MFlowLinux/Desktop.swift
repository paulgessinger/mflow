import CGtk
import Foundation
import MFlowChat
import MFlowCore

/// MFlow's presence outside its windows: notifications, and the number on its icon in the panel.
final class Desktop {
    private let application: UnsafeMutablePointer<AdwApplication>
    /// The newest announced message of each conversation or thread.
    private var announced: [String: MMPost] = [:]
    /// Called when a notification was clicked.
    var onOpen: (MMPost) -> Void = { _ in }
    private var windows: Set<Widget> = []
    private var icon: String?
    /// The app's own icon, which the number is drawn on.
    private let logo: URL
    /// The icon next to the clock.
    private var tray: Tray?
    private var news = (count: 0, hasNews: false)

    init(application: UnsafeMutablePointer<AdwApplication>, logo: URL) {
        self.application = application
        self.logo = logo
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
    }

    // MARK: - Notifications

    func notify(_ notice: Notice, text: String) {
        guard SessionStore.showsNotifications else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["MFLOW_PREVIEW"] != nil { print("notification: [\(notice.place)] \(notice.title): \(text)") }
        #endif
        let post = notice.post
        let notification = g_notification_new(notice.title)!
        defer { g_object_unref(notification.address) }
        g_notification_set_body(notification, text)
        let icon = g_themed_icon_new(App.identifier)!
        g_notification_set_icon(notification, icon)
        g_object_unref(icon.address)
        g_notification_set_default_action(notification, "app." + openAction(notice.place))
        g_notification_add_button_with_target_value(notification, "Mark as Read", "app.mark-read", g_variant_new_string(notice.place))
        g_application_send_notification(cast(application), notice.place, notification)
        announced[notice.place] = post
    }

    /// An action of its own for every place. Some desktops, such as Cinnamon with version 1.12 of the GTK portal,
    /// forget the value that would tell a shared action which message was clicked.
    private func openAction(_ place: String) -> String {
        let name = "open-" + place
        guard announced[place] == nil else { return name }
        let action = g_simple_action_new(name, nil)!
        connect(action, "activate") { [weak self] in if let self, let post = self.announced[place] { self.onOpen(post) } }
        g_action_map_add_action(cast(application), cast(action))
        g_object_unref(action.address)
        return name
    }

    func withdraw(_ place: String) {
        guard announced.removeValue(forKey: place) != nil else { return }
        g_application_withdraw_notification(cast(application), place)
        g_action_map_remove_action(cast(application), "open-" + place)
    }

    func withdrawAll() { for place in announced.keys { withdraw(place) } }

    // MARK: - Icon in the panel

    private static var folder: URL { URL(filePath: String(cString: g_get_user_cache_dir())).appending(path: SessionStore.folder).appending(path: "icons") }

    /// A number for what is in the Inbox, or a dot for other news.
    func showCount(_ count: Int, hasNews: Bool) {
        guard news != (count, hasNews) else { return }
        news = (count, hasNews)
        showTray()
        let path = mark.flatMap(saveIcon)
        guard path != icon else { return }
        icon = path
        for window in windows { mflow_window_set_panel_icon(cast(window), path) }
    }

    func add(_ window: Widget) {
        windows.insert(window)
        connect(window, "realize") { [weak self] in if let self { mflow_window_set_panel_icon(cast(window), self.icon) } }
        connect(window, "destroy") { [weak self] in self?.windows.remove(window) }
    }

    private var mark: String? { news.count > 99 ? "99+" : news.count > 0 ? String(news.count) : news.hasNews ? "•" : nil }

    /// The icon next to the clock, which works the same in every state of the main window.
    func setTray(_ isShown: Bool, onClick: @escaping (Tray.Entry) -> Void) {
        tray = isShown ? Tray(onClick: onClick) : nil
        showTray()
    }

    private func showTray() {
        guard let tray, let surface = drawIcon(mark) else { return }
        defer { cairo_surface_destroy(surface) }
        tray.show(count: news.count, hasNews: news.hasNews, pixels: [24, 48, 128].map { ($0, Self.pixels(surface, size: $0)) })
    }

    /// Alpha, red, green and blue of every pixel, as status icons want them.
    private static func pixels(_ source: OpaquePointer, size: Int32) -> [UInt8] {
        let surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, size, size)
        defer { cairo_surface_destroy(surface) }
        let context = cairo_create(surface), scale = Double(size) / Double(cairo_image_surface_get_width(source))
        cairo_scale(context, scale, scale)
        cairo_set_source_surface(context, source, 0, 0)
        cairo_pattern_set_filter(cairo_get_source(context), CAIRO_FILTER_BEST)
        cairo_paint(context)
        cairo_destroy(context)
        cairo_surface_flush(surface)
        let row = Int(cairo_image_surface_get_stride(surface)) / 4
        guard let data = cairo_image_surface_get_data(surface) else { return [] }
        return data.withMemoryRebound(to: UInt32.self, capacity: row * Int(size)) { pixels in
            (0..<Int(size)).flatMap { y in
                (0..<Int(size)).flatMap { x -> [UInt8] in
                    let pixel = pixels[y * row + x], alpha = pixel >> 24
                    // Cairo stores colors multiplied with alpha.
                    func color(_ shift: UInt32) -> UInt8 { alpha == 0 ? 0 : UInt8(min(255, (pixel >> shift & 255) * 255 / alpha)) }
                    return [UInt8(alpha), color(16), color(8), color(0)]
                }
            }
        }
    }

    /// The panel reads the picture for a window itself, so every number has its own file.
    private func saveIcon(_ text: String) -> String? {
        let file = Self.folder.appending(path: "mflow-\(text == "•" ? "new" : text).png")
        if FileManager.default.fileExists(atPath: file.path) { return file.path }
        guard let surface = drawIcon(text) else { return nil }
        defer { cairo_surface_destroy(surface) }
        return cairo_surface_write_to_png(surface, file.path) == CAIRO_STATUS_SUCCESS ? file.path : nil
    }

    private func drawIcon(_ text: String?) -> OpaquePointer? {
        let size = 128.0
        let source = cairo_image_surface_create_from_png(logo.path)
        defer { cairo_surface_destroy(source) }
        guard cairo_surface_status(source) == CAIRO_STATUS_SUCCESS else { return nil }
        let surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, Int32(size), Int32(size))!
        let context = cairo_create(surface)
        defer { cairo_destroy(context) }
        cairo_save(context)
        cairo_scale(context, size / Double(cairo_image_surface_get_width(source)), size / Double(cairo_image_surface_get_height(source)))
        cairo_set_source_surface(context, source, 0, 0)
        cairo_paint(context)
        cairo_restore(context)
        guard let text else { return surface }

        // Panels draw this at about 24 pixels, so the number has to be large.
        let isDot = text == "•"
        let radius = isDot ? 24.0 : 36.0
        let width = isDot ? 0 : Double(text.count - 1) * 24
        let right = size - radius - 2, left = max(radius + 2, right - width), middle = size - radius - 2
        func shape(_ radius: Double) {
            cairo_new_path(context)
            cairo_arc(context, left, middle, radius, .pi / 2, .pi * 3 / 2)
            cairo_arc(context, right, middle, radius, -.pi / 2, .pi / 2)
            cairo_close_path(context)
        }
        cairo_set_operator(context, CAIRO_OPERATOR_CLEAR)
        shape(radius + 2)
        cairo_fill(context)
        cairo_set_operator(context, CAIRO_OPERATOR_OVER)
        cairo_set_source_rgb(context, 0.85, 0.16, 0.16)
        shape(radius - 2)
        cairo_fill(context)
        if !isDot {
            cairo_select_font_face(context, "sans-serif", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD)
            cairo_set_font_size(context, 54)
            var extents = cairo_text_extents_t()
            cairo_text_extents(context, text, &extents)
            cairo_set_source_rgb(context, 1, 1, 1)
            cairo_move_to(context, (left + right) / 2 - extents.width / 2 - extents.x_bearing, middle - extents.height / 2 - extents.y_bearing)
            cairo_show_text(context, text)
        }
        return surface
    }
}
