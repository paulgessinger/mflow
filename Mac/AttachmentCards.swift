#if os(macOS)
import AppKit
#endif
import MFlowCore
import SwiftUI
import UniformTypeIdentifiers

/// Render at the view's actual backing resolution, including after resizing or moving displays.
struct AttachmentRaster: View {
    let url: URL
    let pdf: Bool
    var page = 0
    var fit = true
    @Environment(\.displayScale) private var scale
    @State private var image: CGImage?
    @State private var unavailable = false

    var body: some View {
        GeometryReader { geometry in
            let width = Int(ceil(max(1, geometry.size.width) * scale))
            let cached = AttachmentRenderer.shared.cachedImage(url, page: page, pixelWidth: width)
            ZStack {
                if pdf { Color.white }
                if let image = cached ?? image {
                    Image(decorative: image, scale: scale)
                        .resizable().interpolation(.high).aspectRatio(contentMode: fit ? .fit : .fill)
                } else if unavailable {
                    Image(systemName: "doc").foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .task(id: cached == nil ? "\(url.path)|\(page)|\(width)" : nil) {
                guard cached == nil else { return }
                let render = await AttachmentRenderer.shared.image(url, pdf: pdf, page: page, pixelWidth: width)
                if !Task.isCancelled { image = render; unavailable = render == nil }
            }
        }
    }
}

/// Only visible thumbnails may initiate a transfer, including in non-lazy message containers.
struct AttachmentThumbnail: View {
    let file: MMFile
    let store: AttachmentStore
    var allowOriginal = true
    var preferPreview = false
    var fit = true
    @Environment(\.attachmentWindow) private var state
    @Environment(\.inTranscriptTable) private var inTable
    @State private var loading: Task<Void, Never>?
    @State private var displayLease: AttachmentOriginalLease?

    private struct Request: Equatable {
        let file: MMFile
        let allowOriginal: Bool
        let preferPreview: Bool
    }

    var body: some View {
        ZStack {
            Rectangle().fill(.background.secondary)
            if let url = store.thumbnailURL(for: file) {
                AttachmentRaster(url: url, pdf: false, fit: fit)
            } else {
                Image(systemName: file.isPDF ? "doc.richtext" : file.isImage ? "photo" : "doc")
                    .font(.title2).foregroundStyle(.secondary)
            }
            if state?.pendingPreviewID == file.id {
                AttachmentPreviewProgress()
            }
        }
        #if os(macOS)
        .background {
            if inTable { ThumbnailVisibility(changed: setVisible) }
        }
        #endif
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            if !inTable, visible != (loading != nil) { setVisible(visible) }
        }
        .onChange(of: Request(file: file, allowOriginal: allowOriginal, preferPreview: preferPreview)) {
            if loading != nil { setVisible(true) }
        }
        .onDisappear { setVisible(false) }
    }

    // Visibility controls the lifetime of the cache lease.
    // Keep it out of body so crossing the viewport edge doesn't rebuild the view.
    private func setVisible(_ visible: Bool) {
        loading?.cancel()
        loading = nil
        displayLease = nil
        guard visible else { return }
        loading = Task {
            let lease = await store.acquireVisibleThumbnail(file, allowOriginal: allowOriginal, preferPreview: preferPreview)
            if !Task.isCancelled { displayLease = lease }
        }
    }
}

private struct AttachmentPreviewProgress: View {
    @State private var delayed = false

    var body: some View {
        ProgressView().controlSize(.small)
            .padding(7).background(.regularMaterial, in: Circle())
            .opacity(delayed ? 1 : 0)
            .accessibilityLabel("Loading preview")
            .task {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                delayed = true
            }
    }
}

struct PostAttachments: View {
    let post: MMPost
    let context: [MMPost]
    let store: AttachmentStore

    var body: some View {
        let files = store.files(for: post)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(groups(files), id: \.first?.id) { group in
                if group.count > 1 {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 8) {
                            ForEach(group) { file in card(file).frame(minWidth: 150, maxWidth: 500) }
                        }
                        VStack(alignment: .leading, spacing: 8) { ForEach(group) { card($0) } }
                    }
                } else if let file = group.first {
                    card(file)
                }
            }
            if files.count < post.fileIDs.count {
                HStack {
                    if let id = post.fileIDs.first(where: { store.failures[$0] != nil }) {
                        Image(systemName: "paperclip")
                        Text(store.failures[id] ?? "Could not load attachment")
                        Button("Retry") { Task { await store.resolveMetadata(for: post) } }
                    } else { ProgressView().controlSize(.small); Text("Loading attachments…") }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: post) { await store.resolveMetadata(for: post) }
    }

