import CGtk
import Foundation
import MFlowChat
import MFlowCore

/// An image in memory, released with its last user.
final class Texture {
    // Textures never change and may be used from any thread.
    nonisolated(unsafe) let pointer: OpaquePointer
    /// Takes over the reference.
    nonisolated init?(_ pointer: OpaquePointer?) {
        guard let pointer else { return nil }
        self.pointer = pointer
    }
    deinit { g_object_unref(pointer.address) }

    convenience init?(_ data: Data) {
        let bytes = data.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
        defer { g_bytes_unref(bytes) }
        self.init(gdk_texture_new_from_bytes(bytes, nil))
    }

    nonisolated convenience init?(contentsOf location: URL) { self.init(gdk_texture_new_from_filename(location.path, nil)) }
}

/// Downloads pictures and attachments for one signed-in workspace.
final class Files {
    private let service: any ChatService
    private let gifSource: any GIFSource
    private var textures: [String: Texture] = [:]
    private var downloads: [URL: Task<Void, any Error>] = [:]
    /// Small images that appear over and over: avatars, team icons and the server's own emoji.
    private var images: [String: Texture] = [:]
    private var imageLoads: [String: Task<Texture?, Never>] = [:]
    private var animations: [String: Animation] = [:]
    /// The server's own emoji while they are being fetched and checked for movement, one after the other.
    private var emojiLoads: [String: Task<Data, any Error>] = [:]
    private var animationLoads: [String: Task<Animation?, Never>] = [:]
    private var lastAnimationLoad: Task<Animation?, Never>?
    /// Nothing for a PDF that cannot be shown.
    private var documents: [String: Document?] = [:]
    private var documentLoads: [String: Task<Document?, Never>] = [:]
    private let renderer = PDFRenderer()
    static var folder: URL { URL(filePath: String(cString: g_get_user_cache_dir()), directoryHint: .isDirectory).appending(path: SessionStore.folder).appending(path: "files") }

    init(service: any ChatService, gifs: any GIFSource) {
        self.service = service
        gifSource = gifs
        // Left over from the last time.
        try? FileManager.default.removeItem(at: Self.pasted)
    }

    // MARK: - Files to send

    private static var pasted: URL { folder.appending(path: "pasted") }
    static func isPicture(_ file: URL) -> Bool { ["png", "jpg", "jpeg", "gif", "webp", "bmp"].contains(file.pathExtension.lowercased()) }

    /// A picture on this computer, once `loadLocal` has read it.
    func local(_ file: URL) -> Texture? { textures[file.path] }

    func loadLocal(_ file: URL) async -> Texture? {
        if let texture = textures[file.path] { return texture }
        guard Self.isPicture(file), let texture = await Self.read(file) else { return nil }
        textures[file.path] = texture
        return texture
    }

    @concurrent private static func read(_ file: URL) async -> Texture? { Texture(contentsOf: file) }

