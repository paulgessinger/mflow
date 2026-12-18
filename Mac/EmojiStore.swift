import AppKit
import ImageIO
import MFlowCore
import SwiftUI
import UniformTypeIdentifiers

/// Shared decoded thumbnails; Core Animation schedules the frames without updating SwiftUI.
final class EmojiArtwork: Sendable {
    let frames: [CGImage]
    let keyTimes: [Double]
    let duration: Double
    let plays: Float
    var poster: CGImage { frames[0] }
    var isAnimated: Bool { frames.count > 1 }
    var byteCount: Int { frames.reduce(0) { $0 + $1.bytesPerRow * $1.height } }

    init(frames: [CGImage], starts: [Double], duration: Double, plays: Float) {
        self.frames = frames
        self.duration = duration
        self.keyTimes = starts.map { $0 / duration }
        self.plays = plays
    }

    @MainActor func glyph(name: String, size: CGFloat, placeholder: Bool = false) -> Text {
        let scale = CGFloat(max(poster.width, poster.height)) / size
        let image = Image(decorative: poster, scale: scale)
        let glyph = placeholder ? Text(image.renderingMode(.template)).foregroundColor(.clear) : Text(image.renderingMode(.original))
        return glyph.baselineOffset(-size * 0.12).accessibilityLabel(":\(name):")
    }
}

/// Serialize ImageIO work when a grid of emoji comes into view.
private actor EmojiDecoder {
    static let shared = EmojiDecoder()

    func cached(at file: URL) -> EmojiArtwork? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? decode(data)
    }

    func store(_ data: Data, at file: URL) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    func decode(_ data: Data, inlineGIF: Bool = false) throws -> EmojiArtwork {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let count = CGImageSourceGetCount(source)
        if inlineGIF {
            guard CGImageSourceGetType(source) as String? == UTType.gif.identifier, count <= 1000,
                  let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? Int, (1...4096).contains(width),
                  let height = info[kCGImagePropertyPixelHeight] as? Int, (1...4096).contains(height)
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceShouldCacheImmediately: true,
                       kCGImageSourceThumbnailMaxPixelSize: inlineGIF ? 320 : 64] as CFDictionary
        let format: (properties: CFString, delay: CFString, clamped: CFString, loop: CFString)?
        let type = CGImageSourceGetType(source) as String?
        switch type {
        case UTType.gif.identifier:
            format = (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFLoopCount)
        case UTType.png.identifier:
            format = (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime, kCGImagePropertyAPNGLoopCount)
        case UTType.webP.identifier:
            format = (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime, kCGImagePropertyWebPLoopCount)
        default: format = nil
        }
        let frameCount = format == nil ? 1 : count
        // Preserve the full duration of long animations while bounding decoded pixel memory.
        let maxFrames = inlineGIF ? 60 : 180
        let stride = (frameCount + maxFrames - 1) / maxFrames
        var frames: [CGImage] = []
        var starts: [Double] = []
        var duration = 0.0
        for index in 0..<frameCount {
            try Task.checkCancellation()
            if index.isMultiple(of: stride) {
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options) else { throw CocoaError(.fileReadCorruptFile) }
                frames.append(image)
                starts.append(duration)
            }
            var delay = 0.1
            if let format, frameCount > 1,
               let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
               let frame = properties[format.properties] as? [CFString: Any],
               let seconds = (frame[format.delay] ?? frame[format.clamped]) as? Double, seconds.isFinite, seconds > 0 {
                delay = seconds
            }
            duration += delay
        }
        var plays: Float = 1
        if frameCount > 1, let format, let metadata = CGImageSourceCopyProperties(source, nil) as? [CFString: Any],
           let properties = metadata[format.properties] as? [CFString: Any], let loops = properties[format.loop] as? Int {
            plays = loops == 0 ? .infinity : Float(loops) + (type == UTType.gif.identifier ? 1 : 0)
        }
        return EmojiArtwork(frames: frames, starts: starts, duration: duration, plays: plays)
    }
}

@MainActor @Observable
final class EmojiStore {
    /// Only the views using this emoji depend on its download completing.
    @Observable fileprivate final class Entry {
        weak var artwork: EmojiArtwork?
        @ObservationIgnored var task: Task<Void, Never>?
        @ObservationIgnored var retryAfter = Date.distantPast
    }

