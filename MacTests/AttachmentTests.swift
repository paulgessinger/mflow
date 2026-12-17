import AppKit
@testable import MFlowCore
import PDFKit
import Quartz
import QuickLookThumbnailing
import SwiftUI
import XCTest
@testable import MFlow

final class AttachmentTests: XCTestCase {
    @MainActor
    func testComposerPastesImageAsAttachment() async throws {
        let dir = try tempDirectory()
        let attachments = AttachmentStore(cacheRoot: dir.appending(path: "C"), supportRoot: dir.appending(path: "S"))
        let disk = WorkspaceDisk(root: dir.appending(path: "workspaces"))
        let store = ChatStore(disk: disk, attachments: attachments)
        defer {
            attachments.configure(client: nil, accountID: nil)
            try? disk.remove("user1")
        }
        attachments.configure(client: nil, accountID: "user1")
        let host = NSHostingView(rootView: ChannelComposer(store: store, key: "channel", channelID: "channel",
            rootID: nil, placeholder: "Message", text: .constant("draft"), isSending: false, send: {}))
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 120)
        host.layoutSubtreeIfNeeded()
        func findEditor(_ view: NSView) -> NSTextView? {
            if let editor = view as? CompletingTextView { return editor }
            for child in view.subviews { if let editor = findEditor(child) { return editor } }
            return nil
        }
        let editor = try XCTUnwrap(findEditor(host))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertTrue(board.setData(png, forType: .png))
        guard editor.readSelection(from: board) else { return XCTFail("Composer rejected a PNG paste") }
        for _ in 0..<100 where attachments.staged(for: "channel").isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let file = try XCTUnwrap(attachments.staged(for: "channel").first)
        XCTAssertEqual(try Data(contentsOf: file.url), png)
        XCTAssertEqual(editor.string, "draft")

