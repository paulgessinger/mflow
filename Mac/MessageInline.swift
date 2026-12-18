#if os(macOS)
import AppKit
#else
import UIKit
#endif
import MFlowCore
import SwiftMath
import SwiftUI

@MainActor
enum MessageInline {
    #if os(macOS)
    nonisolated static let bodySize = NSFont.systemFontSize
    #else
    nonisolated static let bodySize = UIFont.labelFontSize
    #endif
    // Consume escapes, code spans and link destinations before looking for math.
    // The closing dollar rules keep pairs of prices such as "$5 and $10" literal.
    private static let tokens = try! NSRegularExpression(pattern: #"""
        (?x)
        \x24\x60([^\x60\n]+)\x60\x24
        | \\\((.+?)\\\)
        | \\[^\n]
        | (?<!\x60)(\x60+)(?!\x60)[\s\S]*?(?<!\x60)\3(?!\x60)
        | \]\((?:\\.|[^()\n]|\([^()\n]*\))*\)
        | (?<!\$)\$(?![\s$])((?:\\[^\n]|(?!\]\()[^\\$\x60\n])+?)(?<!\s)\$(?![\d$])
        """#)
    private static let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let references = try! NSRegularExpression(pattern:
        #"(?<![\p{L}\p{N}._@#~/])(?:@[a-zA-Z0-9](?:[a-zA-Z0-9._-]*[a-zA-Z0-9_-])?|[~#][a-zA-Z0-9][a-zA-Z0-9_-]*)"#)
    private static let shortcodes = try! NSRegularExpression(pattern: #":([a-zA-Z0-9_+-]+):"#)

    struct Formula {
        let source: String
        let latex: String
    }

    static func prepare(_ source: String, marker: String) -> (String, [Formula]) {
        guard source.contains("$") || source.contains(#"\("#) else { return (source, []) }
        var formulas: [Formula] = []
        var markdown = ""
        var start = source.startIndex
        for match in tokens.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let content = [1, 2, 4].compactMap({ Range(match.range(at: $0), in: source) }).first,
                  let range = Range(match.range, in: source) else { continue }
            markdown += source[start..<range.lowerBound] + marker
            formulas.append(Formula(source: String(source[range]), latex: String(source[content])))
            start = range.upperBound
        }
        markdown += source[start...]
        return (markdown, formulas)
    }

    private enum Piece {
        case literal(Text)
        case shortcode(String, Text, URL?)
    }

    private final class Prepared {
        let pieces: [Piece]
        let hasLinks: Bool
        init(pieces: [Piece], hasLinks: Bool) { self.pieces = pieces; self.hasLinks = hasLinks }
    }

    // Parsed content and typeset formulas are independent of the current workspace's emoji catalog.
    private static let prepared: NSCache<NSString, Prepared> = {
        let cache = NSCache<NSString, Prepared>()
        cache.countLimit = 1024
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    static func clearCache() {
        prepared.removeAllObjects()
        #if os(macOS)
        NativeMessageCell.clearCache()
        #endif
    }

    static let largeEmojiSize: CGFloat = 32

    static func isEmojiOnly(_ source: String, resolvesShortcode: (String) -> Bool = { _ in false }) -> Bool {
        var remaining = source[...]
        var count = 0
        while let character = remaining.popFirst() {
            if character.isWhitespace { continue }
            count += 1
            guard count <= 3 else { return false }
            if character == ":" {
                guard let end = remaining.firstIndex(of: ":"),
                      resolvesShortcode(String(remaining[..<end])) else { return false }
                remaining = remaining[remaining.index(after: end)...]
            } else {
                // Count grapheme clusters so flags, skin tones and joined emoji stay together.
                let scalars = character.unicodeScalars
                guard let first = scalars.first, first.properties.isEmoji,
                      !scalars.contains("\u{FE0E}"),
                      first.properties.isEmojiPresentation || scalars.contains("\u{FE0F}") || scalars.contains("\u{20E3}")
                else { return false }
            }
        }
        return count > 0
    }

    static func containsShortcode(_ source: String) -> Bool {
        source.contains(":") && shortcodes.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) != nil
    }

    static func text(_ source: String, size: CGFloat = bodySize, emoji: EmojiStore? = nil) -> Text {
        render(source, size: size, emoji: emoji).text
    }

    struct Rendered {
        var text = Text(verbatim: "")
        var animated: [String: EmojiArtwork] = [:]
        let hasLinks: Bool
    }

    static func render(_ source: String, size: CGFloat, emoji: EmojiStore?, animate: Bool = false) -> Rendered {
        let content = parsed(source, size: size)
        var result = Rendered(hasLinks: content.hasLinks)
        for piece in content.pieces {
            let text: Text
            switch piece {
            case let .literal(literal): text = literal
            case let .shortcode(name, fallback, url):
                if let artwork = emoji?.artwork(named: name) {
                    if animate && artwork.isAnimated {
                        result.animated[name] = artwork
                        text = linked(artwork.glyph(name: name, size: size + 1, placeholder: true).customAttribute(InlineEmoji(name: name)), to: url)
                    } else { text = linked(artwork.glyph(name: name, size: size + 1), to: url) }
                } else { text = linked(fallback, to: url) }
            }
            if content.pieces.count == 1 { result.text = text }
            else { result.text = Text("\(result.text)\(text)") }
        }
        return result
    }

    private static func parsed(_ source: String, size: CGFloat) -> Prepared {
        let key = "\(size)|\(source)" as NSString
        if let cached = prepared.object(forKey: key) { return cached }
        var marker = "\u{fffc}"
        while source.contains(marker) { marker += "\u{fffc}" }
        let (markdown, formulas) = prepare(source, marker: marker)
        let formatted = attributed(markdown)
        let hasLinks = formatted.runs.contains { $0.link != nil }
        var remaining = formatted[formatted.startIndex..<formatted.endIndex]
        var pieces: [Piece] = []
        for formula in formulas {
            guard let range = remaining.range(of: marker) else { break }
            append(remaining[..<range.lowerBound], to: &pieces)
            var math = MathImage(latex: formula.latex, fontSize: size, textColor: .black, labelMode: .text)
            let (_, image, layout) = math.asImage()
            var equation = Text(verbatim: formula.source)
            if let image, let layout, image.size.width > 0, image.size.height > 0 {
                #if os(macOS)
                let glyph = Image(nsImage: image).renderingMode(.template)
                #else
                let glyph = Image(uiImage: image).renderingMode(.template)
                #endif
                equation = Text(glyph).baselineOffset(-layout.descent).accessibilityLabel(formula.latex)
            }
            pieces.append(.literal(equation))
            remaining = remaining[range.upperBound...]
        }
        append(remaining, to: &pieces)
        let result = Prepared(pieces: pieces, hasLinks: hasLinks)
        prepared.setObject(result, forKey: key, cost: source.utf8.count + 128 * pieces.count)
        return result
    }

    static func gifURLs(in markdown: String, client: MattermostClient? = nil) -> [URL] {
        var indices: [URL: Int] = [:]
        var links: [URL] = []
        // Foundation drops the image URL for [![alt](image)](page). For media
        // discovery only, remove the opening link bracket so the image survives.
        let source = markdown.replacingOccurrences(of: "[![", with: "![")
        for run in attributed(source, preserveImages: true).runs {
            guard let link = run.imageURL ?? run.link, let media = InlineGIFLoader.mediaURL(for: link) else { continue }
            // Native cell selection runs without a client. Validate the server at render time.
            if link != media, let client, !client.isImageProxy(link) { continue }
            if let index = indices[media] {
                if link != media { links[index] = link }
            } else {
                indices[media] = links.count
                links.append(link)
            }
        }
        return links
    }

    static func attributed(_ markdown: String, preserveImages: Bool = false) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var formatted = (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
        // SwiftUI otherwise renders only the alt text, indistinguishable from the message.
        if !preserveImages, markdown.contains("![") {
            for run in Array(formatted.runs).reversed() {
                guard let url = run.imageURL, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
                let alt = String(formatted[run.range].characters)
                var label = AttributedString("▧ " + (alt.isEmpty || alt == "\u{fffc}" ? "Open image" : alt))
                label.link = run.link ?? url
                formatted.replaceSubrange(run.range, with: label)
            }
        }
        addLinks(to: &formatted)
        return formatted
    }

    static func addLinks(to text: inout AttributedString) {
        let visible = String(text.characters)
        let bounds = NSRange(visible.startIndex..., in: visible)
        func canLink(_ range: Range<AttributedString.Index>) -> Bool {
            text[range].runs.allSatisfy { $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true }
        }
        for match in links?.matches(in: visible, range: bounds) ?? [] {
            guard let url = match.url, ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? ""),
                  let stringRange = Range(match.range, in: visible), let range = Range(stringRange, in: text),
                  canLink(range) else { continue }
            // Data detectors can interpret the dotted portion of a username as a domain.
            if stringRange.lowerBound > visible.startIndex, visible[visible.index(before: stringRange.lowerBound)] == "@" { continue }
            text[range].link = url
        }
        for match in references.matches(in: visible, range: bounds) {
            guard let stringRange = Range(match.range, in: visible), let range = Range(stringRange, in: text), canLink(range),
                  let reference = MessageReference(token: visible[stringRange]) else { continue }
            text[range].link = reference.url
        }
    }

    private static func linked(_ text: Text, to url: URL?) -> Text {
        if let url { return text.customAttribute(MessageLink(url: url)) }
        return text
    }

    private static func append(_ slice: AttributedSubstring, to pieces: inout [Piece]) {
        guard !slice.characters.isEmpty else { return }
        let string = AttributedString(slice)
        guard string.runs.contains(where: { $0.link != nil }) || string.characters.contains(":") else {
            pieces.append(.literal(Text(string)))
            return
        }
        for run in string.runs {
            let part = AttributedString(string[run.range])
            let url = run.link
            if !part.characters.contains(":") || run.inlinePresentationIntent?.contains(.code) == true {
                pieces.append(.literal(linked(Text(part), to: url)))
                continue
            }
            let visible = String(part.characters)
            var start = part.startIndex
            for match in shortcodes.matches(in: visible, range: NSRange(visible.startIndex..., in: visible)) {
                guard let token = Range(match.range, in: visible), let range = Range(token, in: part),
                      let captured = Range(match.range(at: 1), in: visible) else { continue }
                let name = String(visible[captured])
                if start < range.lowerBound { pieces.append(.literal(linked(Text(AttributedString(part[start..<range.lowerBound])), to: url))) }
                if let unicode = EmojiSearch.unicode(for: name) { pieces.append(.literal(linked(Text(verbatim: unicode), to: url))) }
                else { pieces.append(.shortcode(name, Text(AttributedString(part[range])), url)) }
                start = range.upperBound
            }
            if start < part.endIndex { pieces.append(.literal(linked(Text(AttributedString(part[start...])), to: url))) }
        }
    }
}

private struct InlineEmoji: TextAttribute { let name: String }

private struct MessageLink: TextAttribute { let url: URL }

struct MessageText: View {
    let source: String
    var size = MessageInline.bodySize
    @Environment(EmojiStore.self) private var emoji: EmojiStore?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion: Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.messageTeamID) private var teamID

    var body: some View {
        let rendered = MessageInline.render(source, size: size, emoji: emoji, animate: !reduceMotion)
        let text = rendered.text
        let linked = Group {
            if rendered.hasLinks {
                text
                #if os(macOS)
                    .modifier(LinkPointer())
                #endif
                    .environment(\.openURL, OpenURLAction { url in
                        if !teamID.isEmpty, MessageReference(url: url) != nil {
                            openURL(url.appending(queryItems: [.init(name: "team", value: teamID)]))
                        } else { openURL(url) }
                        return .handled
                    })
            } else { text }
        }
        if rendered.animated.isEmpty { linked }
        else {
            linked.overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { proxy in
                    let placements = layouts.flatMap { anchored in
                        let origin = proxy[anchored.origin]
                        return anchored.layout.flatMap { line in
                            line.flatMap { run -> [(EmojiArtwork, CGRect)] in
                                guard let name = run[InlineEmoji.self]?.name, let artwork = rendered.animated[name] else { return [] }
                                return run.map { (artwork, $0.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)) }
                            }
                        }
                    }
                    ForEach(Array(placements.enumerated()), id: \.offset) { _, placement in
                        let (artwork, rect) = placement
                        EmojiImage(artwork: artwork)
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                    }
                }
                .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

struct MessageLinkRects: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

struct CopyLinkButton: View {
    let url: URL

    var body: some View {
        Button("Copy Link", systemImage: "link") { Self.copy(url) }
    }

    #if os(macOS)
    static func copy(_ url: URL, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(url.absoluteString, forType: .string)
        pasteboard.setString(url.absoluteString, forType: .URL)
    }
    #else
    static func copy(_ url: URL) { UIPasteboard.general.url = url }
    #endif
}

#if os(macOS)
final class CopyLinkMenuItem: NSMenuItem {
    init(url: URL) {
        super.init(title: String(localized: "Copy Link"), action: #selector(copyLink), keyEquivalent: "")
        target = self
        representedObject = url
    }

    required init(coder: NSCoder) { super.init(coder: coder) }

    @MainActor @objc private func copyLink() {
        if let url = representedObject as? URL { CopyLinkButton.copy(url) }
    }
}

struct MessageLinkRegion: Equatable {
    let url: URL
    let rect: CGRect
}

private struct LinkPointer: ViewModifier {
    func body(content: Content) -> some View {
        content.overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            GeometryReader { proxy in
                let regions = layouts.flatMap { anchored in
                    let origin = proxy[anchored.origin]
                    return anchored.layout.flatMap { line in
                        line.compactMap { run -> MessageLinkRegion? in
                            guard let link = run[MessageLink.self] else { return nil }
                            return MessageLinkRegion(url: link.url, rect: run.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y))
                        }
                    }
                }
                LinkTracking(regions: regions)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .preference(key: MessageLinkRects.self, value: regions.map(\.rect))
            }
        }
    }
}

extension View {
    func authorHover(_ id: String?) -> some View {
        overlay {
            if let id, !id.isEmpty {
                GeometryReader { proxy in
                    LinkTracking(regions: [.init(url: MessageReference.author(id).url,
                                                 rect: CGRect(origin: .zero, size: proxy.size))], mode: .author)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
        }
    }

    @ViewBuilder func authorLink(_ id: String) -> some View {
        if id.isEmpty { self }
        else { modifier(AuthorLink(id: id)) }
    }
}

private struct AuthorLink: ViewModifier {
    @Environment(\.profileStore) private var store
    @Environment(\.messageTeamID) private var teamID
    let id: String
    @Environment(\.openURL) private var openURL
    func body(content: Content) -> some View {
        let url = MessageReference.author(id).url
        Button { openURL(url) } label: { content }
        .buttonStyle(.plain)
        .authorHover(id)
        .accessibilityAddTraits(.isLink)
        .accessibilityHint("Open direct message")
        .contextMenu {
            Button("Open in New Window", systemImage: "macwindow.badge.plus") {
                openURL(MessageReference.author(id).newWindowURL)
            }
            CopyLinkButton(url: MessageReference.author(id).copyURL(store: store, teamID: teamID))
        }
    }
}

struct LinkTracking: NSViewRepresentable {
    @Environment(\.messageTeamID) private var teamID
    enum Mode { case inline, author, avatar }
    @Environment(\.profileStore) private var store
    let regions: [MessageLinkRegion]
    var mode: Mode = .inline
    @Environment(\.openURL) private var openURL
    @Environment(\.transcriptHoverRegion) private var viewport

    func makeNSView(context: Context) -> MessageLinkTrackingView { MessageLinkTrackingView() }
    func updateNSView(_ view: MessageLinkTrackingView, context: Context) {
        view.mode = mode
        view.profileStore = store
        view.teamID = teamID
        view.updateViewport(viewport, frame: viewport?.frameInWindow, containsPointer: viewport?.containsPointer ?? true)
        if view.regions != regions { view.regions = regions }
        if mode == .inline { view.activate = { openURL($0) } } else { view.activate = nil }
    }
}

/// Own only the linked glyphs. A click activates the URL, while a drag is forwarded to the
/// underlying selectable text. VoiceOver uses the link attributes in the original Text.
final class MessageLinkTrackingView: NSView {
    private weak var viewport: TranscriptHoverRegion?
    private var viewportFrame: NSRect?
    private var viewportContainsPointer = true
    private var interactiveRect: NSRect { viewport?.visibleRect(in: self) ?? visibleRect }

    func updateViewport(_ region: TranscriptHoverRegion?, frame: NSRect?, containsPointer: Bool) {
        if viewport !== region || viewportFrame != frame {
            viewport = region
            viewportFrame = frame
            window?.invalidateCursorRects(for: self)
            updateTrackingAreas()
        }
        if viewportContainsPointer != containsPointer {
            viewportContainsPointer = containsPointer
            if containsPointer { updateHover() } else { hoveredURL = nil }
        }
    }
    var regions: [MessageLinkRegion] = [] {
        didSet {
            window?.invalidateCursorRects(for: self)
            updateHover()
        }
    }
    var mode: LinkTracking.Mode = .inline
    weak var profileStore: ChatStore?
    var teamID = ""
    private var profileHover: ProfileHover?
    private(set) var hoveredURL: URL? {
        didSet {
            guard oldValue != hoveredURL else { return }
            needsDisplay = true
            profileHover?.dismiss()
            guard let profileStore, let hoveredURL, let reference = MessageReference(url: hoveredURL),
                  let rect = regions.first(where: { $0.url == hoveredURL })?.rect else { return }
            if case .channel = reference { return }
            let hover = ProfileHover()
            profileHover = hover
            hover.show(reference, store: profileStore, anchor: self, rect: rect)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { hoveredURL = nil }
        super.viewWillMove(toWindow: newWindow)
    }
    var activate: ((URL) -> Void)?
    private var mouseDownEvent: NSEvent?
    private weak var selectionView: NSView?
    private var findingSelectionView = false
    private var area: NSTrackingArea?
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard activate != nil, !findingSelectionView, !isHidden else { return nil }
        let local = convert(point, from: superview)
        return interactiveRect.contains(local) && regions.contains { $0.rect.contains(local) } ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard interactiveRect.contains(point),
              let url = regions.first(where: { $0.rect.contains(point) })?.url else { return super.menu(for: event) }
        profileHover?.dismiss()
        let menu = NSMenu()
        let reference = MessageReference(url: url)
        if let reference {
            let item = menu.addItem(withTitle: String(localized: "Open in New Window"),
                                    action: #selector(openReferenceWindow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = reference.newWindowURL
        }
        menu.addItem(CopyLinkMenuItem(url: reference?.copyURL(store: profileStore, teamID: teamID) ?? url))
        return menu
    }

    @objc private func openReferenceWindow(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { activate?(url) }
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        selectionView = nil
    }

    override func mouseDragged(with event: NSEvent) {
        if let down = mouseDownEvent, let content = window?.contentView {
            mouseDownEvent = nil
            findingSelectionView = true
            selectionView = content.hitTest(content.convert(down.locationInWindow, from: nil))
            findingSelectionView = false
            selectionView?.mouseDown(with: down)
        }
        selectionView?.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownEvent = nil; selectionView = nil }
        if let selectionView { selectionView.mouseUp(with: event); return }
        guard let down = mouseDownEvent else { return }
        let start = convert(down.locationInWindow, from: nil)
        let end = convert(event.locationInWindow, from: nil)
        if interactiveRect.contains(start), interactiveRect.contains(end),
           let url = regions.first(where: { $0.rect.contains(start) })?.url,
           regions.contains(where: { $0.url == url && $0.rect.contains(end) }) { profileHover?.dismiss(); activate?(url) }
    }

    override func isAccessibilityElement() -> Bool { false }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard mode != .avatar else { return }
        let visible = interactiveRect
        for region in regions {
            let rect = visible.intersection(region.rect)
            if !rect.isEmpty { addCursorRect(rect, cursor: .pointingHand) }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        let rect = interactiveRect
        if area?.rect != rect {
            if let area { removeTrackingArea(area); self.area = nil }
            if !rect.isEmpty {
                let area = NSTrackingArea(rect: rect, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .cursorUpdate],
                                          owner: self, userInfo: nil)
                addTrackingArea(area)
                self.area = area
            }
        }
        updateHover()
    }

    private func updateHover(at location: NSPoint? = nil) {
        guard let window, !isHiddenOrHasHiddenAncestor else { hoveredURL = nil; return }
        let point = convert(location ?? window.mouseLocationOutsideOfEventStream, from: nil)
        guard interactiveRect.contains(point) else { hoveredURL = nil; return }
        hoveredURL = regions.first { region in
            mode == .avatar ? NSBezierPath(ovalIn: region.rect).contains(point) : region.rect.contains(point)
        }?.url
    }

    override func mouseMoved(with event: NSEvent) { updateHover(at: event.locationInWindow) }
    override func mouseEntered(with event: NSEvent) { updateHover(at: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { hoveredURL = nil }
    override func cursorUpdate(with event: NSEvent) {
        updateHover(at: event.locationInWindow)
        if mode != .avatar, hoveredURL != nil { NSCursor.pointingHand.set() }
        else { super.cursorUpdate(with: event) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard mode == .inline, let hoveredURL else { return }
        NSColor.linkColor.setFill()
        for region in regions where region.url == hoveredURL && dirtyRect.intersects(region.rect) {
            let rect = region.rect
            NSRect(x: rect.minX, y: rect.maxY - 1, width: rect.width, height: 1).fill()
        }
    }
}
#endif
