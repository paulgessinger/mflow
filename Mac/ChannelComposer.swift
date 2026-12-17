import AppKit
import MFlowCore
import SwiftUI

@MainActor
final class ComposerFocus {
    weak var editor: NSTextView?

    // AppKit tracks selection inside mouseDown. Leave the field editor in
    // control after a drag or a multi-click so Copy still targets the message.
    func focus(after down: NSEvent, in view: NSView) {
        guard down.clickCount == 1, down.modifierFlags.isDisjoint(with: [.control, .option, .command, .shift]),
              let window = view.window, editor?.window === window else { return }
        if let text = window.firstResponder as? NSTextView, text.selectedRange().length > 0 { return }
        focus()
    }

    func focus() {
        guard let editor, editor.isEditable, !editor.isHiddenOrHasHiddenAncestor,
              let window = editor.window, window.firstResponder !== editor else { return }
        window.makeFirstResponder(editor)
    }
}

extension EnvironmentValues {
    @Entry var composerFocus: ComposerFocus? = nil
}

struct ChannelComposer: View {
    let store: ChatStore
    let key: String
    let channelID: String
    let rootID: String?
    let placeholder: String
    @Binding var text: String
    let isSending: Bool
    let send: () async -> Void
    var autofocus = true
    var latestPosts: [MMPost] = []
    var mentionPosts: [MMPost]? = nil
    @Environment(\.messageEdit) private var transcriptEdit
    @State private var localEdit = ComposerMessageEdit()
    private var edit: ComposerMessageEdit { transcriptEdit ?? localEdit }
    @State private var editRequest: UUID?
    @State private var choosingEmoji = false
    @State private var previewing = false
    @State private var emojiInsertion: ComposerInsertion?

