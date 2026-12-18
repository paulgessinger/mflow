import AppKit
import MFlowCore
import SwiftUI

private struct CompletionList: View {
    static let rowHeight: CGFloat = 28
    static let inset: CGFloat = 5

    let matches: [ComposerMatch]
    let selected: Int
    let trigger: Character
    let emoji: EmojiStore?
    let choose: (ComposerMatch) -> Void
    @State private var hovered: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(matches.enumerated()), id: \.element.id) { index, match in
                Button { choose(match) } label: {
                    ComposerMatchLabel(match: match, trigger: trigger, emoji: emoji)
                    .padding(.horizontal, 8).frame(height: Self.rowHeight)
                    .background(index == selected || hovered == match.id ? Color.accentColor.opacity(0.16) : .clear,
                                in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(index == selected ? .isSelected : [])
                    .onHover { inside in
                        if inside { hovered = match.id } else if hovered == match.id { hovered = nil }
                    }
            }
        }
        .padding(Self.inset).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.separator, lineWidth: 1).allowsHitTesting(false) }
    }
}

private final class CompletionPanel: NSPanel {
    var matches: [ComposerMatch] = []
    var choose: ((ComposerMatch) -> Void)?
    private var pressedID: String?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // A field editor must remain first responder in its own window throughout the click.
    // Process pointer clicks in the panel; the SwiftUI buttons still handle accessibility presses.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            pressedID = match(at: event.locationInWindow)?.id
        case .leftMouseDragged:
            break
        case .leftMouseUp:
            let pressed = pressedID
            pressedID = nil
            if let match = match(at: event.locationInWindow), match.id == pressed { choose?(match) }
        default:
            super.sendEvent(event)
        }
    }

    private func match(at pointInWindow: CGPoint) -> ComposerMatch? {
        guard let contentView else { return nil }
        let point = contentView.convert(pointInWindow, from: nil)
        let rows = contentView.bounds.insetBy(dx: CompletionList.inset, dy: CompletionList.inset)
        guard rows.contains(point) else { return nil }
        let offset = contentView.isFlipped ? point.y - rows.minY : rows.maxY - point.y
        let index = Int(offset / CompletionList.rowHeight)
        return matches.indices.contains(index) ? matches[index] : nil
    }
}

/// Both composer controls keep first responder while their nonactivating suggestion panel is open.
class CompletingTextView: NSTextView {
    private weak var store: ChatStore?
    private var channelID: String?
    private var rootID: String?
    private var mentionPosts: [MMPost] = []
    private var token: ComposerToken?
    private var matches: [ComposerMatch] = []
    private var navigated = false
    private var selected = 0
    private var search: Task<Void, Never>?
    private var panel: CompletionPanel?

    func configureCompletion(store: ChatStore, channelID: String, rootID: String?, posts: [MMPost]) {
        mentionPosts = posts
        if self.store !== store || self.channelID != channelID || self.rootID != rootID {
            self.rootID = rootID
            resetCompletion()
            self.store = store
            self.channelID = channelID
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: self)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        resetCompletion()
        if let window {
            center.addObserver(self, selector: #selector(selectionChanged(_:)), name: NSTextView.didChangeSelectionNotification, object: self)
            center.addObserver(self, selector: #selector(windowResignedKey(_:)), name: NSWindow.didResignKeyNotification, object: window)
        }
    }

    @objc private func selectionChanged(_ note: Notification) { updateCompletion() }
    @objc private func windowResignedKey(_ note: Notification) { resetCompletion() }
    override func didChangeText() { super.didChangeText(); updateCompletion() }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { resetCompletion() }
        return resigned
    }

    override func insertText(_ value: Any, replacementRange: NSRange) {
        let range = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
        if !hasMarkedText(), range.length == 0, let input = value as? String,
           input.count == 1, let character = input.first, character.isWhitespace || ".,!?;".contains(character),
           let caret = Range(range, in: string)?.lowerBound,
           let match = ComposerToken.smiley(atEndOf: string[..<caret]) {
            super.insertText(match.emoji + input, replacementRange: match.range)
        } else {
            super.insertText(value, replacementRange: replacementRange)
        }
    }

    override func keyDown(with event: NSEvent) {
        if panel != nil, !hasMarkedText(), event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) {
            switch event.keyCode {
            case 53: closePanel(); return // Escape leaves the token as typed.
            case 125, 126:
                navigated = true
                selected = (selected + (event.keyCode == 125 ? 1 : matches.count - 1)) % matches.count
                showPanel()
                return
            case 36, 76:
                if token?.closedShortcode == true {
                    // The user already finished typing this shortcode. Return sends the draft normally.
                    resetCompletion()
                } else { choose(matches[selected]); return }
            case 48: choose(matches[selected]); return // Tab
            default: break
            }
        }
        handleEditingKey(event)
    }