        board.clearContents()
        XCTAssertTrue(board.setString("text", forType: .string))
        editor.selectAll(nil)
        XCTAssertTrue(editor.readSelection(from: board))
        XCTAssertEqual(editor.string, "text")
        XCTAssertEqual(attachments.staged(for: "channel").count, 1)
    }

    @MainActor
    func testDroppedFileSurvivesItsSourceBeingDeleted() async throws {
        let dir = try tempDirectory()
        let attachments = AttachmentStore(cacheRoot: dir.appending(path: "C"), supportRoot: dir.appending(path: "S"))
        defer { attachments.configure(client: nil, accountID: nil) }
        attachments.configure(client: nil, accountID: "user1")
        let source = dir.appending(path: "Screenshot.png")
        try Data("pixels".utf8).write(to: source)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.writeObjects([source as NSURL])
        XCTAssertTrue(attachments.pasteFiles(from: board, for: "channel"))
        // The screenshot thumbnail deletes its temporary file as soon as the drop ends.
        try FileManager.default.removeItem(at: source)
        for _ in 0..<100 where attachments.staged(for: "channel").isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let file = try XCTUnwrap(attachments.staged(for: "channel").first)
        XCTAssertEqual(file.name, "Screenshot.png")
        XCTAssertEqual(try Data(contentsOf: file.url), Data("pixels".utf8))
    }

    @MainActor
    func testExternalFilesReleaseOnReplacementTerminationAndReset() throws {
        let center = NotificationCenter()
        let files = ExternalAttachmentFiles(center: center)
        let app = NSRunningApplication.current
        let url = try tempDirectory().appending(component: "file.pdf")
        func keep() -> AttachmentOriginalLease {
            let file = AttachmentOriginalLease(url: url) {}
            files.keep(file, for: app)
            return file
        }

        weak let first = keep()
        XCTAssertNotNil(first)
        weak let second = keep()
        XCTAssertNil(first)
        XCTAssertNotNil(second)
        center.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil,
                    userInfo: [NSWorkspace.applicationUserInfoKey: app])
        XCTAssertNil(second)

        weak let third = keep()
        XCTAssertNotNil(third)
        files.removeAll()
        XCTAssertNil(third)
    }

    private func tempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// Distinct corner colors make rotation, crop origin and vertical orientation independently observable.
    static func pdf(at url: URL, pages: Int = 1, rotation: Int = 0) throws {
        let commands = """
        0 1 0 rg 0 0 400 300 re f
        1 0 0 rg 50 50 120 60 re f
        0 0 1 rg 170 50 120 60 re f
        1 1 0 rg 50 110 120 60 re f
        0 1 1 rg 170 110 120 60 re f
        BT /F1 9 Tf 0 0 0 rg 95 125 Td (beam residual) Tj ET
        """
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Count \(pages) /Kids [\((0..<pages).map { "\(5 + $0) 0 R" }.joined(separator: " "))] >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Length \(commands.utf8.count) >>\nstream\n\(commands)\nendstream"
        ]
        for _ in 0..<pages {
            objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 300] /CropBox [50 50 290 170] /Rotate \(rotation) /Resources << /Font << /F1 3 0 R >> >> /Contents 4 0 R >>")
        }
        var bytes = Data("%PDF-1.4\n".utf8)
        var offsets = [0]
        for (index, object) in objects.enumerated() {
            offsets.append(bytes.count)
            bytes.append(Data("\(index + 1) 0 obj\n\(object)\nendobj\n".utf8))
        }
        let start = bytes.count
        bytes.append(Data("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8))
        for offset in offsets.dropFirst() { bytes.append(Data(String(format: "%010d 00000 n \n", offset).utf8)) }
        bytes.append(Data("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n".utf8))
        try bytes.write(to: url)
    }

    func testCroppedPlotAtRetinaResolutionAndQuarterTurn() async throws {
        let dir = try tempDirectory()
        for rotation in [0, 90] {
            let url = dir.appending(component: "plot-\(rotation).pdf")
            try Self.pdf(at: url, rotation: rotation)
            let info = await AttachmentRenderer.shared.inspect(url, pdf: true)
            XCTAssertEqual(info.pageCount, 1)
            XCTAssertTrue(info.isPlot)
            XCTAssertEqual(info.aspect, rotation == 0 ? 2 : 0.5, accuracy: 0.001)
            let output = await AttachmentRenderer.shared.image(url, pdf: true, pixelWidth: 480)
            let image = try XCTUnwrap(output)
            // Widths sharing a 16-pixel bucket can draw immediately on a return visit.
            XCTAssertTrue(AttachmentRenderer.shared.cachedImage(url, pixelWidth: 477) === image)
            XCTAssertNil(AttachmentRenderer.shared.cachedImage(url, pixelWidth: 481))
            XCTAssertNil(AttachmentRenderer.shared.cachedImage(url, page: 1, pixelWidth: 480))
            XCTAssertEqual(image.width, 480)
            XCTAssertEqual(image.height, rotation == 0 ? 240 : 960)
            let bitmap = NSBitmapImageRep(cgImage: image)
            let topLeft = try XCTUnwrap(bitmap.colorAt(x: 8, y: 8)?.usingColorSpace(.sRGB))
            // At zero degrees upper left is yellow. Clockwise 90 moves the red lower left corner there.
            XCTAssertGreaterThan(topLeft.redComponent, 0.9)
            XCTAssertLessThan(topLeft.blueComponent, 0.1)
            // Untagged DeviceRGB in this fixture can be color-managed by the host's display profile.
            if rotation == 0 { XCTAssertGreaterThan(topLeft.greenComponent, 0.85) }
            else { XCTAssertLessThan(topLeft.greenComponent, 0.25) }
            let higher = await AttachmentRenderer.shared.image(url, pdf: true, pixelWidth: 960)
            XCTAssertEqual(higher?.width, 960)
        }
    }

    func testA4DocumentAndFigureClassificationUsesPhysicalSize() async throws {
        let dir = try tempDirectory()
        let formats: [(width: CGFloat, height: CGFloat, picture: Bool)] = [
            (595, 842, false), (842, 595, false), (297.5, 421, true)
        ]
        for (index, format) in formats.enumerated() {
            let url = dir.appending(path: "format-\(index).pdf")
            var box = CGRect(x: 0, y: 0, width: format.width, height: format.height)
            let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
            context.beginPDFPage(nil)
            context.fill(box)
            context.endPDFPage()
            context.closePDF()
            let info = await AttachmentRenderer.shared.inspect(url, pdf: true)
            XCTAssertEqual(info.isPlot, format.picture)
            let bytes = await AttachmentRenderer.shared.thumbnail(url, pdf: true)
            let bitmap = try XCTUnwrap(bytes.flatMap { NSBitmapImageRep(data: $0) })
            XCTAssertEqual(max(bitmap.pixelsWide, bitmap.pixelsHigh), 1024)
            XCTAssertEqual(CGFloat(bitmap.pixelsWide) / CGFloat(bitmap.pixelsHigh), format.width / format.height, accuracy: 0.005)
        }
    }

    func testMultiPageStripLocalTextAndDamagedFallback() async throws {
        let dir = try tempDirectory()
        let url = dir.appending(path: "slides.pdf")
        try Self.pdf(at: url, pages: 7)
        let info = await AttachmentRenderer.shared.inspect(url, pdf: true)
        XCTAssertEqual(info.pageCount, 7)
        XCTAssertFalse(info.isPlot)
        for number in 0..<4 {
            let thumb = await AttachmentRenderer.shared.image(url, pdf: true, page: number, pixelWidth: 160)
            XCTAssertEqual(thumb?.width, 160)
        }
        let text = await AttachmentRenderer.extractText(url)
        XCTAssertEqual(text.count, 7)
        XCTAssertTrue(text[2].contains("beam residual"))
        let broken = dir.appending(path: "damaged.pdf")
        try Data("damaged".utf8).write(to: broken)
        let bad = await AttachmentRenderer.shared.inspect(broken, pdf: true)
        XCTAssertNil(bad.pageCount)
        XCTAssertFalse(bad.isPlot)
    }

    @MainActor
    func testAccountScopedOriginalFilenameAndDurableStage() async throws {
        let dir = try tempDirectory()
        let disk = WorkspaceDisk(root: dir.appending(path: "workspaces"))
        let store = AttachmentStore(cacheRoot: dir.appending(path: "C"), supportRoot: dir.appending(path: "S"))
        store.useWorkspaceDisk(disk)
        let source = dir.appending(path: "A plot.pdf")
        try Self.pdf(at: source)
        let file = MMFile(id: "plot1", name: "A plot.pdf", size: 1000, mimeType: "application/pdf", fileExtension: "pdf")
        store.configure(client: nil, accountID: "user1")
        try await store.importLocal(source, as: file)
        let path = try await store.acquireOriginal(file).url
        XCTAssertEqual(path.suffixComponents(3), ["user1", "plot1", "A plot.pdf"])
        let export = dir.appending(path: "Exported plot.pdf")
        try await store.export(file, to: export)
        XCTAssertEqual(try Data(contentsOf: export), try Data(contentsOf: source))
        try Data("replaced".utf8).write(to: export)
        try await store.export(file, to: export)
        XCTAssertEqual(try Data(contentsOf: export), try Data(contentsOf: source))
        try await store.stage(urls: [source], for: "channel")
        let staged = try XCTUnwrap(store.staged(for: "channel").first)
        XCTAssertEqual(staged.pageCount, 1)
        try disk.withDatabase("user1") { try $0.storeUpload("uploaded", for: staged.id, in: "channel") }
        try FileManager.default.removeItem(at: source)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.url.path))
        store.configure(client: nil, accountID: "user2")
        XCTAssertTrue(store.localFiles.isEmpty)
        XCTAssertTrue(store.staged(for: "channel").isEmpty)
        store.configure(client: nil, accountID: "user1")
        XCTAssertEqual(store.staged(for: "channel").first?.id, staged.id)
        XCTAssertEqual(store.info(for: file)?.pageCount, 1)
        await store.purgeCachedAttachments()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        store.configure(client: nil, accountID: "user1")
        XCTAssertNil(store.info(for: file))
        XCTAssertEqual(store.staged(for: "channel"), [staged])

        let user = try JSONDecoder().decode(MMUser.self, from: Data(#"{"id":"user1","username":"alice"}"#.utf8))
        let queued = QueuedMessage(id: "pending", channelID: "channel", rootID: nil, text: "", files: [staged], uploadedIDs: [])
        var changes = WorkspaceChanges()
        changes.outbox = true
        changes.detachedFileIDs = [staged.id.uuidString]
        try disk.save(WorkspaceSnapshot(user: user, outbox: [queued]), changes: changes)
        store.didEnqueue([staged], for: "channel")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.url.path))
        let reopened = AttachmentStore(cacheRoot: dir.appending(path: "C"), supportRoot: dir.appending(path: "S"))
        let reopenedDisk = WorkspaceDisk(root: dir.appending(path: "workspaces"))
        reopened.useWorkspaceDisk(reopenedDisk)
        reopened.configure(client: nil, accountID: "user1")
        XCTAssertTrue(reopened.staged(for: "channel").isEmpty)
        XCTAssertEqual(try reopenedDisk.load("user1")?.outbox.first?.files, [staged])
        XCTAssertEqual(try reopenedDisk.withDatabase("user1") { try $0.uploadedID(for: staged.id, in: "channel") }, "uploaded")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.url.path))

        // Simulate termination between committing a successful send and deleting its bytes.
        let legacyFile = dir.appending(path: "S/user1/Staging/" + UUID().uuidString + "/old.txt")
        try FileManager.default.createDirectory(at: legacyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("legacy".utf8).write(to: legacyFile)
        try reopenedDisk.save(WorkspaceSnapshot(user: user), changes: WorkspaceChanges(outbox: true))
        reopened.configure(client: nil, accountID: nil)
        reopened.configure(client: nil, accountID: "user1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.url.path))
        XCTAssertNil(try reopenedDisk.withDatabase("user1") { try $0.uploadedID(for: staged.id, in: "channel") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyFile.path))
    }

    @MainActor
    func testLargeFileOnlyStartsOnRequestAndCanBeCancelled() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaitingFileProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://attachments.invalid")!, token: "fixture", configuration: config)
        let dir = try tempDirectory()
        let store = AttachmentStore(cacheRoot: dir.appending(path: "C"), supportRoot: dir.appending(path: "S"))
        store.configure(client: client, accountID: "user")
        let large = MMFile(id: "large", name: "large.zip", size: 24 * 1024 * 1024,
                           mimeType: "application/zip", fileExtension: "zip")
        await store.prepare(large)
        XCTAssertTrue(store.downloading.isEmpty)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let responder = AttachmentPanelResponder(store: store)
        window.contentView = responder
        store.quickLook(large, among: [large], in: responder.state)
        responder.present(try XCTUnwrap(responder.state.previewRequest))
        let download = Task { try await store.acquireOriginal(large) }
        while !store.downloading.contains(large.id) { await Task.yield() }
        XCTAssertEqual(responder.state.pendingPreviewID, large.id)
        XCTAssertFalse(responder.acceptsPreviewPanelControl(QLPreviewPanel.shared()))
        store.quickLook(large, among: [large], in: responder.state)
        responder.present(try XCTUnwrap(responder.state.previewRequest))
        XCTAssertNil(responder.state.pendingPreviewID, "A second request cancels a pending preview")
        responder.dismiss()
        store.cancelDownload(large)
        do { _ = try await download.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
        XCTAssertTrue(store.downloading.isEmpty)
        XCTAssertNil(store.localFiles[large.id])
    }

    @MainActor
    func testPinnedPlotResolvesItsOriginalReplyOfflineAndHonorsRemoval() async throws {
        let dir = try tempDirectory()
        let store = AttachmentStore(cacheRoot: dir.appending(path: "C"), supportRoot: dir.appending(path: "S"))
        store.configure(client: nil, accountID: "user")
        let data = Data("""
            {"id":"reply","channel_id":"channel","user_id":"peer","root_id":"root","message":"Latest fit","create_at":2,
             "metadata":{"files":[{"id":"plot","name":"Fit.pdf","mime_type":"application/pdf","extension":"pdf","size":1000}]}}
            """.utf8)
        let reply = try JSONDecoder().decode(MMPost.self, from: data)
        let file = try XCTUnwrap(reply.files.first)
        store.ingest([reply])
        store.configure(client: nil, accountID: nil)
        store.configure(client: nil, accountID: "user")
        XCTAssertEqual(store.records[file.id]?.message, "Latest fit")
        let route = try await store.originalMessage(for: file)
        XCTAssertEqual(route, .message(channelID: "channel", postID: "reply"))

        store.removeAttachments(forPostID: reply.id)
        store.configure(client: nil, accountID: nil)
        store.configure(client: nil, accountID: "user")
        XCTAssertNil(store.records[file.id])
        do {
            _ = try await store.originalMessage(for: file)
            XCTFail("A removed post must no longer be reachable from its plot.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The original message is unavailable.")
        }
    }

    @MainActor
    func testPreviewSelectionAndNavigationAreWindowScoped() {
        let store = AttachmentStore()
        let first = AttachmentWindowState()
        let second = AttachmentWindowState()
        let a = NSWindow()
        let b = NSWindow()
        defer { a.close(); b.close() }
        a.isReleasedWhenClosed = false; b.isReleasedWhenClosed = false
        store.bind(first, to: a); store.bind(second, to: b)
        let file = MMFile(id: "first", name: "a.pdf", size: 20, mimeType: "application/pdf", fileExtension: "pdf")
        let other = MMFile(id: "second", name: "b.pdf", size: 20, mimeType: "application/pdf", fileExtension: "pdf")
        first.hover(file, among: [file], inside: true)
        store.quickLook(file, among: [file], in: first)
        store.quickLook(other, among: [other], in: second)
        XCTAssertTrue(first.previewRequest?.window === a)
        XCTAssertTrue(second.previewRequest?.window === b)
        XCTAssertEqual(first.selectedID, file.id)
        XCTAssertNil(second.hoveredID)
        first.resetFocus()
        XCTAssertNil(first.previewRequest)
        XCTAssertEqual(second.previewRequest?.file.id, other.id)
    }

    @MainActor
    func testClickInlinePlotAfterComposerAutofocusAndPreviewWithSpace() async throws {
        let dir = try tempDirectory()
        let store = ChatStore()
        let attachments = AttachmentStore(cacheRoot: dir.appending(path: "C"), supportRoot: dir.appending(path: "S"))
        attachments.configure(client: nil, accountID: "user")
        let file = MMFile(id: "plot", name: "plot.pdf", size: 1000, mimeType: "application/pdf", fileExtension: "pdf")
        let source = dir.appending(component: file.name)
        try Self.pdf(at: source)
        try await attachments.importLocal(source, as: file)
        let state = AttachmentWindowState()
        let owner = UUID()
        let content = VStack(spacing: 0) {
            AttachmentCard(file: file, context: { [file] }, store: attachments)
                .frame(width: 240, height: 150)
            ChannelComposer(store: store, key: "channel", channelID: "channel", rootID: nil,
                            placeholder: "Message", text: .constant(""), isSending: false, send: {})
        }.environment(\.attachmentWindow, state).environment(\.attachmentSpaceOwner, owner)
        let controller = NSHostingController(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 235),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let container = try XCTUnwrap(window.contentView)
        controller.view.frame = container.bounds
        container.addSubview(controller.view)
        let responder = AttachmentPanelResponder(store: attachments, state: state)
        container.addSubview(responder)
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func waitFor(_ condition: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            return condition()
        }
        let initiallyEditing = try await waitFor { window.firstResponder is NSTextView }
        XCTAssertTrue(initiallyEditing)
        let anchor = try XCTUnwrap(state.previewSources.allObjects.first { $0.fileID == file.id })
        XCTAssertTrue(anchor.window === window)
        XCTAssertGreaterThan(anchor.visibleRect.width, 100)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        func clickPlot() throws {
            let point = NSPoint(x: controller.view.bounds.midX, y: controller.view.bounds.height - 65)
            for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                NSApp.postEvent(event, atStart: false)
            }
        }
        try clickPlot()
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.15))
        let selected = try await waitFor { state.selectedID == file.id && window.firstResponder !== editor }
        XCTAssertTrue(selected, "Clicking an inline plot must transfer focus from the composer to the plot")
        let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        window.sendEvent(space)
        XCTAssertEqual(state.previewRequest?.file.id, file.id)
        state.hover(file, among: [file], inside: true)
        try clickPlot()
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.15))
        let deselected = try await waitFor { state.selectedID == nil }
        XCTAssertTrue(deselected)
        XCTAssertTrue(window.makeFirstResponder(editor))
        window.sendEvent(space)
        XCTAssertEqual(editor.string, " ")
    }

    func testSystemQuickLookGeneratesPDFAttachmentPreview() async throws {
        let source = try tempDirectory().appending(path: "Native plot.pdf")
        try Self.pdf(at: source)
        let request = QLThumbnailGenerator.Request(fileAt: source, size: CGSize(width: 320, height: 320),
                                                   scale: 2, representationTypes: .thumbnail)
        let preview = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
        XCTAssertEqual(preview.type, .thumbnail)
        XCTAssertGreaterThan(preview.cgImage.width, 300)
        XCTAssertGreaterThan(preview.cgImage.height, 100)
        let bitmap = NSBitmapImageRep(cgImage: preview.cgImage)
        let bytes = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.png")
        attachment.name = "system-quick-look-pdf.png"; attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testNativeQuickLookPanelOrdersOriginalURLsAndNavigates() async throws {
        let dir = try tempDirectory()
        let store = AttachmentStore(cacheRoot: dir.appending(path: "C"), supportRoot: dir.appending(path: "S"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaitingFileProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://attachments.invalid")!, token: "fixture", configuration: config)
        store.configure(client: client, accountID: "user")
        var files = ["first", "second", "third"].map { MMFile(id: $0, name: $0 + ".pdf", size: 1000, mimeType: "application/pdf", fileExtension: "pdf") }
        for file in files {
            let src = dir.appending(component: file.name)
            try Self.pdf(at: src)
            try await store.importLocal(src, as: file)
        }
        let uncached = MMFile(id: "remote", name: "remote.pdf", size: 5000, mimeType: "application/pdf", fileExtension: "pdf")
        files.append(uncached)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 280, height: 150), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let responder = AttachmentPanelResponder(store: store)
        window.contentView = responder
        let panel = try XCTUnwrap(QLPreviewPanel.shared())
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
        var manualControl = false
        defer {
            if manualControl { responder.endPreviewPanelControl(panel) }
            panel.orderOut(nil); window.close()
        }
        func waitFor(_ condition: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            return condition()
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        var foreground = false
        if !locked { foreground = try await waitFor { NSApp.isActive } }
        if foreground {
            window.makeKeyAndOrderFront(nil)
            let sourceIsKey = try await waitFor { NSApp.keyWindow === window }
            guard sourceIsKey else { return XCTFail("The test host could not focus the source window") }
        }
        store.quickLook(files[1], among: files, in: responder.state)
        responder.present(try XCTUnwrap(responder.state.previewRequest))
        let ready = try await waitFor { responder.acceptsPreviewPanelControl(panel) }
        XCTAssertTrue(ready)
        if foreground {
            let acquired = try await waitFor { panel.currentController as? AttachmentPanelResponder === responder }
            XCTAssertTrue(acquired, "Quick Look did not acquire the focused window’s responder")
        } else {
            // WindowServer can withhold foreground even when the desktop is unlocked.
            // Exercise the native panel data source and navigation via its normal lifecycle callback.
            XCTAssertTrue(responder.acceptsPreviewPanelControl(panel))
            if panel.currentController as? AttachmentPanelResponder !== responder {
                manualControl = true
                responder.beginPreviewPanelControl(panel)
            }
        }
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(panel.dataSource === responder)
        XCTAssertTrue(panel.delegate === responder)
        XCTAssertEqual(responder.numberOfPreviewItems(in: panel), 4)
        XCTAssertEqual(panel.currentPreviewItemIndex, 1)
        let anchor = AttachmentSourceView(frame: NSRect(x: 16, y: 24, width: 100, height: 80))
        anchor.fileID = files[1].id
        responder.addSubview(anchor)
        responder.state.previewSources.add(anchor)
        let item = try XCTUnwrap(panel.currentPreviewItem)
        XCTAssertEqual(panel.delegate?.previewPanel?(panel, sourceFrameOnScreenFor: item), window.convertToScreen(anchor.frame))
        anchor.isHidden = true
        XCTAssertEqual(panel.delegate?.previewPanel?(panel, sourceFrameOnScreenFor: item), .zero)
        XCTAssertEqual(panel.currentPreviewItem?.previewItemURL?.lastPathComponent, "second.pdf")
        let right = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124))
        XCTAssertTrue(responder.previewPanel(panel, handle: right))
        let moved = try await waitFor { panel.currentPreviewItemIndex == 2 }
        XCTAssertTrue(moved)
        XCTAssertEqual(panel.currentPreviewItem?.previewItemURL?.lastPathComponent, "third.pdf")

        XCTAssertTrue(responder.previewPanel(panel, handle: right))
        let pending = try await waitFor { store.downloading.contains(uncached.id) }
        XCTAssertTrue(pending)
        XCTAssertEqual(responder.state.pendingPreviewID, uncached.id)
        XCTAssertEqual(panel.currentPreviewItemIndex, 2)
        XCTAssertEqual(panel.currentPreviewItem?.previewItemURL?.lastPathComponent, "third.pdf")
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53))
        XCTAssertTrue(responder.previewPanel(panel, handle: escape))
        XCTAssertNil(responder.state.pendingPreviewID)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.currentPreviewItemIndex, 2)
        store.cancelDownload(uncached)
        XCTAssertTrue(responder.previewPanel(panel, handle: escape))
        if !locked {
            let dismissed = try await waitFor { !panel.isVisible }
            XCTAssertTrue(dismissed)
        }
    }
}

private extension URL {
    func suffixComponents(_ count: Int) -> [String] { Array(pathComponents.suffix(count)) }
}


private final class WaitingFileProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {} // Stays pending until the user cancels.
    override func stopLoading() {}
}