    var body: some View {
        let editing = edit.post != nil
        let input = editing ? Binding(get: { edit.text }, set: { edit.text = $0 }) : $text
        let prompt = editing ? String(localized: "Edit message") : placeholder
        VStack(alignment: .leading, spacing: 6) {
            if editing {
                HStack {
                    Label("Editing message", systemImage: "pencil").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { edit.cancel() }.buttonStyle(.borderless).help("Cancel edit (Esc)")
                }.font(.caption).padding(.horizontal, 4)
                if let error = edit.error { Text(verbatim: error).font(.caption).foregroundStyle(.red) }
            } else {
                RemoteDraftAttachments(store: store, key: key)
                if store.draftRequiresMattermost(in: key) {
                    Text("Send this draft in Mattermost to preserve its message options.").font(.caption)
                }
                StagedAttachmentStrip(store: store.attachments, key: key)
            }
            HStack(alignment: .bottom, spacing: 6) {
                if !editing {
                    Button { store.attachments.pickFiles(for: key) } label: {
                        Image(systemName: "plus").font(.system(size: 13, weight: .semibold))
                            .frame(width: 28, height: 28).background(.quaternary, in: Circle()).contentShape(Circle())
                    }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Attach files").help("Attach files").disabled(previewing)
                }
                ZStack(alignment: .topLeading) {
                    if previewing { ComposerPreview(text: input.wrappedValue) }
                    else if input.wrappedValue.isEmpty { Text(prompt).foregroundStyle(.secondary).lineLimit(1).padding(.top, 3).allowsHitTesting(false) }
                    ComposerEditor(store: store, channelID: channelID, rootID: rootID, posts: mentionPosts ?? latestPosts,
                                   text: input.wrappedValue, textChanged: { input.wrappedValue = $0 },
                                   accessibleName: prompt, autofocus: !previewing && (autofocus || editing), insertion: $emojiInsertion,
                                   editingPostID: edit.post?.id, cancelEdit: { edit.cancel() }, editLast: {
                        if !isSending && !editing { editRequest = UUID() }
                    }, submit: {
                        if canSend { submit() }
                    }, pasteFiles: { store.attachments.pasteFiles(from: $0, for: key) })
                    // Keep the native editor alive so preview preserves selection and undo history.
                    .frame(maxWidth: .infinity)
                    .frame(height: previewing ? 0 : nil)
                    .opacity(previewing ? 0 : 1)
                    .disabled(previewing).allowsHitTesting(!previewing).accessibilityHidden(previewing)
                }.padding(.vertical, 3)
                ComposerPreviewButton(text: input.wrappedValue, previewing: $previewing)
                Button { choosingEmoji = true } label: {
                    Image(systemName: "face.smiling").font(.system(size: 15)).frame(width: 28, height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Insert emoji").help("Insert emoji").disabled(previewing)
                    .popover(isPresented: $choosingEmoji) {
                        VStack {
                            EmojiChooser { name in
                                choosingEmoji = false
                                emojiInsertion = ComposerInsertion(text: EmojiSearch.insertion(for: name))
                            }
                            Button("Emoji & Symbols…") {
                                choosingEmoji = false
                                NSApp.orderFrontCharacterPalette(nil)
                            }.buttonStyle(.link).padding(.bottom, 10)
                        }
                    }
                Button(action: submit) {
                    ZStack {
                        if editing ? edit.saving : isSending { ProgressView().controlSize(.small) }
                        else { Image(systemName: editing ? "checkmark" : "arrow.up").font(.system(size: 13, weight: .bold)).foregroundStyle(.white) }
                    }
                    .frame(width: 28, height: 28)
                    .background(canSend ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Circle()).contentShape(Circle())
                }.buttonStyle(.plain).disabled(!canSend)
                    .accessibilityLabel(editing ? "Save changes" : "Send").help(editing ? "Save changes (Return)" : "Send (Return)")
            }
        }.disabled(edit.saving).padding(.horizontal, 8).padding(.vertical, 7)
            .glassEffect(.regular, in: .rect(cornerRadius: 21))
            .onChange(of: key) { previewing = false }
            .onChange(of: edit.post?.id) { previewing = false }
            .onChange(of: input.wrappedValue.isEmpty) { if input.wrappedValue.isEmpty { previewing = false } }
            .onChange(of: text) { _, value in
                if !value.isEmpty {
                    editRequest = nil
                    store.publishTyping(channelID: channelID, rootID: rootID)
                }
            }
            .modifier(EditLastMessage(store: store, channelID: channelID, rootID: rootID, latestPosts: latestPosts,
                                      request: $editRequest, edit: edit))
    }
    private var canSend: Bool {
        guard !previewing else { return false }
        if edit.post != nil { return edit.canSave }
        return !isSending && !store.draftRequiresMattermost(in: key) && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.attachments.staged(for: key).isEmpty || !store.draftFileIDs(in: key).isEmpty)
    }
    private func submit() {
        guard canSend else { return }
        if edit.post != nil {
            edit.text = ComposerToken.finishingSmiley(in: edit.text)
            Task { await edit.save(in: store) }
        }
        else {
            let finished = ComposerToken.finishingSmiley(in: text)
            if finished != text { text = finished }
            Task { await send() }
        }
    }
}

struct ComposerPreview: View {
    let text: String
    @State private var contentHeight: CGFloat = 22

    var body: some View {
        ScrollView {
            ChannelMarkdown(text: ComposerToken.finishingSmiley(in: text))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(160, max(22, contentHeight)))
    }
}

struct ComposerPreviewButton: View {
    let text: String
    @Binding var previewing: Bool

    var body: some View {
        Button { previewing.toggle() } label: {
            Image(systemName: previewing ? "eye.fill" : "eye")
                .font(.system(size: 15)).frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(previewing ? Color.accentColor : .secondary)
        .accessibilityLabel(previewing ? "Return to editing" : "Preview message")
        .help(previewing ? "Return to editing" : "Preview message")
        .disabled(!previewing && text.isEmpty)
    }
}

struct EditLastMessage: ViewModifier {
    let store: ChatStore
    let channelID: String
    let rootID: String?
    var latestPosts: [MMPost] = []
    @Binding var request: UUID?
    let edit: ComposerMessageEdit
    @State private var error: String?

