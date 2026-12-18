import AppKit
import MFlowCore
import Observation
import SwiftUI

/// Reusable row for the common combination of a paragraph and an optional image.
/// Rows needing richer inline rendering use the same SwiftUI views as threads.
@MainActor
final class NativeMessageCell: NSTableCellView {
    private static let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    private static let headerHeight = ceil(font.ascender - font.descender)
    private static let inset: CGFloat = 8 + 10
    private static let leading = inset + 30 + 9
    private static let colors: [NSColor] = [.systemTeal, .systemPurple, .systemIndigo, .systemBlue, .systemPink, .systemBrown]

    private final class MessageFieldCell: NSTextFieldCell {
        // AppKit flushes pending replacements synchronously when focus returns
        // to the composer. Keep those checks off read-only transcript text
        // without changing the window's shared editor for editable fields.
        private lazy var selectionEditor: NSTextView = {
            let editor = NSTextView()
            editor.isFieldEditor = true
            editor.isAutomaticTextReplacementEnabled = false
            return editor
        }()

        override func fieldEditor(for controlView: NSView) -> NSTextView? { selectionEditor }
    }

    private final class MessageField: NSTextField {
        override class var cellClass: AnyClass? {
            get { MessageFieldCell.self }
            set {}
        }
        weak var composer: ComposerFocus?

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            composer?.focus(after: event, in: self)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            if let editor = currentEditor() as? NSTextView, editor.selectedRange().length != 0 { return super.menu(for: event) }
            let point = convert(event.locationInWindow, from: nil)
            if let link = linkRegions().first(where: { $0.rect.contains(point) }) {
                let menu = NSMenu()
                menu.addItem(CopyLinkMenuItem(url: link.url))
                return menu
            }
            return (superview as? NativeMessageCell)?.messageActions.menu() ?? super.menu(for: event)
        }

