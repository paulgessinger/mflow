import AppKit
import MFlowCore
import Quartz
import SwiftUI

struct PinnedPlot: View {
    let image: CGImage
    let name: String
    let showOriginal: @MainActor () async throws -> Void
    @State private var opening = false
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            Image(image, scale: 1, label: Text(verbatim: name))
                .resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if let failure {
                    Text(verbatim: failure).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Show Original Message") {
                    opening = true
                    failure = nil
                    Task {
                        defer { opening = false }
                        do { try await showOriginal() }
                        catch { failure = error.localizedDescription }
                    }
                }.disabled(opening)
            }.padding(.horizontal, 10).padding(.vertical, 6)
        }
    }
}

private struct AttachmentPresentation: ViewModifier {
    let store: AttachmentStore
    @State private var state = AttachmentWindowState()
    func body(content: Content) -> some View {
        content.environment(\.attachmentWindow, state)
            .background { AttachmentPanelHost(store: store, state: state).frame(width: 0, height: 0) }
            .alert("Attachment", isPresented: Binding(get: { store.message != nil }, set: { if !$0 { store.message = nil } })) {
                Button("OK") { store.message = nil }
            } message: { Text(store.message ?? "") }
    }
}

private struct ResetAttachmentFocus<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.attachmentWindow) private var state
    func body(content: Content) -> some View { content.onChange(of: value) { state?.resetFocus() } }
}

extension View {
    func attachmentPreview(_ store: AttachmentStore) -> some View { modifier(AttachmentPresentation(store: store)) }

    func resetAttachmentFocus<Value: Equatable>(onChangeOf value: Value) -> some View {
        modifier(ResetAttachmentFocus(value: value))
    }

    func attachmentPreviewSource(_ file: MMFile, preferred: Bool = false) -> some View {
        background { AttachmentPreviewSource(fileID: file.id, preferred: preferred).allowsHitTesting(false) }
    }

    func attachmentDropTarget(store: AttachmentStore, key: String) -> some View {
        onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for provider in providers {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { @Sendable data, _ in
                    guard let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { return }
                    Task { @MainActor in store.stage([url], for: key) }
                }
            }
            return !providers.isEmpty
        }
    }
}

private struct AttachmentPreviewSource: NSViewRepresentable {
    let fileID: String
    let preferred: Bool
    @Environment(\.attachmentWindow) private var state

    func makeNSView(context: Context) -> AttachmentSourceView { AttachmentSourceView() }

    func updateNSView(_ view: AttachmentSourceView, context: Context) {
        view.fileID = fileID
        view.preferred = preferred
        state?.previewSources.add(view)
    }
}

