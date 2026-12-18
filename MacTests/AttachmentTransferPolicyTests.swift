#if os(macOS)
import AppKit
#endif
import Foundation
import ImageIO
import os
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

/// Request-level checks exercise browsing and opening with independently observable thumbnail and original URLs.
@MainActor
final class AttachmentTransferPolicyTests: XCTestCase {
    private struct Fixture {
        let store: AttachmentStore
        let directory: URL
        let network: PreviewProtocol.Server
        let pdf = MMFile(id: "figure", name: "Detector.pdf", size: 2048, mimeType: "application/pdf", fileExtension: "pdf")
        let image = MMFile(id: "image", name: "Detector.png", size: 2048, mimeType: "image/png", fileExtension: "png")
    }

    private func fixture(holdOriginal: Bool = false) throws -> Fixture {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pdf = root.appending(component: "source.pdf")
        try TestPDF.write(to: pdf)
        let server = PreviewProtocol.Server(pdf: try Data(contentsOf: pdf), holdOriginal: holdOriginal)
        let host = UUID().uuidString.lowercased() + ".invalid"
        PreviewProtocol.servers.withLock { $0[host] = server }
        let disk = WorkspaceDisk(root: root.appending(path: "support/.workspaces"))
        addTeardownBlock {
            server.releaseOriginal.signal()
            PreviewProtocol.servers.withLock { $0[host] = nil }
            try disk.remove("me")
            try? FileManager.default.removeItem(at: root)
        }
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [PreviewProtocol.self]
        let client = try MattermostClient(server: XCTUnwrap(URL(string: "https://" + host)), token: "fixture", configuration: session)
        let store = AttachmentStore(cacheRoot: root.appending(component: "cache"), supportRoot: root.appending(component: "support"))
        store.useWorkspaceDisk(disk)
        store.configure(client: client, accountID: "me")
        return Fixture(store: store, directory: root, network: server)
    }

    func testSQLSearchBackfillsBeyondFirstHundredAndReplacesOldCheckpoint() async throws {
        let fixture = try fixture()
        let disk = WorkspaceDisk(root: fixture.directory.appending(path: "support/.workspaces"))
        try disk.withDatabase("me") { db in
            try db.execute("INSERT INTO file_sync VALUES (1,'allowed','2026-12-01')")
        }
        fixture.network.sqlSearch.withLock { $0 = true }
        fixture.store.prune(keepingChannels: ["allowed"])
        fixture.store.syncLibrary()
        for _ in 0..<500 where fixture.store.scannedFiles != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(fixture.store.scannedFiles)
        XCTAssertNil(fixture.store.syncFailure)
        let result = try await fixture.store.libraryPage(LibraryFilter(), limit: 300)
        XCTAssertEqual(result.counts[.all], 237)
        XCTAssertEqual(Set(result.entries.map(\.id)).count, 237)
        XCTAssertEqual(fixture.network.terms.withLock { $0 }, [
            "after:1970-01-01", "after:1970-01-01 before:2021-01-05", "after:1970-01-01 before:2021-01-03"
        ])
        fixture.store.syncLibrary(force: true)
        for _ in 0..<300 where fixture.store.scannedFiles != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(fixture.store.syncFailure)
        XCTAssertEqual(fixture.network.terms.withLock { $0.count }, 4)
        XCTAssertNotEqual(fixture.network.terms.withLock { $0.last }, "after:1970-01-01")
    }

    func testSaturatedDayStillAdvancesToEarlierHistory() throws {
        var cursor = FileHistoryCursor(since: "1970-01-01")
        let files = (0..<100).map { index in
            MMFile(id: "f\(index)", name: "a.png", size: 1, mimeType: "image/png", fileExtension: "png",
                   createdAt: Date(timeIntervalSince1970: 1609459200))
        }
        XCTAssertTrue(try cursor.advance(files))
        XCTAssertEqual(cursor.saturatedDay, "2021-01-01")
        XCTAssertEqual(cursor.terms, "after:1970-01-01 before:2021-01-01")
        XCTAssertThrowsError(try cursor.advance(files))
    }