    private func card(_ file: MMFile) -> some View {
        AttachmentCard(file: file, context: { context.flatMap { store.files(for: $0) } }, store: store)
    }

    private func groups(_ files: [MMFile]) -> [[MMFile]] {
        var groups: [[MMFile]] = []
        for file in files {
            if file.isImage || store.info(for: file)?.isPlot == true, let last = groups.last, last.count == 1,
               let previous = last.first, previous.isImage || store.info(for: previous)?.isPlot == true {
                groups[groups.count - 1].append(file)
            } else { groups.append([file]) }
        }
        return groups
    }
}

struct AttachmentCard: View {
    let file: MMFile
    let context: () -> [MMFile]
    let store: AttachmentStore
    var compact = false
    var emphasizeSelection = true
    @FocusState private var keyboardFocus: Bool
    @Environment(\.attachmentWindow) private var state
    @Environment(\.attachmentSpaceOwner) private var spaceOwner

    private var info: AttachmentInfo? { store.info(for: file) }
    private var local: URL? { store.localFiles[file.id] }
    private var picture: Bool { file.isImage || info?.isPlot == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if picture {
                // Size from the file metadata before the preview is available.
                Color.clear
                    .aspectRatio(info?.aspect ?? file.imageAspectRatio ?? 4.0 / 3.0, contentMode: .fit)
                    .overlay { AttachmentThumbnail(file: file, store: store, preferPreview: file.isImage) }
                    .frame(maxHeight: 500, alignment: .leading)
            } else {
                HStack(spacing: 10) {
                    if file.isPDF {
                        AttachmentThumbnail(file: file, store: store)
                            .frame(width: 54, height: 60)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: file.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                        Text(file.displaySummary(info: info)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 1)
                    if state?.pendingPreviewID == file.id && !file.isPDF {
                        AttachmentPreviewProgress()
                    } else if store.downloading.contains(file.id) {
                        Button("Cancel") { store.cancelDownload(file) }
                            #if os(macOS)
                            .buttonStyle(.link)
                            #endif
                    } else if local == nil {
                        Button(store.failures[file.id] == nil ? "Download" : "Retry") {
                            Task {
                                do { _ = try await store.acquireOriginal(file) }
                                catch { store.message = error.localizedDescription }
                            }
                        }
                        #if os(macOS)
                        .buttonStyle(.link)
                        #endif
                    }
                }
                .font(.callout).padding(10)
            }
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 11))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11).strokeBorder(
                emphasizeSelection && state?.selectedID == file.id ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.separator),
                lineWidth: emphasizeSelection && state?.selectedID == file.id ? 1.6 : 0.7)
        }
        #if os(macOS)
        .attachmentPreviewSource(file)
        .contentShape(.rect(cornerRadius: 11))
        .focusable().focusEffectDisabled().focused($keyboardFocus)
        .onChange(of: keyboardFocus) { if keyboardFocus { state?.select(file, among: context(), owner: spaceOwner) } }
        .onChange(of: state?.selectedID) { if state?.selectedID != file.id { keyboardFocus = false } }
        .onKeyPress(.space, phases: .down) { press in
            guard press.modifiers.isEmpty, keyboardFocus else { return .ignored }
            store.quickLook(file, among: context(), in: state)
            return .handled
        }
        .onKeyPress(.escape) {
            guard state?.selectedID == file.id else { return .ignored }
            state?.deselect()
            keyboardFocus = false
            return .handled
        }
        .onTapGesture(count: 2) { store.open(file) }
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.option), picture { store.pin(file); return }
            if state?.selectionAtMouseDown == file.id {
                state?.deselect()
                keyboardFocus = false
            } else {
                keyboardFocus = true
                state?.select(file, among: context(), owner: spaceOwner)
            }
        }
        .onTranscriptHover { hovering in
            state?.hover(file, among: hovering ? context() : [], inside: hovering)
        }
        .contextMenu {
            Button("Save As…") { store.saveAs(file) }
            Button("Quick Look") { store.quickLook(file, among: context(), in: state) }
            Button("Open in Default App") { store.open(file) }
            if picture {
                Button("Copy as PNG") { store.copyPNG(file) }
                Button("Pin Image") { store.pin(file) }
            }
            if let local { Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([local]) } }
        }
        .onDrag { store.dragProvider(for: file) }
        #else
        .contentShape(.rect(cornerRadius: 11))
        .onTapGesture { store.quickLook(file, among: context(), in: state) }
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityLabel(file.name)
        .accessibilityAction(named: "Quick Look") { store.quickLook(file, among: context(), in: state) }
        #if os(macOS)
        .help("Space to Quick Look · Double-click to open")
        #endif
        .frame(maxWidth: compact ? .infinity : 500, alignment: .leading)
    }
}