    private(set) var catalog: [String: String]?
    private(set) var searchIndex = EmojiSearch.standard
    private struct CachedArtwork {
        let artwork: EmojiArtwork
        var lastUse: UInt64
    }

    @ObservationIgnored private var cache: [String: CachedArtwork] = [:]
    @ObservationIgnored private var lastUse: UInt64 = 0
    @ObservationIgnored private var cachedBytes = 0
    private let cacheByteLimit: Int
    @ObservationIgnored private var entries: [String: Entry] = [:]
    @ObservationIgnored private var client: MattermostClient?
    @ObservationIgnored private var catalogTask: Task<Void, Never>?
    @ObservationIgnored private var retryCatalog = Date.distantPast
    /// Where this server's emoji list and images persist across launches; nil keeps them in memory only.
    // shortcut: the folder has no size limit, like the avatars; trim it like AttachmentCache if it grows large.
    @ObservationIgnored var cacheDirectory: URL?

    init(cacheByteLimit: Int = 32 * 1024 * 1024) { self.cacheByteLimit = cacheByteLimit }

    func configure(client: MattermostClient?) {
        guard self.client !== client else { return }
        self.client = client
        reset()
    }

    func reset() {
        catalogTask?.cancel()
        catalogTask = nil
        for entry in entries.values { entry.task?.cancel() }
        entries = [:]
        cache.removeAll()
        cachedBytes = 0
        catalog = nil
        searchIndex = .standard
        retryCatalog = .distantPast
    }

    func loadCatalog() {
        guard catalog == nil, catalogTask == nil, Date.now >= retryCatalog, let client else { return }
        let file = cacheDirectory?.appending(component: "catalog.json")
        catalogTask = Task {
            // Show the emoji known last time at once; the server's list replaces them when it arrives.
            if let file, let saved = await EmojiSearch.cachedCatalog(at: file), !Task.isCancelled {
                catalog = saved.ids
                searchIndex = saved.index
            }
            do {
                let (ids, index) = try await EmojiSearch.loadCatalog(using: client)
                try Task.checkCancellation()
                catalog = ids
                searchIndex = index
                if let file { await EmojiSearch.saveCatalog(ids, to: file) }
            } catch {
                guard !Task.isCancelled else { return }
                retryCatalog = .now.addingTimeInterval(10)
            }
            catalogTask = nil
        }
    }

    func waitForCatalog() async {
        loadCatalog()
        await catalogTask?.value
    }

    func artwork(named name: String) -> EmojiArtwork? {
        guard let catalog else { loadCatalog(); return nil }
        guard let id = catalog[name] else { return nil }
        let entry = entries[id] ?? Entry()
        if let artwork = entry.artwork {
            lastUse &+= 1
            cache[id]?.lastUse = lastUse
            return artwork
        }
        guard let client, entry.task == nil, entry.retryAfter <= .now else { return nil }
        entries[id] = entry
        let file = imageFile(id)
        entry.task = Task {
            defer { entry.task = nil }
            do {
                if let file, let cached = await EmojiDecoder.shared.cached(at: file) {
                    try Task.checkCancellation()
                    retain(cached, for: id)
                    entry.artwork = cached
                    return
                }
                let data = try await client.emojiImage(id: id)
                let artwork = try await EmojiDecoder.shared.decode(data)
                try Task.checkCancellation()
                if let file { await EmojiDecoder.shared.store(data, at: file) }
                retain(artwork, for: id)
                entry.artwork = artwork
            } catch {
                if !Task.isCancelled { entry.retryAfter = .now.addingTimeInterval(10) }
            }
        }
        return nil
    }
    /// An emoji's image file, named by its id. Recreating an emoji on the server gives it a new id.
    private func imageFile(_ id: String) -> URL? {
        // The id comes from the server, so only a plain one may name a file.
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return cacheDirectory?.appending(component: id)
    }

    /// Keep the decoded result alive across the asynchronous handoff to SwiftUI. A discretionary
    /// cache can discard it before the observing view gets its first opportunity to draw it.
    private func retain(_ artwork: EmojiArtwork, for id: String) {
        lastUse &+= 1
        cache[id] = CachedArtwork(artwork: artwork, lastUse: lastUse)
        cachedBytes += artwork.byteCount
        guard cachedBytes > cacheByteLimit || cache.count > 512 else { return }
        for (key, older) in cache.sorted(by: { $0.value.lastUse < $1.value.lastUse }) where key != id {
            cache[key] = nil
            cachedBytes -= older.artwork.byteCount
            if cachedBytes <= cacheByteLimit && cache.count <= 512 { break }
        }
    }
}