final class AttachmentSourceView: NSView {
    var fileID = ""
    var preferred = false
    var visibleSourceRect: NSRect { bounds.intersection(visibleRect) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct AttachmentPanelHost: NSViewRepresentable {
    let store: AttachmentStore
    let state: AttachmentWindowState

    func makeNSView(context: Context) -> AttachmentPanelResponder { AttachmentPanelResponder(store: store, state: state) }

    func updateNSView(_ view: AttachmentPanelResponder, context: Context) {
        view.store = store
        guard let request = state.previewRequest else {
            if view.lastRequest != nil {
                view.lastRequest = nil
                Task { @MainActor in
                    if state.previewRequest == nil { view.dismiss() }
                }
            }
            return
        }
        guard request.id != view.lastRequest,
              let window = view.window, window === request.window else { return }
        view.lastRequest = request.id
        Task { @MainActor in
            guard state.previewRequest?.id == request.id else { return }
            view.present(request)
        }
    }
}

/// Quick Look asks the key window's responder chain for its controller. Each
/// MFlow window has its own responder, file order and keyboard monitor.
@MainActor
final class AttachmentPanelResponder: NSView, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    var store: AttachmentStore
    let state: AttachmentWindowState
    var lastRequest: UUID?
    private var files: [MMFile] = []
    private var displayedIndex = 0
    private var displayedFile: AttachmentOriginalLease?
    private weak var panel: QLPreviewPanel?
    private weak var previousResponder: NSResponder?
    private var monitor: Any?
    private var observation: NSKeyValueObservation?
    private var windowClosing: (any NSObjectProtocol)?
    private var loading: Task<Void, Never>?
    private var settingSelection = false

    init(store: AttachmentStore, state: AttachmentWindowState = AttachmentWindowState()) {
        self.store = store
        self.state = state
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        if let windowClosing { NotificationCenter.default.removeObserver(windowClosing); self.windowClosing = nil }
        store.bind(state, to: window)
        guard let window else {
            dismiss()
            return
        }
        windowClosing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self, let window = self.window else { return event }
            if let panel = self.panel, panel.isKeyWindow, event.window === panel, event.type == .keyDown,
               panel.currentController as? AttachmentPanelResponder === self, !(panel.firstResponder is NSTextView) {
                let changesFile = [123, 124].contains(event.keyCode)
                let cancelsLoad = self.state.pendingPreviewID != nil && [49, 53].contains(event.keyCode)
                if (changesFile || cancelsLoad), self.previewPanel(panel, handle: event) { return nil }
            }
            guard event.window === window else { return event }
            if event.type == .leftMouseDown {
                self.state.mouseDown()
                return event
            }
            guard window.isKeyWindow else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let focus = self.state
            let editing = window.firstResponder is NSTextView || window.firstResponder is NSTextField
            if flags.isEmpty, (event.keyCode == 49 && !editing || event.keyCode == 53), focus.pendingPreviewID != nil {
                self.cancelPending()
                return nil
            }
            guard !editing else { return event }
            let files = focus.selectedID != nil ? focus.selectedFiles : focus.hoveredFiles
            if event.keyCode == 49 && flags.isEmpty && focus.spaceOwner == nil,
               let file = files.first(where: { $0.id == (focus.selectedID ?? focus.hoveredID) }) {
                self.store.quickLook(file, among: files, in: focus); return nil
            }
            if event.charactersIgnoringModifiers == "c", flags == .command,
               let file = focus.selectedFiles.first(where: { $0.id == focus.selectedID }),
               self.store.info(for: file)?.isPlot == true {
                self.store.copyPNG(file); return nil
            }
            return event
        }
    }

    func present(_ request: AttachmentStore.PreviewRequest) {
        guard let window, window === request.window else { return }
        if state.pendingPreviewID == request.file.id {
            cancelPending()
            return
        }
        if let panel, panel.isVisible, panel.currentController as? AttachmentPanelResponder === self,
           files.indices.contains(displayedIndex), files[displayedIndex].id == request.file.id {
            dismiss()
            return
        }
        load(request.file, among: request.files, window: window)
    }

    /// A pending target is separate from the item currently offered to Quick Look.
    /// The panel only changes its current document after a complete original has a live lease.
    private func load(_ file: MMFile, among order: [MMFile], window: NSWindow) {
        cancelPending()
        state.pendingPreviewID = file.id
        let requestID = state.previewRequest?.id
        let requiresFocus = window.isKeyWindow || panel?.isKeyWindow == true
        loading = Task {
            defer {
                if !Task.isCancelled {
                    state.pendingPreviewID = nil
                    loading = nil
                }
            }
            do {
                let original = try await store.acquireOriginal(file)
                let previewHasFocus = panel?.isKeyWindow == true && panel?.dataSource === self
                guard !Task.isCancelled, state.previewRequest?.id == requestID, self.window === window,
                      !requiresFocus || window.isKeyWindow || previewHasFocus,
                      let index = order.firstIndex(where: { $0.id == file.id }),
                      let panel = QLPreviewPanel.shared() else {
                    original.release()
                    return
                }
                let previousFile = displayedFile
                displayedFile = original
                files = order
                displayedIndex = index
                self.panel = panel
                if panel.isVisible, panel.dataSource === self {
                    selectReadyItem(in: panel)
                } else {
                    previousResponder = window.firstResponder
                    window.makeFirstResponder(self)
                    panel.updateController()
                    panel.makeKeyAndOrderFront(nil)
                }
                previousFile?.release()
            } catch {
                guard !Task.isCancelled, state.previewRequest?.id == requestID else { return }
                if let panel, panel.dataSource === self { selectReadyItem(in: panel) }
                store.message = store.failures[file.id] ?? error.localizedDescription
            }
        }
    }