    func body(content: Content) -> some View {
        content.task(id: request) {
            guard request != nil, let user = store.user, let client = store.client else { return }
            defer { if !Task.isCancelled { request = nil } }
            do {
                func latestEditable(in posts: [MMPost]) -> MMPost? {
                    posts.last { post in
                        let inComposer = rootID.map { post.rootID == $0 || post.id == $0 } ?? post.rootID.isEmpty
                        return inComposer && post.channelID == channelID && post.userID == user.id
                            && post.type.isEmpty && post.pendingPostID != post.id
                    }
                }
                var candidate = latestEditable(in: latestPosts)
                if candidate == nil, let rootID {
                    candidate = latestEditable(in: try await client.thread(rootID))
                } else if candidate == nil {
                    var before: String?
                    repeat {
                        let page = try await client.postPage(in: channelID, before: before)
                        try Task.checkCancellation()
                        candidate = latestEditable(in: page.posts)
                        let next = page.posts.first?.id
                        guard page.hasOlder, let next, next != before else { break }
                        before = next
                    } while candidate == nil
                }
                try Task.checkCancellation()
                guard store.client === client else { return }
                if let candidate { edit.begin(candidate) }
                else { error = "You haven’t sent a message in this conversation yet." }
            } catch {
                if !Task.isCancelled, store.client === client { self.error = error.localizedDescription }
            }
        }
        .alert("Edit last message", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }
}

extension EnvironmentValues {
    @Entry var messageEdit: ComposerMessageEdit? = nil
}

/// Each transcript owns its edit buffer; the regular draft can still change in another window.
@MainActor @Observable final class ComposerMessageEdit {
    private(set) var post: MMPost?
    var text = ""
    private(set) var saving = false
    private(set) var error: String?

    var canSave: Bool {
        guard let post, !saving else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !post.files.isEmpty || !post.fileIDs.isEmpty
    }
    func begin(_ post: MMPost) {
        guard self.post == nil else { return }
        self.post = post
        text = post.message
        error = nil
    }
    func cancel() {
        guard !saving else { return }
        post = nil
        text = ""
        error = nil
    }
    func save(in store: ChatStore) async {
        guard let post, canSave, post.userID == store.user?.id else { return }
        saving = true
        do {
            try await store.editMessage(text, postID: post.id)
            saving = false
            cancel()
        } catch {
            saving = false
            self.error = error.localizedDescription
        }
    }
}

struct RemoteDraftAttachments: View {
    let store: ChatStore
    let key: String

    var body: some View {
        ForEach(store.draftFileIDs(in: key), id: \.self) { id in
            let name = store.drafts[key]?.base?.files.first { $0.id == id }?.name ?? "Attached file"
            HStack {
                Label(name, systemImage: "paperclip")
                Button { store.removeDraftAttachment(id, in: key) } label: {
                    Image(systemName: "xmark.circle")
                }.buttonStyle(.borderless).accessibilityLabel("Remove \(name)")
            }.font(.caption)
        }
    }
}

private struct ComposerInsertion {
    let id = UUID()
    let text: String
}

private struct ComposerEditor: NSViewRepresentable {
    let store: ChatStore
    let channelID: String
    let rootID: String?
    let posts: [MMPost]
    let text: String
    let textChanged: (String) -> Void
    let accessibleName: String
    let autofocus: Bool
    @Binding var insertion: ComposerInsertion?
    let editingPostID: String?
    let cancelEdit: () -> Void
    let editLast: () -> Void
    let submit: () -> Void
    let pasteFiles: (NSPasteboard) -> Bool

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerEditor
        init(_ parent: ComposerEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.textChanged(view.string)
        }
    }

