import CGtk
import Foundation

/// The frames of an animated emoji or GIF, shown in step wherever it appears.
final class Animation {
    struct Frame: Sendable {
        let texture: Texture
        var delay: Duration
    }

    /// MFlow has its own switch for this. Desktops such as Cinnamon can report to GTK that animations are off
    /// although the person never switched them off.
    static var isEnabled = SessionStore.playsAnimations
    private let frames: [Frame]
    private var index = 0
    private var images: Set<Widget> = []
    private var isRunning = false

    /// Takes at least one frame.
    init?(_ frames: [Frame]) {
        guard !frames.isEmpty else { return nil }
        self.frames = frames
    }

    var width: Int { Int(gdk_texture_get_width(frames[0].texture.pointer)) }
    var height: Int { Int(gdk_texture_get_height(frames[0].texture.pointer)) }
    /// Roughly what it takes in memory.
    var bytes: Int { width * height * 4 * frames.count }

    /// Plays in an image or picture for as long as that is on screen.
    func play(in image: Widget) {
        show(in: image)
        guard frames.count > 1 else { return }
        connect(image, "map") { [self] in start(image) }
        connect(image, "unmap") { [self] in images.remove(image) }
        if gtk_widget_get_mapped(image) != 0 { start(image) }
    }

    private func show(in image: Widget) {
        let texture = frames[index].texture.pointer
        if g_type_check_instance_is_a(UnsafeMutablePointer<GTypeInstance>(OpaquePointer(image)), gtk_picture_get_type()) != 0 {
            gtk_picture_set_paintable(cast(image), texture)
        } else { gtk_image_set_from_paintable(cast(image), texture) }
    }

    private func start(_ image: Widget) {
        images.insert(image)
        guard !isRunning else { return }
        isRunning = true
        Task {
            while !images.isEmpty {
                let isVisible = Self.isEnabled && images.contains { image in window(of: image).map { gtk_window_is_suspended($0) == 0 } ?? false }
                try? await Task.sleep(for: isVisible ? frames[index].delay : .seconds(1))
                guard isVisible else { continue }
                index = (index + 1) % frames.count
                for image in images { show(in: image) }
            }
            isRunning = false
        }
    }

    /// Decodes an animated GIF, WebP or PNG and makes it smaller if needed. Other pictures give no frames.
    @concurrent static func frames(_ data: Data, largest: Int) async -> [Frame] {
        let head = data.prefix(200)
        guard head.starts(with: Data("GIF8".utf8)) || head.range(of: Data("ANIM".utf8)) != nil || head.range(of: Data("acTL".utf8)) != nil else { return [] }
        let bytes = data.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
        defer { g_bytes_unref(bytes) }
        let loader = gly_loader_new_for_bytes(bytes)!
        defer { g_object_unref(loader.address) }
        #if DEBUG
        // The decoder's own sandbox only works in an installed app.
        gly_loader_set_sandbox_selector(loader, GLY_SANDBOX_SELECTOR_NOT_SANDBOXED)
        #endif
        guard let image = gly_loader_load(loader, nil) else { return [] }
        defer { g_object_unref(image.address) }
        let request = gly_frame_request_new()!
        defer { g_object_unref(request.address) }
        gly_frame_request_set_loop_animation(request, 0)
        let width = Int(gly_image_get_width(image)), height = Int(gly_image_get_height(image))
        guard width > 0, height > 0, width * height <= 16_000_000 else { return [] }
        let scale = min(1, Double(largest) / Double(max(width, height)))
        let size = (width: max(1, Int(Double(width) * scale)), height: max(1, Int(Double(height) * scale)))
        // An even number, which limits what a long or hostile file can take.
        let limit = max(2, min(240, 32_000_000 / (size.width * size.height * 4))) & ~1
        var frames: [Frame] = [], index = 0, step = 1
        while index < 5000, let frame = gly_image_get_specific_frame(image, request, nil) {
            defer { g_object_unref(frame.address) }
            // Like browsers, slow down animations that ask for no delay at all.
            let asked = gly_frame_get_delay(frame), delay = Duration.microseconds(asked < 20_000 ? 100_000 : min(asked, 10_000_000))
            if index % step == 0 {
                if frames.count == limit {
                    // Too many, so keep every second one for twice as long.
                    frames = stride(from: 0, to: limit, by: 2).map { Frame(texture: frames[$0].texture, delay: frames[$0].delay + frames[$0 + 1].delay) }
                    step *= 2
                }
                guard let texture = Texture(gly_gtk_frame_get_texture(frame))?.scaled(to: size.width, size.height) else { break }
                frames.append(Frame(texture: texture, delay: delay))
            } else { frames[frames.count - 1].delay += delay }
            index += 1
        }
        return frames
    }
}

extension Texture {
    nonisolated func scaled(to width: Int, _ height: Int) -> Texture? {
        let old = (width: gdk_texture_get_width(pointer), height: gdk_texture_get_height(pointer))
        if old == (Int32(width), Int32(height)) { return self }
        let source = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, old.width, old.height)
        let target = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, Int32(width), Int32(height))
        defer { cairo_surface_destroy(source); cairo_surface_destroy(target) }
        guard cairo_surface_status(source) == CAIRO_STATUS_SUCCESS, cairo_surface_status(target) == CAIRO_STATUS_SUCCESS else { return nil }
        gdk_texture_download(pointer, cairo_image_surface_get_data(source), gsize(cairo_image_surface_get_stride(source)))
        cairo_surface_mark_dirty(source)
        let context = cairo_create(target)
        cairo_scale(context, Double(width) / Double(old.width), Double(height) / Double(old.height))
        cairo_set_source_surface(context, source, 0, 0)
        cairo_pattern_set_filter(cairo_get_source(context), CAIRO_FILTER_GOOD)
        cairo_paint(context)
        cairo_destroy(context)
        cairo_surface_flush(target)
        let row = gsize(cairo_image_surface_get_stride(target))
        let bytes = g_bytes_new(cairo_image_surface_get_data(target), row * gsize(height))
        defer { g_bytes_unref(bytes) }
        // Cairo's pixels on the little-endian computers that MFlow is built for.
        return Texture(cast(gdk_memory_texture_new(Int32(width), Int32(height), GDK_MEMORY_B8G8R8A8_PREMULTIPLIED, bytes, row)!))
    }
}