struct EmojiImage: View {
    let artwork: EmojiArtwork
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = true

    private var poster: some View { Image(decorative: artwork.poster, scale: 1).resizable().scaledToFit() }

    var body: some View {
        if artwork.isAnimated && !reduceMotion {
            poster.opacity(visible ? 0 : 1).overlay {
                if visible { EmojiPlayback(artwork: artwork) }
            }
            .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        } else { poster }
    }
}

private struct EmojiPlayback: NSViewRepresentable {
    let artwork: EmojiArtwork

    final class Player: NSView {
        var artwork: EmojiArtwork? {
            didSet { if artwork !== oldValue { play() } }
        }

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); play() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func play() {
            guard let layer else { return }
            layer.removeAnimation(forKey: "frames")
            guard let artwork, window != nil else { return }
            let animation = CAKeyframeAnimation(keyPath: "contents")
            animation.values = artwork.frames + [artwork.frames.last!]
            animation.keyTimes = (artwork.keyTimes + [1]).map { NSNumber(value: $0) }
            animation.calculationMode = .discrete
            animation.duration = artwork.duration
            animation.repeatCount = artwork.plays
            layer.contentsGravity = .resizeAspect
            layer.contents = artwork.frames.last
            layer.add(animation, forKey: "frames")
        }
    }

    func makeNSView(context: Context) -> Player {
        let player = Player()
        player.layer = CALayer()
        player.wantsLayer = true
        player.setAccessibilityElement(false)
        return player
    }

    func updateNSView(_ player: Player, context: Context) { player.artwork = artwork }
}

/// The picker and the composer use the same canonical Mattermost names and search order.
struct EmojiSearch {
    private struct Entry {
        let name: String
        let glyph: String?
        let aliases: [String]
        let searchTerms: [String]

        init(_ name: String, _ glyph: String? = nil, aliases: [String] = [], keywords: [String] = []) {
            self.name = name
            self.glyph = glyph
            self.aliases = aliases
            searchTerms = ([name] + aliases + keywords).map {
                $0.lowercased().replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            }
        }
    }

    private static let common: [Entry] = [
        Entry("thumbsup", "👍", aliases: ["+1"], keywords: ["thumbs up", "like", "approve", "yes"]),
        Entry("heart", "❤️", keywords: ["red heart", "love"]),
        Entry("eyes", "👀", keywords: ["look", "watch"]),
        Entry("tada", "🎉", keywords: ["party popper", "celebrate", "congratulations"]),
        Entry("rocket", "🚀", keywords: ["launch", "ship"]),
        Entry("white_check_mark", "✅", keywords: ["check", "done", "success"]),
        Entry("thinking", "🤔", aliases: ["thinking_face"], keywords: ["hmm", "ponder"]),
        Entry("wave", "👋", keywords: ["hello", "goodbye", "hi"]),
        Entry("laughing", "😆", aliases: ["satisfied"], keywords: ["laugh", "haha"]),
        Entry("clap", "👏", keywords: ["applause", "bravo"]),
        Entry("fire", "🔥", keywords: ["flame", "hot"]),
        Entry("pray", "🙏", keywords: ["please", "thanks", "thank you"]),
        Entry("star", "⭐", keywords: ["favorite"]),
        Entry("smile", "😄", keywords: ["happy", "smiling"]),
        Entry("thumbsdown", "👎", aliases: ["-1"], keywords: ["thumbs down", "dislike", "no"]),
        Entry("rolling_on_the_floor_laughing", "🤣", aliases: ["rofl"], keywords: ["lmao", "rotfl", "lol", "laugh"]),
        Entry("joy", "😂", keywords: ["tears of joy", "lol", "crying laughing"]),
        Entry("slightly_smiling_face", "🙂", keywords: ["smile", "happy"]),
        Entry("grin", "😁", keywords: ["smile", "happy"]),
        Entry("wink", "😉", keywords: ["winking"]),
        Entry("sob", "😭", keywords: ["cry", "sad", "tears"]),
        Entry("sweat_smile", "😅", keywords: ["phew", "relief"]),
        Entry("raised_hands", "🙌", keywords: ["hooray", "celebrate"]),
        Entry("ok_hand", "👌", keywords: ["okay", "perfect"]),
        Entry("muscle", "💪", keywords: ["strong", "flex"]),
        Entry("100", "💯", keywords: ["hundred", "perfect"]),
        Entry("warning", "⚠️", keywords: ["caution", "alert"]),
        Entry("x", "❌", keywords: ["cross mark", "no", "cancel"])
    ]
    // Keep frequent reactions and their search keywords first. Each bundled row
    // contains a Unicode glyph, the Mattermost name, then any aliases.
    private static let builtins: [Entry] = {
        guard let url = Bundle.main.url(forResource: "StandardEmoji", withExtension: "tsv"),
              let data = try? String(contentsOf: url, encoding: .utf8) else { return common }
        var entries = common
        var seen = Set(common.flatMap { [$0.name] + $0.aliases })
        for row in data.split(separator: "\n") {
            let fields = row.split(separator: "\t")
            guard let glyph = fields.first else { continue }
            let names = fields.dropFirst().map(String.init).filter { seen.insert($0).inserted }
            guard let name = names.first else { continue }
            entries.append(Entry(name, String(glyph), aliases: Array(names.dropFirst())))
        }
        return entries
    }()