extension MMFile {
    func displaySummary(info: AttachmentInfo?) -> String {
        var parts = [fileExtension.isEmpty ? "File" : fileExtension.uppercased()]
        if info?.isLocked == true { parts.append("Locked") }
        if let pages = info?.pageCount { parts.append(pages == 1 ? "1 page" : "\(pages) pages") }
        parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        return parts.joined(separator: " · ")
    }
}

extension AttachmentStore {
    func dragProvider(for file: MMFile) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = file.name
        let type = UTType(filenameExtension: file.fileExtension) ?? .data
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { @Sendable done in
            let completion = FileDragCompletion(done)
            Task { @MainActor in
                do {
                    let lease = try await self.acquireOriginal(file)
                    withExtendedLifetime(lease) { completion.call(lease.url, nil) }
                } catch { completion.call(nil, error) }
            }
            return nil
        }
        if file.isImage || info(for: file)?.isPlot == true, type != .png {
            provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { @Sendable done in
                let completion = PNGDragCompletion(done)
                Task { @MainActor in
                    do {
                        let lease = try await self.acquireOriginal(file)
                        let bytes = await AttachmentRenderer.shared.png(lease.url, pdf: file.isPDF)
                        guard let bytes else { throw CocoaError(.fileReadCorruptFile) }
                        withExtendedLifetime(lease) { completion.call(bytes, nil) }
                    } catch { completion.call(nil, error) }
                }
                return nil
            }
        }
        return provider
    }
}

// NSItemProvider supplies these unannotated escaping completion blocks on its
// own queue. Each is called exactly once after the async transfer completes.
private struct FileDragCompletion: @unchecked Sendable {
    let block: (URL?, Bool, Error?) -> Void
    init(_ block: @escaping (URL?, Bool, Error?) -> Void) { self.block = block }
    func call(_ url: URL?, _ error: Error?) { block(url, false, error) }
}
private struct PNGDragCompletion: @unchecked Sendable {
    let block: (Data?, Error?) -> Void
    init(_ block: @escaping (Data?, Error?) -> Void) { self.block = block }
    func call(_ data: Data?, _ error: Error?) { block(data, error) }
}

struct StagedAttachmentStrip: View {
    let store: AttachmentStore
    let key: String
    var body: some View {
        let items = store.staged(for: key)
        if !items.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    ForEach(items) { item in
                        HStack(spacing: 7) {
                            if item.pageCount != nil || UTType(filenameExtension: item.url.pathExtension)?.conforms(to: .image) == true {
                                AttachmentRaster(url: item.url, pdf: item.pageCount != nil)
                                    .frame(width: 42, height: 32).clipShape(RoundedRectangle(cornerRadius: 4))
                            } else { Image(systemName: "doc").foregroundStyle(.secondary) }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: item.name).font(.caption.bold()).lineLimit(1)
                                Text(item.pageCount.map { $0 == 1 ? "1 page" : "\($0) pages" } ?? ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                    .foregroundStyle(.secondary).font(.caption2)
                            }
                            Button { store.removeStaged([item], for: key) } label: { Image(systemName: "xmark") }
                                .buttonStyle(.borderless).accessibilityLabel("Remove \(item.name)")
                        }
                        .padding(6).background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }.scrollIndicators(.hidden)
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

extension EnvironmentValues {
    @Entry var inTranscriptTable = false
}

#if os(macOS)
/// A hosting view inside an NSTableView has no enclosing SwiftUI scroll view.
/// Check each thumbnail separately, including in galleries taller than the clip.
private struct ThumbnailVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void

    final class Probe: NSView {
        var changed: ((Bool) -> Void)?
        private var visible = false
        private var scheduled = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
            if window != nil, let clip = enclosingScrollView?.contentView {
                NotificationCenter.default.addObserver(self, selector: #selector(check),
                                                       name: NSView.boundsDidChangeNotification, object: clip)
            }
            check()
        }

        override func layout() {
            super.layout()
            check()
        }

        private var exposed: Bool {
            guard window != nil, !isHiddenOrHasHiddenAncestor, let clip = enclosingScrollView?.contentView else { return false }
            // A hosting view can report a full visibleRect even outside the clip.
            return clip.bounds.intersects(convert(bounds, to: clip))
        }

        @objc func check() {
            guard !scheduled, exposed != visible else { return }
            scheduled = true
            // During measurement a hosting view can temporarily have a window
            // or a provisional frame. Recheck after AppKit positions the row.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scheduled = false
                guard visible != exposed else { return }
                visible = exposed
                changed?(visible)
            }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.changed = changed; view.check() }
}
#endif