    func handleEditingKey(_ event: NSEvent) { super.keyDown(with: event) }

    private func updateCompletion() {
        guard window?.firstResponder === self, !hasMarkedText(), selectedRanges.count == 1,
              let next = ComposerToken(string, selection: selectedRange()),
              let store, let channelID else { resetCompletion(); return }
        guard token != next else { return }
        search?.cancel()
        navigated = false
        token = next
        if next.trigger == "@" {
            let people = store.peopleSuggestions(channelID: channelID, rootID: rootID, posts: mentionPosts)
            setMatches(people.matches(next.query), preserveSelection: false)
            guard !next.query.isEmpty, !store.isOffline, let client = store.client else { return }
            search = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(180))
                    let results = try await client.searchPeople(next.query, channelID: channelID)
                    try Task.checkCancellation()
                    guard let self, self.token == next, self.store?.client === client else { return }
                    self.setMatches(people.matches(next.query, members: results), preserveSelection: self.navigated)
                } catch {}
            }
        } else if next.trigger == ":" {
            // Return should send a complete smiley, not accept an unrelated shortcode.
            if next.range.location + next.range.length == selectedRange().location,
               let caret = Range(selectedRange(), in: string)?.lowerBound,
               ComposerToken.smiley(atEndOf: string[..<caret]) != nil {
                closePanel()
                return
            }
            setMatches(store.emojiSuggestions(for: next))
            if store.emoji.catalog == nil {
                search = Task { [weak self, store] in
                    await store.emoji.waitForCatalog()
                    guard !Task.isCancelled, let self, self.token == next else { return }
                    self.setMatches(store.emojiSuggestions(for: next))
                }
            }
        } else {
            setMatches(store.channelSuggestions(for: next, channelID: channelID))
        }
    }

    private func setMatches(_ next: [ComposerMatch], preserveSelection: Bool = true) {
        let prior = preserveSelection && matches.indices.contains(selected) ? matches[selected] : nil
        matches = next
        if navigated, token?.trigger == "@", let prior, !matches.contains(where: { $0.id == prior.id }) {
            matches.insert(prior, at: min(selected, matches.count))
            if matches.count > 7 { matches.removeLast() }
        }
        selected = matches.firstIndex { $0.id == prior?.id } ?? 0
        if matches.isEmpty { closePanel() } else { showPanel() }
    }

    private func choose(_ match: ComposerMatch) {
        guard let token, token == ComposerToken(string, selection: selectedRange()),
              let (replacement, range) = token.insertion(of: match.value, into: string) else { resetCompletion(); return }
        resetCompletion()
        insertText(replacement, replacementRange: range)
        // With adjacent punctuation the caret still touches the completed token.
        // Suppress it until the user edits or moves to a different token.
        closePanel()
        self.token = ComposerToken(string, selection: selectedRange())
    }

    private func resetCompletion() {
        token = nil
        closePanel()
    }

    private func closePanel() {
        search?.cancel()
        search = nil
        matches = []
        selected = 0
        if let panel { panel.parent?.removeChildWindow(panel); panel.orderOut(nil); self.panel = nil }
    }

    private func showPanel() {
        guard let token, let window, let screen = window.screen, !matches.isEmpty else { return }
        let popup = panel ?? CompletionPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                             backing: .buffered, defer: false)
        let choose: (ComposerMatch) -> Void = { [weak self] in self?.choose($0) }
        popup.matches = matches
        popup.choose = choose
        let list = CompletionList(matches: matches, selected: selected, trigger: token.trigger, emoji: store?.emoji, choose: choose)
        if let host = popup.contentView as? NSHostingView<CompletionList> { host.rootView = list }
        else {
            popup.contentView = NSHostingView(rootView: list)
            popup.isOpaque = false
            popup.backgroundColor = .clear
            popup.hasShadow = true
            popup.becomesKeyOnlyIfNeeded = true
            popup.animationBehavior = .none
            popup.isReleasedWhenClosed = false
        }
        popup.setAccessibilityLabel(token.suggestionsLabel)
        let caret = firstRect(forCharacterRange: NSRange(location: token.range.location, length: 0), actualRange: nil)
        let available = screen.visibleFrame
        let width = min(300, available.width)
        let height = CGFloat(matches.count) * CompletionList.rowHeight + 2 * CompletionList.inset
        let x = max(available.minX, min(caret.minX, available.maxX - width))
        let y = caret.maxY + 5 + height <= available.maxY ? caret.maxY + 5 : max(available.minY, caret.minY - height - 5)
        popup.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        if panel == nil {
            panel = popup
            window.addChildWindow(popup, ordered: .above)
            popup.orderFront(nil)
        }
    }
}