    private func cancelPending() {
        loading?.cancel()
        loading = nil
        state.pendingPreviewID = nil
    }

    private func clearPreview() {
        cancelPending()
        displayedFile?.release()
        displayedFile = nil
        files = []
        displayedIndex = 0
    }

    func dismiss() {
        if let panel, panel.currentController as? AttachmentPanelResponder === self { panel.close() }
        clearPreview()
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { window != nil && displayedFile != nil }
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { takeControl(of: panel) }
    }

    private func takeControl(of panel: QLPreviewPanel) {
        self.panel = panel
        panel.dataSource = self
        panel.delegate = self
        selectReadyItem(in: panel)
        observation = panel.observe(\.currentPreviewItemIndex, options: [.new]) { [weak self] _, change in
            guard let index = change.newValue else { return }
            Task { @MainActor in
                // Toolbar and trackpad navigation can change the native index directly.
                guard let self, let panel = self.panel, panel.dataSource === self,
                      index == panel.currentPreviewItemIndex, index != self.displayedIndex else { return }
                self.navigate(to: index, in: panel)
            }
        }
    }

    private func selectReadyItem(in panel: QLPreviewPanel) {
        settingSelection = true
        defer { settingSelection = false }
        panel.currentPreviewItemIndex = displayedIndex
        panel.reloadData()
        // Replacing a shorter list may have clamped the index before reload.
        if panel.currentPreviewItemIndex != displayedIndex { panel.currentPreviewItemIndex = displayedIndex }
    }

    private func navigate(to index: Int, in panel: QLPreviewPanel) {
        guard files.indices.contains(index), let window else { return }
        // Native controls already changed the index. Restore the displayed item until
        // the new target is ready, just as when advancing with an arrow key.
        if panel.currentPreviewItemIndex != displayedIndex { panel.currentPreviewItemIndex = displayedIndex }
        if index == displayedIndex {
            cancelPending()
        } else if state.pendingPreviewID != files[index].id {
            load(files[index], among: files, window: window)
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { releaseControl(of: panel) }
    }

    private func releaseControl(of panel: QLPreviewPanel) {
        observation = nil
        panel.dataSource = nil; panel.delegate = nil
        self.panel = nil
        clearPreview()
        if window?.firstResponder === self, let previousResponder { window?.makeFirstResponder(previousResponder) }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { files.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard files.indices.contains(index) else { return nil }
        if let displayedFile, index == displayedIndex || index == panel.currentPreviewItemIndex || (settingSelection && index == 0) {
            return displayedFile.url as NSURL
        }
        // Quick Look may query its entire index. Only an actual selection starts a download.
        let file = files[index]
        return IndexPreview(name: file.name, thumbnail: store.thumbnailURL(for: file))
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? QLPreviewPanel === panel { clearPreview() }
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        guard let window, let url = item?.previewItemURL, displayedFile?.url == url,
              files.indices.contains(displayedIndex) else { return .zero }
        let file = files[displayedIndex]
        let sources = state.previewSources.allObjects.filter {
            $0.fileID == file.id && $0.window === window && !$0.isHiddenOrHasHiddenAncestor && !$0.visibleSourceRect.isEmpty
        }
        guard let source = sources.first(where: \.preferred) ?? sources.first else { return .zero }
        return window.convertToScreen(source.convert(source.visibleSourceRect, to: nil))
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 49, 53:
            if state.pendingPreviewID != nil {
                cancelPending()
                if panel.currentPreviewItemIndex != displayedIndex { panel.currentPreviewItemIndex = displayedIndex }
            } else { panel.close() }
            return true
        case 123, 124, 125, 126:
            guard !files.isEmpty else { return false }
            let direction = [124, 125].contains(event.keyCode) ? 1 : -1
            let current = files.firstIndex { $0.id == state.pendingPreviewID } ?? displayedIndex
            let index = max(0, min(files.count - 1, current + direction))
            navigate(to: index, in: panel)
            return true
        default: return false
        }
    }
}

private final class IndexPreview: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?
    init(name: String, thumbnail: URL?) {
        previewItemTitle = name
        previewItemURL = thumbnail
    }
}