    /// Saves a pasted picture so that it can be uploaded like any other file.
    static func save(_ texture: Texture) async -> URL? {
        let folder = pasted.appending(path: UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let file = folder.appending(path: "Pasted picture \(formatter.string(from: .now)).png")
        return await write(texture, to: file) ? file : nil
    }

    // Compressing a large screenshot takes a moment.
    @concurrent private static func write(_ texture: Texture, to file: URL) async -> Bool { gdk_texture_save_to_png(texture.pointer, file.path) != 0 }

    // MARK: - Files from the server

    /// Signing out removes everything that was downloaded.
    func removeAll() {
        textures = [:]
        images = [:]
        imageLoads = [:]
        animations = [:]
        emojiLoads = [:]
        animationLoads = [:]
        documents = [:]
        documentLoads = [:]
        moving = [:]
        movingOrder = []
        movingLoads = [:]
        try? FileManager.default.removeItem(at: Self.folder)
    }

    /// Shows an image at once when it is already here, and otherwise as soon as it arrives.
    private func show(_ key: String, in widget: Widget, _ fetch: @escaping @Sendable () async throws -> Data?, _ display: @escaping (Texture) -> Void) {
        if let texture = images[key] { display(texture); return }
        let load = imageLoads[key] ?? Task {
            do { return try await fetch().flatMap { Texture($0) } } catch {
                // Ask again after a network problem, but not when the server has no such image.
                if error is URLError { imageLoads[key] = nil }
                return nil
            }
        }
        imageLoads[key] = load
        whileAlive(widget) { [weak self] in
            guard let texture = await load.value else { return }
            self?.images[key] = texture
            display(texture)
        }
    }

    func showAvatar(of user: MMUser, in avatar: Widget) {
        guard user.hasProfilePicture else { return }
        show("avatar-\(user.id)-\(user.pictureVersion)", in: avatar, { [service] in try await service.profileImage(userID: user.id) }) {
            adw_avatar_set_custom_image(cast(avatar), $0.pointer)
        }
    }

    /// A team's own icon, or a tinted tile with its initials when it has none.
    func teamIcon(_ team: Team, size: Int32) -> Widget {
        let initials = gtk_label_new(team.initials)!
        let tint = team.id.utf8.reduce(0) { ($0 + Int($1)) % Style.teamColors.count }
        let tile = adw_bin_new()!.styled(["team-icon", "tint\(tint)", size < 22 ? "small" : "large"]).aligned(GTK_ALIGN_CENTER, GTK_ALIGN_CENTER)
        gtk_widget_set_size_request(tile, size, size)
        gtk_widget_set_overflow(tile, GTK_OVERFLOW_HIDDEN)
        adw_bin_set_child(cast(tile), initials)
        show("team-" + team.id, in: tile, { [service] in try await service.teamIcon(teamID: team.id) }) {
            let image = gtk_image_new_from_paintable($0.pointer)!
            gtk_image_set_pixel_size(cast(image), size)
            adw_bin_set_child(cast(tile), image)
        }
        return tile
    }

    /// One of the server's own emoji. In long lists it only starts to move once the list stands still.
    func emoji(_ id: String, name: String, size: Int32, isInList: Bool = false) -> Widget {
        let image = gtk_image_new()!
        gtk_image_set_pixel_size(cast(image), size)
        gtk_widget_set_tooltip_text(image, ":\(name):")
        if let animation = animations[id] { animation.play(in: image); return image }
        show("emoji-" + id, in: image, { [weak self] in try await self?.emojiData(id) }) { gtk_image_set_from_paintable(cast(image), $0.pointer) }
        if isInList {
            whileAlive(image) { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                if gtk_widget_get_mapped(image) != 0 { self?.animate(id, in: image) } else { self?.emojiLoads[id] = nil }
            }
        } else { animate(id, in: image) }
        return image
    }

    /// Serves both the still picture and the animation.
    private func emojiData(_ id: String) async throws -> Data {
        let load = emojiLoads[id] ?? Task { [service] in try await service.emojiImage(id: id) }
        emojiLoads[id] = load
        return try await load.value
    }

    private func animate(_ id: String, in image: Widget) {
        let load = animationLoads[id] ?? Task { [lastAnimationLoad] in
            _ = await lastAnimationLoad?.value
            defer { emojiLoads[id] = nil }
            guard let data = try? await emojiData(id) else { return nil }
            let frames = await Animation.frames(data, largest: 128)
            guard frames.count > 1, let animation = Animation(frames) else { return nil }
            animations[id] = animation
            return animation
        }
        animationLoads[id] = load
        lastAnimationLoad = load
        whileAlive(image) { if let animation = await load.value { animation.play(in: image) } }
    }

    // MARK: - GIFs

    /// What was shown lately, oldest first in `movingOrder`.
    private var moving: [String: Animation] = [:]
    private var movingOrder: [String] = []
    private var movingLoads: [String: Task<Animation?, Never>] = [:]
    /// Three are decoded at the same time, so that a page of them does not slow down everything else.
    private var lanes: [Task<[Animation.Frame], Never>?] = [nil, nil, nil]
    private var lane = 0

    func loadedGIF(_ address: URL) -> Animation? { moving[address.absoluteString] }
    /// A GIF from the web, ready to play.
    func gif(_ address: URL) async -> Animation? { await load(address.absoluteString) { [gifSource] in try await gifSource.data(address) } }

    static func moves(_ file: MMFile) -> Bool { file.mimeType == "image/gif" && file.size <= 12 << 20 }
    func loadedAnimation(of file: MMFile) -> Animation? { moving["file-" + file.id] }
    /// An attached GIF. The server's reduced versions of pictures do not move.
    func animation(of file: MMFile) async -> Animation? {
        await load("file-" + file.id) { [weak self] in
            guard let location = try await self?.original(file) else { throw CancellationError() }
            return try Data(contentsOf: location)
        }
    }

    private func load(_ key: String, _ fetch: @escaping () async throws -> Data) async -> Animation? {
        if let known = moving[key] { return known }
        let load = movingLoads[key] ?? Task {
            defer { movingLoads[key] = nil }
            guard let data = try? await fetch() else { return nil }
            lane = (lane + 1) % lanes.count
            let decoding = Task { [before = lanes[lane]] in
                _ = await before?.value
                return await Animation.frames(data, largest: 480)
            }
            lanes[lane] = decoding
            guard let animation = Animation(await decoding.value) else { return nil }
            moving[key] = animation
            movingOrder.append(key)
            // Those still on screen stay alive there.
            while movingOrder.count > 1, moving.values.reduce(0, { $0 + $1.bytes }) > 150_000_000 { moving[movingOrder.removeFirst()] = nil }
            return animation
        }
        movingLoads[key] = load
        return await load.value
    }

    // MARK: - PDFs

    /// Pictures of the first pages of a PDF.
    struct Document {
        let count: Int
        let pages: [Texture]
    }

    /// Larger ones are only fetched when they are opened, as on the Mac.
    static let largestDocument = 20 * 1024 * 1024

    /// What `document` has found before.
    func loadedDocument(_ file: MMFile) -> Document?? { documents[file.id] }

    func document(_ file: MMFile) async -> Document? {
        if let known = documents[file.id] { return known }
        let load = documentLoads[file.id] ?? Task { await loadDocument(file) }
        documentLoads[file.id] = load
        defer { documentLoads[file.id] = nil }
        return await load.value
    }

    private func loadDocument(_ file: MMFile) async -> Document? {
        guard let folder = try? Self.folder(file, variant: "pages") else { return nil }
        if let kept = await Self.readDocument(folder) { documents[file.id] = kept; return kept }
        // Try again later when the file could not be fetched.
        guard let original = try? await original(file) else { return nil }
        if let pages = await renderer.render(original) { await Self.keep(pages, in: folder) }
        let document = await Self.readDocument(folder)
        documents[file.id] = .some(document)
        return document
    }

    @concurrent private static func readDocument(_ folder: URL) async -> Document? {
        guard let text = try? String(contentsOf: folder.appending(path: "count"), encoding: .utf8), let count = Int(text), count > 0 else { return nil }
        let pages = (1...min(count, 4)).compactMap { Texture(contentsOf: folder.appending(path: "\($0).png")) }
        return pages.isEmpty ? nil : Document(count: count, pages: pages)
    }

    @concurrent private static func keep(_ pages: PDFRenderer.Pages, in folder: URL) async {
        for (index, image) in pages.images.enumerated() { try? image.write(to: folder.appending(path: "\(index + 1).png")) }
        try? String(pages.count).write(to: folder.appending(path: "count"), atomically: true, encoding: .utf8)
    }

    /// An image that `preview` has already fetched.
    func loaded(_ file: MMFile) -> Texture? { textures[file.id] }

    /// The server's reduced version of an image, for showing inside the conversation.
    func preview(_ file: MMFile) async -> Texture? {
        if let texture = textures[file.id] { return texture }
        do {
            let location = try Self.location(file, variant: "preview")
            try await download(to: location) { [service] in try await service.downloadPreview(file.id, to: location) }
            guard let texture = Texture(contentsOf: location) else { return nil }
            textures[file.id] = texture
            return texture
        } catch { return nil }
    }

    /// The same file can be shown in the conversation and the thread, so share one download.
    private func download(to location: URL, _ work: @escaping () async throws -> Void) async throws {
        if let running = downloads[location] { return try await running.value }
        guard !FileManager.default.fileExists(atPath: location.path) else { return }
        let task = Task { try await work() }
        downloads[location] = task
        defer { downloads[location] = nil }
        try await task.value
    }

    func original(_ file: MMFile) async throws -> URL {
        let location = try Self.location(file, variant: "original")
        try await download(to: location) { [service] in try await service.fetchFile(file.id, to: location) }
        return location
    }

    /// Other people choose file names, so keep only a plain last component inside the app's own folder.
    private static func location(_ file: MMFile, variant: String) throws -> URL {
        var name = file.name.split(separator: "/").last.map(String.init) ?? ""
        name.unicodeScalars.removeAll { $0.value < 0x20 || $0.value == 0x7F }
        if name.isEmpty || name.hasPrefix(".") { name = "file" + name }
        return try folder(file, variant: variant).appending(component: String(name.suffix(120)))
    }

    private static func folder(_ file: MMFile, variant: String) throws -> URL {
        let safeID = file.id.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let folder = folder.appending(path: safeID).appending(path: variant)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }
}