    private static let unicodeByName = Dictionary(uniqueKeysWithValues: builtins.flatMap { entry in
        ([entry.name] + entry.aliases).compactMap { name in entry.glyph.map { (name, $0) } }
    })
    static let standard = EmojiSearch(customNames: [])
    private let entries: [Entry]

    init(customNames: some Collection<String>) {
        entries = Self.builtins + customNames.sorted().compactMap { Self.unicode(for: $0) == nil ? Entry($0) : nil }
    }

    @concurrent static func loadCatalog(using client: MattermostClient) async throws -> ([String: String], EmojiSearch) {
        let entries = try await client.customEmoji()
        try Task.checkCancellation()
        let ids = Dictionary(entries.map { ($0.name, $0.id) }, uniquingKeysWith: { _, latest in latest })
        return (ids, EmojiSearch(customNames: ids.keys))
    }

    @concurrent static func cachedCatalog(at file: URL) async -> (ids: [String: String], index: EmojiSearch)? {
        guard let data = try? Data(contentsOf: file),
              let ids = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
        return (ids, EmojiSearch(customNames: ids.keys))
    }

    @concurrent static func saveCatalog(_ ids: [String: String], to file: URL) async {
        guard let data = try? JSONEncoder().encode(ids) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    static func unicode(for name: String) -> String? { unicodeByName[name] }
    static func insertion(for name: String) -> String { unicode(for: name) ?? ":\(name):" }

    func matches(_ rawQuery: String, exact: Bool = false) -> [String] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ":"))).lowercased()
        guard !query.isEmpty else { return entries.map(\.name) }
        let normalized = query.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        var ranked = Array(repeating: [String](), count: 4)
        for entry in entries {
            if entry.name == query || entry.aliases.contains(query) || entry.glyph == query { ranked[0].append(entry.name) }
            else if !exact {
                if entry.name.hasPrefix(query) { ranked[1].append(entry.name) }
                else if entry.searchTerms.contains(where: { $0.hasPrefix(normalized) }) { ranked[2].append(entry.name) }
                else if entry.searchTerms.contains(where: { $0.contains(normalized) }) { ranked[3].append(entry.name) }
            }
        }
        return ranked.flatMap { $0 }
    }
}

struct EmojiGlyph: View {
    let name: String
    let size: CGFloat
    let store: EmojiStore?

    var body: some View {
        Group {
            if let symbol = EmojiSearch.unicode(for: name) { Text(verbatim: symbol).font(.system(size: size)) }
            else if let artwork = store?.artwork(named: name) { EmojiImage(artwork: artwork).frame(width: size, height: size) }
            else { Image(systemName: "face.dashed").foregroundStyle(.secondary) }
        }.accessibilityHidden(true)
    }
}

struct EmojiChooser: View {
    let select: (String) -> Void
    @Environment(EmojiStore.self) private var emoji: EmojiStore?
    @State private var query = ""
    var body: some View {
        let matches = (emoji?.searchIndex ?? .standard).matches(query)
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search emoji", text: $query).onSubmit {
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let name = matches.first { select(name) }
            }
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 6) {
                    ForEach(matches, id: \.self) { name in
                        Button { select(name) } label: {
                            EmojiGlyph(name: name, size: 22, store: emoji).frame(width: 29, height: 29).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(name).help(":\(name):")
                    }
                }
            }.frame(height: min(186, CGFloat(max(1, (matches.count + 5) / 6)) * 35))
        }.padding(12).frame(width: 248)
            .onAppear { emoji?.loadCatalog() }
    }
}