        // Match the field's wrapping and two-point side padding. A single bounding
        // box around a wrapped link would also cover unrelated text on either end.
        func linkRegions() -> [MessageLinkRegion] {
            let text = attributedStringValue
            var links: [(URL, NSRange)] = []
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                if let url = value as? URL { links.append((url, range)) }
            }
            guard !links.isEmpty else { return [] }
            let storage = NSTextStorage(attributedString: text)
            let layout = NSLayoutManager()
            let container = NSTextContainer(size: bounds.size)
            container.lineFragmentPadding = 2
            layout.addTextContainer(container)
            storage.addLayoutManager(layout)
            defer { storage.removeLayoutManager(layout) }
            var regions: [MessageLinkRegion] = []
            for (url, range) in links {
                let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                // TextKit extends multi-line selection rects to the right margin.
                // Limit each request to one line, omitting its trailing spaces.
                layout.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, line, _ in
                    var part = NSIntersectionRange(glyphs, line)
                    while part.length > 0, layout.propertyForGlyph(at: NSMaxRange(part) - 1).contains(.elastic) {
                        part.length -= 1
                    }
                    guard part.length > 0 else { return }
                    layout.enumerateEnclosingRects(forGlyphRange: part,
                        withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                        if !rect.isEmpty { regions.append(MessageLinkRegion(url: url, rect: rect)) }
                    }
                }
            }
            return regions
        }
    }

    private let author = NSButton(title: "", target: nil, action: nil)
    private var authorLabel = NSAttributedString(string: "")
    private var statusBadge: NSTextField?
    private let timestamp = NSTextField(labelWithString: "")
    private let authorHover = MessageLinkTrackingView()
    private let avatarHover = MessageLinkTrackingView()
    private let message = NativeMessageCell.makeMessageField()
    private weak var viewport: TranscriptHoverRegion?
    private var inlineHover: MessageLinkTrackingView?
    private var hovered = false
    private var preview: TranscriptImageView?
    private var file: MMFile?
    private weak var attachments: AttachmentStore?
    private var grouped = true
    private var sending = false
    private var active = false
    private var avatar: CGImage?
    private var initials = NSAttributedString(string: "")
    private var tint = NSColor.clear
    private var authorURL: URL?
    private var profileTask: Task<Void, Never>?
    #if MFLOW_TRANSCRIPT_BENCHMARK
    var frameMarker: NSColor? { didSet { needsDisplay = true } }
    #endif
    lazy var messageActions = NativeMessageActions(cell: self)

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Draw the label in the same place whether the accessible button is
        // mounted or the row is moving. AppKit tints detached buttons differently.
        author.isTransparent = true
        author.isBordered = false
        author.alignment = .left
        author.font = .systemFont(ofSize: Self.font.pointSize, weight: .semibold)
        author.target = self
        author.action = #selector(openAuthor)
        author.setAccessibilityRole(.link)
        author.setAccessibilityHelp(String(localized: "Open direct message"))
        timestamp.font = .preferredFont(forTextStyle: .caption1)
        timestamp.textColor = .secondaryLabelColor
        authorHover.mode = .author
        avatarHover.mode = .avatar
        installControls()
    }

    // Newly exposed rows can draw their existing NSCells directly during
    // momentum. Keep the same content, metrics and avatar as the live controls.
    var controlsDeferred: Bool { message.superview == nil }

    func deferControls() {
        guard !controlsDeferred else { return }
        if hovered { setHovered(false) }
        author.removeFromSuperview()
        statusBadge?.removeFromSuperview()
        timestamp.removeFromSuperview()
        authorHover.removeFromSuperview()
        avatarHover.removeFromSuperview()
        message.removeFromSuperview()
    }

    func installControls() {
        guard controlsDeferred else { return }
        addSubview(author)
        if let statusBadge { addSubview(statusBadge) }
        addSubview(timestamp)
        addSubview(authorHover)
        addSubview(avatarHover)
        addSubview(message)
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // A click can stop momentum before the idle notification arrives.
        if controlsDeferred, frame.contains(point), let event = NSApp.currentEvent, event.window === window,
           event.type == .leftMouseDown || event.type == .rightMouseDown {
            installControls()
        }
        return super.hitTest(point)
    }

    required init?(coder: NSCoder) { nil }
    deinit { profileTask?.cancel() }

    override func menu(for event: NSEvent) -> NSMenu? {
        messageActions.menu() ?? super.menu(for: event)
    }

    private static func makeMessageField() -> MessageField {
        let field = MessageField(wrappingLabelWithString: "")
        field.font = font
        field.isSelectable = true
        field.allowsEditingTextAttributes = true
        return field
    }

    // Share classification and formatting between measurement, display and reuse.
    // A nil result is cached too, so scrolling a rich message won't reparse it.
    private final class Paragraph {
        let value: NSAttributedString?
        init(_ value: NSAttributedString?) { self.value = value }
    }

    private static let sizingField = makeMessageField()
    private static let paragraphs: NSCache<NSString, Paragraph> = {
        let cache = NSCache<NSString, Paragraph>()
        cache.countLimit = 1024
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    static func clearCache() {
        paragraphs.removeAllObjects()
        sizingField.stringValue = ""
    }

    static func supports(_ post: MMPost) -> Bool {
        guard !post.userID.isEmpty, post.files.count <= 1, post.fileIDs.count <= 1 else { return false }
        if let id = post.fileIDs.first, post.files.first?.id != id { return false }
        if let file = post.files.first, !file.isImage { return false }
        return post.message.isEmpty ? !post.files.isEmpty : paragraph(post.message) != nil
    }

    private static func paragraph(_ source: String) -> NSAttributedString? {
        let key = source as NSString
        if let hit = paragraphs.object(forKey: key) { return hit.value }
        let value = format(source)
        paragraphs.setObject(Paragraph(value), forKey: key, cost: source.utf8.count + (value?.length ?? 0) * 2)
        return value
    }

    private static func format(_ source: String) -> NSAttributedString? {
        if MessageInline.isEmojiOnly(source) {
            return NSAttributedString(string: source, attributes: [
                .font: NSFont.systemFont(ofSize: MessageInline.largeEmojiSize), .foregroundColor: NSColor.labelColor,
            ])
        }
        let result = NSMutableAttributedString(string: "")
        for block in ChannelMarkdown.blocks(source) {
            guard case let .paragraph(line) = block,
                  MessageInline.prepare(line, marker: "\u{fffc}").1.isEmpty,
                  let paragraph = inlineText(line) else { return nil }
            if result.length > 0 {
                result.append(NSAttributedString(string: "\n", attributes: [.font: font]))
                let style = NSMutableParagraphStyle()
                style.paragraphSpacingBefore = 5
                paragraph.addAttribute(.paragraphStyle, value: style,
                                       range: (paragraph.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0)))
            }
            result.append(paragraph)
        }
        return result.length > 0 ? result : nil
    }

    private static func inlineText(_ line: String) -> NSMutableAttributedString? {
        if line.localizedCaseInsensitiveContains(".gif"), !MessageInline.gifURLs(in: line).isEmpty { return nil }
        let text = MessageInline.attributed(line)
        let result = NSMutableAttributedString(string: "")
        for run in text.runs {
            let value = String(text[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            guard run.imageURL == nil, intent.contains(.code) || !MessageInline.containsShortcode(value) else { return nil }
            let weight: NSFont.Weight = intent.contains(.stronglyEmphasized) ? .bold : .regular
            var face = intent.contains(.code)
                ? NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: weight)
                : NSFont.systemFont(ofSize: font.pointSize, weight: weight)
            if intent.contains(.emphasized) { face = NSFontManager.shared.convert(face, toHaveTrait: .italicFontMask) }
            var attributes: [NSAttributedString.Key: Any] = [.font: face, .foregroundColor: NSColor.labelColor]
            if let link = run.link {
                if MessagePermalink.candidateID(link) != nil { return nil }
                // Let the selectable field handle web URLs. Workspace references
                // need the team's navigation context and profile popovers.
                guard let scheme = link.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) else { return nil }
                attributes[.link] = link
                attributes[.foregroundColor] = NSColor.linkColor
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            result.append(NSAttributedString(string: value, attributes: attributes))
        }
        return result
    }

    private static func bodyTop(grouped: Bool) -> CGFloat { grouped ? 2 : 7 + headerHeight + 4 }
    private static func contentWidth(_ width: CGFloat) -> CGFloat { max(1, width - leading - inset) }

    static func height(post: MMPost, grouped: Bool, store: ChatStore, width: CGFloat) -> CGFloat {
        var height = bodyTop(grouped: grouped)
        let available = contentWidth(width)
        if !post.message.isEmpty, let text = paragraph(post.message) {
            sizingField.attributedStringValue = text
            // NSTextField has two points of horizontal padding on each side.
            let rect = NSRect(x: 0, y: 0, width: available + 4, height: CGFloat.greatestFiniteMagnitude)
            height += sizingField.cell!.cellSize(forBounds: rect).height
        }
        if let file = post.files.first {
            if !post.message.isEmpty { height += 4 }
            height += TranscriptImageView.size(file: file, store: store.attachments, availableWidth: available).height
        }
        return max(grouped ? 23 : 41, ceil(height + (grouped ? 2 : 4)))
    }

    func bind(post: MMPost, grouped: Bool, sending: Bool = false, store: ChatStore, avatars: AvatarStore? = nil, environment: EnvironmentValues,
              files: @escaping () -> [MMFile], sizeChanged: @escaping () -> Void) {
        message.composer = environment.composerFocus
        profileTask?.cancel()
        self.grouped = grouped
        self.sending = sending
        if hovered { clearInlineHover() }
        author.isHidden = grouped
        timestamp.isHidden = grouped
        authorHover.isHidden = grouped
        avatarHover.isHidden = grouped
        if grouped {
            clearHeader()
        } else {
            bindHeader(post, store: store, avatars: avatars, environment: environment)
        }
        message.isHidden = post.message.isEmpty
        if post.message.isEmpty { message.stringValue = "" }
        else if let text = Self.paragraph(post.message) { message.attributedStringValue = text }
        else { message.stringValue = post.message }

        file = post.files.first
        attachments = store.attachments
        if let file {
            let image = preview ?? TranscriptImageView(frame: .zero)
            if preview == nil {
                addSubview(image, positioned: .below, relativeTo: controlsDeferred ? nil : message)
                preview = image
            }
            image.isHidden = false
            image.bind(file: file, store: store.attachments, state: environment.attachmentWindow,
                       owner: environment.attachmentSpaceOwner, files: files, sizeChanged: sizeChanged)
        } else {
            preview?.reset()
            preview?.isHidden = true
        }
        needsLayout = true
        needsDisplay = true
    }

    private func bindHeader(_ post: MMPost, store: ChatStore, avatars: AvatarStore?, environment: EnvironmentValues) {
        let id = post.userID
        authorURL = MessageReference.author(id).url
        authorHover.activate = { [openURL = environment.openURL] url in openURL(url) }
        let region = environment.transcriptHoverRegion
        for tracker in [authorHover, avatarHover] {
            tracker.updateViewport(region, frame: region?.frameInWindow, containsPointer: true)
        }
        authorHover.profileStore = environment.profileStore ?? store
        authorHover.teamID = environment.messageTeamID
        avatarHover.profileStore = environment.profileStore
        timestamp.stringValue = sending ? String(localized: "Sending…") : post.createdAt.formatted(date: .omitted, time: .shortened)
        tint = Self.colors[id.utf8.reduce(0) { ($0 + Int($1)) % Self.colors.count }]
        let fallback = "Member " + String(id.prefix(6))
        updateHeader(name: store.users[id]?.displayName ?? fallback, image: avatars?.userImage(id),
                     status: store.users[id]?.customStatus)
        // A cell can be recycled while a profile request is still in flight.
        profileTask = Task { [weak self, weak store] in
            let changes = Observations { [weak store] in
                (store?.users[id]?.displayName ?? fallback, avatars?.userImage(id), store?.users[id]?.customStatus)
            }
            for await (name, image, status) in changes {
                guard let self, !Task.isCancelled else { return }
                self.updateHeader(name: name, image: image, status: status)
            }
        }
    }

    private func updateHeader(name: String, image: CGImage?, status: MMCustomStatus?) {
        if let status {
            let badge = statusBadge ?? NSTextField(labelWithString: "")
            if statusBadge == nil {
                badge.font = Self.font
                statusBadge = badge
                if !controlsDeferred { addSubview(badge) }
            }
            if badge.stringValue != status.symbol {
                badge.stringValue = status.symbol
                needsLayout = true
            }
            badge.toolTip = status.tooltip
            badge.setAccessibilityLabel(status.tooltip)
        } else if statusBadge != nil {
            statusBadge?.removeFromSuperview()
            statusBadge = nil
            needsLayout = true
        }
        guard author.title != name || avatar !== image else { return }
        if author.title != name {
            author.title = name
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            authorLabel = NSAttributedString(string: name, attributes: [
                .font: author.font ?? Self.font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
            let words = name.split(whereSeparator: { $0.isWhitespace || $0 == "," })
            let letters = words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
            initials = NSAttributedString(string: letters.isEmpty ? "?" : letters, attributes: [
                .font: NSFont.systemFont(ofSize: 30 * 0.37, weight: .semibold), .foregroundColor: NSColor.white])
            needsLayout = true
        }
        avatar = image
        needsDisplay = true
    }

    @objc private func openAuthor() {
        if let authorURL, active { authorHover.activate?(authorURL) }
    }

    private func clearHeader() {
        profileTask?.cancel()
        profileTask = nil
        statusBadge?.removeFromSuperview()
        statusBadge = nil
        authorURL = nil
        avatar = nil
        authorHover.activate = nil
        authorHover.profileStore = nil
        avatarHover.profileStore = nil
        authorHover.regions = []
        avatarHover.regions = []
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        messageActions.drawHighlight()
        #if MFLOW_TRANSCRIPT_BENCHMARK
        if let frameMarker {
            frameMarker.setFill()
            NSRect(x: bounds.maxX - 28, y: bounds.midY - 6, width: 20, height: 12).fill()
        }
        #endif
        if controlsDeferred {
            if let statusBadge, !statusBadge.isHidden, dirtyRect.intersects(statusBadge.frame) {
                statusBadge.cell?.draw(withFrame: statusBadge.frame, in: self)
            }
            if !grouped, dirtyRect.intersects(timestamp.frame) {
                timestamp.cell?.draw(withFrame: timestamp.frame, in: self)
            }
            if !message.isHidden, dirtyRect.intersects(message.frame) {
                message.cell?.draw(withFrame: message.frame, in: self)
            }
        }
        if grouped && sending {
            NSImage(systemSymbolName: "clock", accessibilityDescription: String(localized: "Sending"))?
                .draw(in: NSRect(x: Self.leading - 21, y: bounds.midY - 6, width: 12, height: 12))
        }
        guard !grouped else { return }
        if dirtyRect.intersects(author.frame) { authorLabel.draw(in: author.frame) }
        let rect = avatarHover.frame
        guard rect.intersects(dirtyRect) else { return }
        if let avatar, let context = NSGraphicsContext.current?.cgContext {
            let scale = rect.width / CGFloat(min(avatar.width, avatar.height))
            let w = CGFloat(avatar.width) * scale, h = CGFloat(avatar.height) * scale
            context.saveGState()
            context.addEllipse(in: rect)
            context.clip()
            context.translateBy(x: rect.midX, y: rect.midY)
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .high
            context.draw(avatar, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
            context.restoreGState()
        } else {
            tint.setFill()
            NSBezierPath(ovalIn: rect).fill()
            let size = initials.size()
            initials.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
        }
    }

    override func layout() {
        super.layout()
        messageActions.layout()
        let width = Self.contentWidth(bounds.width)
        if !grouped {
            let authorWidth = min(width, ceil(author.intrinsicContentSize.width))
            author.frame = NSRect(x: Self.leading, y: 7, width: authorWidth, height: Self.headerHeight)
            authorHover.frame = author.frame
            avatarHover.frame = NSRect(x: Self.inset, y: 7, width: 30, height: 30)
            var headerEnd = author.frame.maxX
            if let statusBadge {
                let badgeWidth = ceil(statusBadge.intrinsicContentSize.width)
                statusBadge.isHidden = authorWidth + badgeWidth > width
                if !statusBadge.isHidden {
                    statusBadge.frame = NSRect(x: headerEnd, y: 7, width: badgeWidth, height: Self.headerHeight)
                    headerEnd = statusBadge.frame.maxX
                }
            }
            timestamp.frame = NSRect(x: headerEnd + 4, y: 7 + Self.headerHeight - timestamp.intrinsicContentSize.height,
                                     width: max(0, width - (headerEnd - Self.leading) - 2), height: timestamp.intrinsicContentSize.height)
            updateLinks()
        }
        let top = Self.bodyTop(grouped: grouped)
        var bottom = bounds.height - (grouped ? 2 : 4)
        if let file, let attachments, let preview {
            let size = TranscriptImageView.size(file: file, store: attachments, availableWidth: width)
            let y = max(top, bottom - size.height)
            preview.frame = NSRect(x: Self.leading, y: y, width: size.width, height: size.height)
            bottom = y - 4
            updatePreview()
        }
        message.frame = NSRect(x: Self.leading - 2, y: top, width: width + 4, height: max(0, bottom - top))
        if hovered, inlineHover?.frame != message.frame { updateInlineHover() }
    }

    func setHovered(_ hovered: Bool, viewport: TranscriptHoverRegion? = nil) {
        self.hovered = hovered && active && !controlsDeferred
        self.viewport = viewport
        messageActions.setHovered(self.hovered)
        if self.hovered { updateInlineHover() }
        else { clearInlineHover() }
    }

    private func clearInlineHover() {
        inlineHover?.removeFromSuperview()
        inlineHover = nil
    }

    // The viewport clears hover during scrolling. Only the row under the
    // pointer needs link geometry, and only linked text needs a tracking view.
    private func updateInlineHover() {
        guard !message.isHidden, !message.bounds.isEmpty else { clearInlineHover(); return }
        let regions = message.linkRegions()
        guard !regions.isEmpty else { clearInlineHover(); return }
        let tracker = inlineHover ?? MessageLinkTrackingView()
        tracker.frame = message.frame
        if inlineHover == nil {
            // Leave activate unset so clicks, selection and menus reach the field.
            tracker.updateViewport(viewport, frame: viewport?.frameInWindow, containsPointer: true)
            addSubview(tracker, positioned: .above, relativeTo: message)
            inlineHover = tracker
        }
        tracker.regions = regions
    }

    private func updateLinks() {
        guard let authorURL else { return }
        for view in [authorHover, avatarHover] {
            let links = active ? [MessageLinkRegion(url: authorURL, rect: view.bounds)] : []
            if view.regions != links { view.regions = links }
        }
    }

    private func updatePreview() {
        guard let preview, file != nil else { return }
        guard active, window != nil, !isHiddenOrHasHiddenAncestor, let clip = enclosingScrollView?.contentView else {
            preview.setVisible(false)
            return
        }
        preview.setVisible(clip.bounds.intersects(preview.convert(preview.bounds, to: clip)))
    }

    func updateVisibility(active: Bool) {
        if self.active != active {
            self.active = active
            if !active, hovered { setHovered(false) }
            author.isEnabled = active
            updateLinks()
        }
        updatePreview()
    }

    func reset() {
        hovered = false
        clearInlineHover()
        messageActions.reset()
        active = false
        clearHeader()
        author.title = ""
        authorLabel = NSAttributedString(string: "")
        timestamp.stringValue = ""
        message.stringValue = ""
        grouped = true
        file = nil
        attachments = nil
        preview?.reset()
        preview?.isHidden = true
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        reset()
    }
}