    final class Editor: CompletingTextView {
        var editLast: (() -> Void)?
        var cancelEdit: (() -> Void)?
        var handledInsertion: UUID?
        var wantsFocus = false
        var needsFocus = false
        func focusWhenAttached() {
            guard wantsFocus, needsFocus, isEditable, let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, self.wantsFocus, self.needsFocus, self.isEditable else { return }
                if window.firstResponder === self || window.makeFirstResponder(self) {
                    self.needsFocus = false
                }
            }
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            // Replacing a loading transcript can temporarily detach the focused editor.
            // Only restore focus if the composer still owned it when removed.
            if let window, newWindow !== window, window.firstResponder === self { needsFocus = wantsFocus }
            super.viewWillMove(toWindow: newWindow)
        }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); focusWhenAttached() }
        var submit: (() -> Void)?
        var pasteFiles: ((NSPasteboard) -> Bool)?
        override func handleEditingKey(_ event: NSEvent) {
            if event.keyCode == 53, !hasMarkedText(), let cancelEdit {
                cancelEdit()
            } else if event.keyCode == 126, string.isEmpty, !hasMarkedText(),
               event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) {
                editLast?()
            } else if [36, 76].contains(event.keyCode), !event.modifierFlags.contains(.shift), !hasMarkedText() {
                submit?()
            } else { super.handleEditingKey(event) }
        }
        // AppKit checks readable types before enabling Paste for a plain-text view.
        private static let attachmentTypes: [NSPasteboard.PasteboardType] = [.fileURL, .pdf, .init("com.compuserve.gif"), .png, .init("public.jpeg"), .tiff]

        override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
            guard pasteFiles != nil else { return super.readablePasteboardTypes }
            return Self.attachmentTypes + super.readablePasteboardTypes
        }

        override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            if Self.attachmentTypes.contains(type) {
                return isEditable && pasteFiles?(board) == true
            }
            return super.readSelection(from: board, type: type)
        }

        // NSTextView drops a file as its URL text, so pick the drop type the way Paste does.
        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            let board = sender.draggingPasteboard
            if let type = preferredPasteboardType(from: board.types ?? [], restrictedToTypesFrom: readablePasteboardTypes),
               Self.attachmentTypes.contains(type) {
                return readSelection(from: board, type: type)
            }
            return super.performDragOperation(sender)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let editor = Editor()
        editor.isRichText = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.font = .preferredFont(forTextStyle: .body)
        editor.textColor = .textColor
        editor.textContainerInset = NSSize(width: 0, height: 3)
        editor.textContainer?.lineFragmentPadding = 0
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.delegate = context.coordinator
        scroll.documentView = editor
        return scroll
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite,
              let editor = scroll.documentView as? Editor, let font = editor.font else { return nil }
        // Use the proposed width so even the first frame fits the restored draft.
        // A trailing newline adds an empty line, including while the user presses Shift-Return.
        let measured = text.isEmpty || text.hasSuffix("\n") ? text + " " : text
        let textWidth = max(1, width - 2 * editor.textContainerInset.width)
        let rect = NSAttributedString(string: measured, attributes: [.font: font])
            .boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading])
        let height = ceil(rect.height) + 2 * editor.textContainerInset.height
        return CGSize(width: width, height: min(160, max(22, height)))
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        context.environment.composerFocus?.editor = editor
        let changedMode = context.coordinator.parent.editingPostID != editingPostID
        context.coordinator.parent = self
        editor.configureCompletion(store: store, channelID: channelID, rootID: rootID, posts: posts)
        if editor.wantsFocus != autofocus || changedMode {
            editor.wantsFocus = autofocus
            editor.needsFocus = autofocus
        }
        editor.editLast = editLast
        editor.cancelEdit = editingPostID == nil ? nil : cancelEdit
        editor.submit = submit
        editor.pasteFiles = editingPostID == nil ? pasteFiles : nil
        if !context.environment.isEnabled, let window = editor.window, window.firstResponder === editor {
            window.makeFirstResponder(nil)
        }
        if editor.isEditable != context.environment.isEnabled { editor.isEditable = context.environment.isEnabled }
        editor.focusWhenAttached()
        editor.setAccessibilityLabel(accessibleName)
        if editor.string != text {
            editor.string = text
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
        if let insertion, editor.handledInsertion != insertion.id {
            editor.handledInsertion = insertion.id
            DispatchQueue.main.async { [weak editor] in
                guard let editor, let window = editor.window else { return }
                window.makeFirstResponder(editor)
                editor.insertText(insertion.text, replacementRange: editor.selectedRange())
                if self.insertion?.id == insertion.id { self.insertion = nil }
            }
        }
    }
}