protocol InlineGIFCache {
    func artwork(for url: URL) -> EmojiArtwork?
    mutating func store(_ artwork: EmojiArtwork, for url: URL)
}

private final class InlineGIFMemoryCache: InlineGIFCache {
    private let cache = NSCache<NSURL, EmojiArtwork>()

    init() {
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func artwork(for url: URL) -> EmojiArtwork? {
        cache.object(forKey: url as NSURL)
    }

    func store(_ artwork: EmojiArtwork, for url: URL) {
        cache.setObject(artwork, forKey: url as NSURL, cost: artwork.byteCount)
    }
}

/// Standalone GIFs use a credential-free session. Wrapped GIFs stay on the
/// configured Mattermost proxy, even if the proxy fails.
actor InlineGIFLoader {
    static let shared = InlineGIFLoader()
    private static let limit = 8 * 1024 * 1024
    private var cache: any InlineGIFCache
    private let session: URLSession
    private let decoder = EmojiDecoder()

    init(configuration: URLSessionConfiguration = .ephemeral,
         cache: sending any InlineGIFCache = InlineGIFMemoryCache()) {
        self.cache = cache
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 20
        configuration.httpMaximumConnectionsPerHost = 3
        session = URLSession(configuration: configuration, delegate: MediaDelegate(), delegateQueue: nil)
    }

    // Use the inner URL for provider checks and deduplication only.
    nonisolated static func mediaURL(for url: URL) -> URL? {
        if accepts(url) { return url }
        guard url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil,
              url.path.hasSuffix("/api/v4/image"),
              let targets = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.filter({ $0.name == "url" }),
              targets.count == 1, let value = targets.first?.value,
              let media = URL(string: value), accepts(media) else { return nil }
        return media
    }

    private nonisolated static func accepts(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, url.pathExtension.lowercased() == "gif",
              let host = url.host?.lowercased() else { return false }
        return ["media.tenor.com", "c.tenor.com", "i.giphy.com", "media.giphy.com",
                "media0.giphy.com", "media1.giphy.com", "media2.giphy.com",
                "media3.giphy.com", "media4.giphy.com"].contains(host)
    }

    private final class MediaDelegate: NSObject, URLSessionDownloadDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if max(totalBytesWritten, totalBytesExpectedToWrite) > limit { downloadTask.cancel() }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    }

    func load(_ url: URL, client: MattermostClient? = nil) async throws -> EmojiArtwork {
        guard let media = Self.mediaURL(for: url) else { throw URLError(.unsupportedURL) }
        let data: Data
        if media == url {
            if let cached = cache.artwork(for: url) { return cached }
            data = try await directGIF(url)
        } else {
            guard let client, client.isImageProxy(url) else { throw URLError(.unsupportedURL) }
            if let cached = cache.artwork(for: url) { return cached }
            data = try await client.proxiedImage(for: media, byteLimit: Self.limit)
        }
        let result = try await decoder.decode(data, inlineGIF: true)
        cache.store(result, for: url)
        return result
    }

    private func directGIF(_ url: URL) async throws -> Data {
        let (file, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.limit
        else { throw URLError(.badServerResponse) }
        return try Data(contentsOf: file)
    }
}

struct InlineGIF: View {
    let url: URL
    let client: MattermostClient?
    @Environment(\.postActions) private var actions
    @State private var artwork: EmojiArtwork?

    var body: some View {
        let active = actions?.active != false
        Group {
            if let artwork, active {
                Link(destination: url) {
                    EmojiImage(artwork: artwork)
                        .frame(maxWidth: 320, maxHeight: 220)
                        .clipShape(.rect(cornerRadius: 8))
                }.buttonStyle(.plain).accessibilityLabel("Open GIF")
                    .contextMenu { CopyLinkButton(url: url) }
            } else { Color.clear.frame(height: 0) }
        }
        .task(id: active) {
            guard active, artwork == nil else { return }
            let image = try? await InlineGIFLoader.shared.load(url, client: client)
            if !Task.isCancelled { artwork = image }
        }
    }
}