    func testMetadataSyncContinuesPastFilteredPageAndPrunesColdRecords() async throws {
        let fixture = try fixture()
        let store = fixture.store
        store.prune(keepingChannels: ["allowed"])
        fixture.network.pages.withLock { $0 = ["lost", "allowed", ""] }
        store.syncLibrary()
        for _ in 0..<300 where store.scannedFiles != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(store.syncFailure)
        XCTAssertNil(store.scannedFiles)
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, Array(repeating: "/api/v4/files/search", count: 3))
        XCTAssertTrue(store.records.isEmpty)
        let result = try await store.libraryPage(LibraryFilter(text: "det"), limit: 10)
        XCTAssertEqual(result.entries.map(\.channelID), ["allowed"])
        let record = try await store.libraryRecord("figure")
        XCTAssertEqual(record?.channelID, "allowed")
        let checkpoint = try WorkspaceDisk(root: fixture.directory.appending(path: "support/.workspaces")).withDatabase("me") { db in
            try db.query("SELECT since FROM file_sync WHERE channels='v2:allowed'") { $0.text(0) }.first
        }
        XCTAssertNotNil(checkpoint)
        store.prune(keepingChannels: [])
        let pruned = try await store.libraryPage(LibraryFilter(), limit: 10)
        XCTAssertTrue(pruned.entries.isEmpty)
    }

    func testVisiblePDFProducesReusableCompressedThumbnailWithoutRetainingOriginal() async throws {
        let fixture = try fixture()
        await fixture.store.prepare(fixture.pdf)
        let preview = try XCTUnwrap(fixture.store.thumbnailURLs[fixture.pdf.id])
        XCTAssertNotNil(CGImageSourceCreateWithURL(preview as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        XCTAssertEqual(fixture.store.info(for: fixture.pdf)?.isPlot, true)
        XCTAssertNil(fixture.store.localFiles[fixture.pdf.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appending(path: "cache/me/figure/Detector.pdf").path))
        await fixture.store.prepare(fixture.pdf)
        XCTAssertEqual(fixture.network.requests.withLock { $0.filter { $0 == "/api/v4/files/figure" }.count }, 1)
    }

    #if os(macOS)
    func testInlineImageReservesSpaceBeforeLoadingItsPreview() async throws {
        let fixture = try fixture()
        func height(of file: MMFile) -> CGFloat {
            let card = AttachmentCard(file: file, context: { [file] }, store: fixture.store)
                .frame(width: 320).fixedSize(horizontal: false, vertical: true)
            return NSHostingView(rootView: card).fittingSize.height
        }
        let wide = MMFile(id: "wide", name: "wide.png", size: 42, mimeType: "image/png", fileExtension: "png",
                          width: 1024, height: 576)
        let square = MMFile(id: "image", name: "square.png", size: 42, mimeType: "image/png", fileExtension: "png",
                            width: 640, height: 640)
        XCTAssertEqual(height(of: wide), 180, accuracy: 1)
        XCTAssertEqual(height(of: fixture.image), 240, accuracy: 1, "Unknown dimensions start at 4:3")
        let before = height(of: square)
        XCTAssertEqual(before, 320, accuracy: 1)
        XCTAssertTrue(fixture.network.requests.withLock { $0.isEmpty })

        await fixture.store.prepare(square, preferPreview: true)
        XCTAssertNotNil(fixture.store.thumbnailURL(for: square))
        XCTAssertEqual(height(of: square), before, accuracy: 1)
        XCTAssertEqual(height(of: fixture.image), before, accuracy: 1, "A cached preview supplies missing dimensions")
    }

    func testScrollingRequestsOnlyVisibleAttachmentSources() async throws {
        let fixture = try fixture()
        let content = ScrollView {
            VStack(spacing: 0) {
                AttachmentThumbnail(file: fixture.image, store: fixture.store).frame(height: 100)
                Color.clear.frame(height: 900)
                AttachmentThumbnail(file: fixture.pdf, store: fixture.store).frame(height: 100)
            }
        }
        let controller = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 350, height: 200))
        window.orderFront(nil)
        defer { window.close() }

        func waitForThumbnail(_ file: MMFile) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while fixture.store.thumbnailURLs[file.id] == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNotNil(fixture.store.thumbnailURLs[file.id])
        }
        try await waitForThumbnail(fixture.image)
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/image/thumbnail"])

        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        let scroll = try XCTUnwrap(scrollView(in: controller.view))
        let document = try XCTUnwrap(scroll.documentView)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? document.bounds.height - scroll.contentView.bounds.height : 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitForThumbnail(fixture.pdf)
        XCTAssertNil(fixture.store.localFiles[fixture.pdf.id])
    }

    func testNativeTableLoadsOnlyTheExposedPartOfATallGallery() async throws {
        let fixture = try fixture()
        let store = ChatStore(attachments: fixture.store)
        let channel = try XCTUnwrap(PresentationFixture.snapshot().channels.first { $0.id == "dm" })
        let gallery = TranscriptItem(.message("gallery")) {
            VStack(spacing: 0) {
                AttachmentThumbnail(file: fixture.image, store: fixture.store).frame(height: 100)
                Color.clear.frame(height: 900)
                AttachmentThumbnail(file: fixture.pdf, store: fixture.store).frame(height: 100)
            }
        }
        var request = TranscriptPosition()
        request.scrollTo(id: "gallery", anchor: .top)
        let transcript = NativeTranscript(store: store, channel: channel, posts: [], items: [gallery],
                                          request: request, interacted: {}, viewport: { _ in })
        let window = NSWindow(contentViewController: NSHostingController(rootView: transcript))
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 350, height: 200))
        window.orderFront(nil)
        defer { window.close() }

        func waitForThumbnail(_ file: MMFile) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while fixture.store.thumbnailURLs[file.id] == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNotNil(fixture.store.thumbnailURLs[file.id])
        }
        try await waitForThumbnail(fixture.image)
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/image/thumbnail"])
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        let scroll = try XCTUnwrap(scrollView(in: XCTUnwrap(window.contentView)))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 900))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitForThumbnail(fixture.pdf)
        XCTAssertNil(fixture.store.localFiles[fixture.pdf.id])
    }
    #endif

    func testVisibleImageUsesOnlyServerThumbnail() async throws {
        let fixture = try fixture()
        await fixture.store.prepare(fixture.image)
        let preview = try XCTUnwrap(fixture.store.thumbnailURLs[fixture.image.id])
        XCTAssertNotNil(CGImageSourceCreateWithURL(preview as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        XCTAssertNil(fixture.store.localFiles[fixture.image.id])
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/image/thumbnail"])
    }

    func testInlineImageRequestsOnlyPreview() async throws {
        let fixture = try fixture()
        await fixture.store.prepare(fixture.image, preferPreview: true)
        XCTAssertNotNil(fixture.store.thumbnailURL(for: fixture.image))
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/image/preview"])
    }

    func testLoadingAnotherImageDoesNotInvalidateTheObservedCard() async throws {
        let fixture = try fixture()
        let store = fixture.store
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.thumbnailURL(for: fixture.image)
            _ = store.info(for: fixture.image)
        } onChange: {
            changed.withLock { $0 = true }
        }
        let other = MMFile(id: "small", name: "small.png", size: 120, mimeType: "image/png", fileExtension: "png")
        await store.prepare(other, preferPreview: true)
        XCTAssertNotNil(store.thumbnailURL(for: other))
        XCTAssertNotNil(store.info(for: other))
        XCTAssertFalse(changed.withLock { $0 })
        await store.prepare(fixture.image, preferPreview: true)
        XCTAssertTrue(changed.withLock { $0 })
    }

    func testRevisitingPreviewDoesNotInvalidateThumbnails() async throws {
        let fixture = try fixture()
        let store = fixture.store
        await store.prepare(fixture.image, preferPreview: true)
        let changed = OSAllocatedUnfairLock(initialState: false)
        let url = withObservationTracking {
            store.thumbnailURL(for: fixture.image)
        } onChange: {
            changed.withLock { $0 = true }
        }
        let first = try XCTUnwrap(url)
        let lease = await store.acquireVisibleThumbnail(fixture.image, allowOriginal: true, preferPreview: true)
        XCTAssertEqual(lease?.url, first)
        XCTAssertFalse(changed.withLock { $0 })
        lease?.release()
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/image/preview"])
        store.configure(client: nil, accountID: nil)
        XCTAssertTrue(changed.withLock { $0 })
        XCTAssertNil(store.thumbnailURL(for: fixture.image))
    }

    func testInlineImageUpgradesCachedThumbnailAndReusesPreview() async throws {
        let fixture = try fixture()
        await fixture.store.prepare(fixture.image)
        let icon = try XCTUnwrap(fixture.store.thumbnailURLs[fixture.image.id])
        for _ in 0..<2 {
            let lease = await fixture.store.acquireVisibleThumbnail(fixture.image, allowOriginal: true, preferPreview: true)
            let preview = try XCTUnwrap(lease)
            XCTAssertNotEqual(preview.url, icon)
            XCTAssertNotNil(CGImageSourceCreateWithURL(preview.url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            preview.release()
        }
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/image/thumbnail", "/api/v4/files/image/preview"])
    }

    func testMissingPreviewFallsBackToThumbnailWithoutOriginal() async throws {
        let fixture = try fixture()
        let image = MMFile(id: "small", name: "small.png", size: 120, mimeType: "image/png", fileExtension: "png")
        await fixture.store.prepare(image, preferPreview: true)
        await fixture.store.prepare(image, preferPreview: true)
        XCTAssertNotNil(fixture.store.thumbnailURLs[image.id])
        XCTAssertEqual(fixture.network.requests.withLock { $0 }, ["/api/v4/files/small/preview", "/api/v4/files/small/thumbnail"])
    }

    func testNotificationsAndFilteredResultsNeverTriggerFullPDFDownload() async throws {
        let fixture = try fixture()
        let found = try await fixture.store.search("detector")
        let file = try XCTUnwrap(found.first?.file)
        await fixture.store.prepare(file, allowOriginal: false)
        _ = await fixture.store.notificationImage(for: file)
        XCTAssertFalse(fixture.network.requests.withLock { $0.contains("/api/v4/files/figure") })
        XCTAssertNil(fixture.store.localFiles[file.id])
    }

    func testOpenPromotesInFlightPreviewAndRetainsSharedOriginal() async throws {
        let fixture = try fixture(holdOriginal: true)
        let preview = Task { await fixture.store.prepare(fixture.pdf) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !fixture.network.requests.withLock({ $0.contains("/api/v4/files/figure") }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(fixture.network.requests.withLock { $0.contains("/api/v4/files/figure") })
        let release = Task {
            try await Task.sleep(for: .milliseconds(100))
            fixture.network.releaseOriginal.signal()
        }
        let lease = try await fixture.store.acquireOriginal(fixture.pdf)
        try await release.value
        await preview.value
        XCTAssertEqual(try Data(contentsOf: lease.url), fixture.network.pdf)
        XCTAssertEqual(fixture.store.localFiles[fixture.pdf.id], lease.url)
        XCTAssertNotNil(fixture.store.thumbnailURLs[fixture.pdf.id])
        XCTAssertEqual(fixture.network.requests.withLock { $0.filter { $0 == "/api/v4/files/figure" }.count }, 1)
        lease.release()
    }
}

private final class PreviewProtocol: URLProtocol {
    final class Server: Sendable {
        let pdf: Data
        let holdOriginal: Bool
        let releaseOriginal = DispatchSemaphore(value: 0)
        let sqlSearch = OSAllocatedUnfairLock(initialState: false)
        let terms = OSAllocatedUnfairLock(initialState: [String]())
        let pages = OSAllocatedUnfairLock(initialState: [String]())
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        init(pdf: Data, holdOriginal: Bool) { self.pdf = pdf; self.holdOriginal = holdOriginal }
    }

    static let servers = OSAllocatedUnfairLock(initialState: [String: Server]())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host, let server = Self.servers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        server.requests.withLock { $0.append(url.path) }
        let data: Data
        let status: Int
        let type: String
        switch url.path {
        case "/api/v4/files/figure":
            if server.holdOriginal, server.releaseOriginal.wait(timeout: .now() + 5) == .timedOut {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            (data, status, type) = (server.pdf, 200, "application/pdf")
        case "/api/v4/files/image/thumbnail", "/api/v4/files/image/preview", "/api/v4/files/small/thumbnail":
            let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
            (data, status, type) = (Data(base64Encoded: png)!, 200, "image/png")
        case "/api/v4/files/figure/thumbnail", "/api/v4/files/small/preview":
            (data, status, type) = (Data(), 404, "application/json")
        case "/api/v4/files/search" where server.sqlSearch.withLock({ $0 }):
            do {
                let stream = request.httpBodyStream ?? InputStream(data: request.httpBody ?? Data())
                stream.open()
                defer { stream.close() }
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: stream) as? [String: Any])
                let terms = try XCTUnwrap(body["terms"] as? String)
                server.terms.withLock { $0.append(terms) }
                let before = terms.components(separatedBy: " before:").dropFirst().first ?? "9999-12-31"
                let after = String(terms.dropFirst(6).prefix(10))
                var files: [String: Any] = [:]
                var order: [String] = []
                // 45 per day, with a partial newest day. Each cutoff splits a day.
                if body["page"] as? Int == 0 {
                    for index in (0..<237).reversed() {
                        let day = "2021-01-0" + String(1 + index / 45)
                        guard day > after && day < before else { continue }
                        let id = "f\(index)"
                        order.append(id)
                        files[id] = ["id": id, "name": "photo.png", "size": 1, "mime_type": "image/png",
                                     "extension": "png", "channel_id": "allowed",
                                     "create_at": (1609459200 + index / 45 * 86400 + index) * 1000]
                        if order.count == 100 { break }
                    }
                }
                data = try JSONSerialization.data(withJSONObject: ["order": order, "file_infos": files])
                status = 200
                type = "application/json"
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
        case "/api/v4/files/search":
            let channel = server.pages.withLock { $0.isEmpty ? "channel" : $0.removeFirst() }
            let files = channel.isEmpty ? #"{"order":[],"file_infos":{}}"# : #"{"order":["figure"],"file_infos":{"figure":{"id":"figure","name":"Detector.pdf","channel_id":"\#(channel)","size":2048,"mime_type":"application/pdf","extension":"pdf"}}}"#
            (data, status, type) = (Data(files.replacingOccurrences(of: "figure", with: channel == "lost" ? "hidden" : "figure").utf8), 200, "application/json")
        default:
            XCTFail("Unexpected attachment request " + url.path)
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": type, "Content-Length": String(data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
