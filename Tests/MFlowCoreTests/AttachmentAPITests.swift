import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MFlowCore

final class AttachmentAPITests: XCTestCase {
    private func client() throws -> MattermostClient {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [AttachmentProtocol.self]
        return try MattermostClient(server: URL(string: "https://files.invalid")!, token: "fixture", configuration: session)
    }

    func testInlineImageDimensionsSurvivePostCaching() throws {
        let data = Data(#"""
            {"id":"post","channel_id":"channel","user_id":"user","create_at":1000,"message":"","metadata":{"files":[
              {"id":"wide","name":"wide.png","size":42,"mime_type":"image/png","extension":"png","width":1024,"height":576},
              {"id":"legacy","name":"old.png","size":42,"mime_type":"image/png","extension":"png"}
            ]}}
            """#.utf8)
        let post = try JSONDecoder().decode(MMPost.self, from: data)
        let wide = try XCTUnwrap(post.files.first)
        XCTAssertEqual(wide.imageAspectRatio, 16.0 / 9.0)
        XCTAssertNil(post.files.last?.imageAspectRatio)
        let cached = try JSONDecoder().decode(MMPost.self, from: JSONEncoder().encode(post))
        XCTAssertEqual(cached.files, post.files)
    }

    func testImageAspectRequiresBothPositiveImageDimensions() {
        func image(_ width: Int?, _ height: Int?) -> MMFile {
            MMFile(id: "img", name: "photo.jpg", size: 42, mimeType: "image/jpeg", fileExtension: "jpg",
                   width: width, height: height)
        }
        XCTAssertEqual(image(300, 400).imageAspectRatio, 0.75)
        XCTAssertNil(image(0, 400).imageAspectRatio)
        XCTAssertNil(image(300, -1).imageAspectRatio)
        XCTAssertNil(image(nil, 400).imageAspectRatio)
        XCTAssertNil(image(300, nil).imageAspectRatio)
        let pdf = MMFile(id: "doc", name: "plot.pdf", size: 42, mimeType: "application/pdf", fileExtension: "pdf",
                         width: 300, height: 400)
        XCTAssertNil(pdf.imageAspectRatio)
    }

    func testOrderedSearchAcrossTeamsAndOriginalMetadata() async throws {
        let api = try client()
        let files = try await api.searchFiles("in:tracking residual", page: 1)
        XCTAssertEqual(files.map(\.id), ["plot2", "plot1"])
        XCTAssertEqual(files.first?.createdAt?.timeIntervalSince1970, 12)
        XCTAssertEqual(files.first?.channelID, "channel")
        let detail = try await api.fileInfo("plot1")
        XCTAssertTrue(detail.isPDF)
        XCTAssertEqual(detail.userID, "user")
        for id in ["../other", "one/two", "untrusted_name", "%2F"] {
            do { _ = try await api.fileInfo(id); XCTFail("Unexpected file identifier") }
            catch MattermostError.invalidIdentifier {}
        }
    }

    func testDownloadUploadAndAttachmentOnlyThreadReply() async throws {
        let api = try client()
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appending(path: "Z+jets & μ.pdf")
        #if os(Linux)
        // Foundation on Linux cannot finish a download served by a URLProtocol. LinuxNetworkTests covers file transfers.
        try Data("sample PDF data".utf8).write(to: destination)
        #else
        try await api.downloadFile("original", to: destination)
        #endif
        XCTAssertEqual(try Data(contentsOf: destination), Data("sample PDF data".utf8))
        let result = try await api.uploadFile(destination, in: "channel")
        XCTAssertEqual(result.map(\.id), ["plot1"])
        let reply = try await api.send("", in: "channel", pendingPostID: "pending", rootID: "root", fileIDs: result.map(\.id))
        XCTAssertEqual(reply.fileIDs, ["plot1"])
        XCTAssertEqual(reply.rootID, "root")
    }
}

private final class AttachmentProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "files.invalid")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            let file: [String: Any] = ["id": "plot1", "name": "Z+jets & μ.pdf", "extension": "pdf", "mime_type": "application/pdf",
                                       "size": 15, "user_id": "user", "post_id": "post", "channel_id": "channel", "create_at": 12000]
            let bytes: Data
            switch (request.httpMethod, url.path) {
            case ("POST", "/api/v4/files/search"):
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bodyData()) as? [String: Any])
                XCTAssertEqual(body["terms"] as? String, "in:tracking residual")
                XCTAssertEqual(body["page"] as? Int, 1)
                var other = file
                other["id"] = "plot2"
                bytes = try JSONSerialization.data(withJSONObject: ["order": ["plot2", "plot1"], "file_infos": ["plot1": file, "plot2": other]])
            case ("GET", "/api/v4/files/plot1/info"):
                bytes = try JSONSerialization.data(withJSONObject: file)
            case ("GET", "/api/v4/files/original"):
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "*/*")
                bytes = Data("sample PDF data".utf8)
            case ("POST", "/api/v4/files"):
                let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
                XCTAssertTrue(parts.percentEncodedQuery?.contains("Z%2Bjets") == true)
                XCTAssertTrue(parts.queryItems?.contains(URLQueryItem(name: "filename", value: "Z+jets & μ.pdf")) == true)
                XCTAssertTrue(parts.queryItems?.contains(URLQueryItem(name: "channel_id", value: "channel")) == true)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
                #if !os(Linux) // Foundation on Linux hides the uploaded file from a URLProtocol.
                XCTAssertEqual(try bodyData(), Data("sample PDF data".utf8))
                #endif
                bytes = try JSONSerialization.data(withJSONObject: ["file_infos": [file]])
            case ("POST", "/api/v4/posts"):
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bodyData()) as? [String: Any])
                XCTAssertEqual(body["root_id"] as? String, "root")
                XCTAssertEqual(body["file_ids"] as? [String], ["plot1"])
                XCTAssertEqual(body["message"] as? String, "")
                XCTAssertEqual(body["pending_post_id"] as? String, "pending")
                bytes = Data(#"{"id":"reply","channel_id":"channel","user_id":"user","create_at":15000,"root_id":"root","file_ids":["plot1"],"message":""}"#.utf8)
            default:
                throw URLError(.unsupportedURL)
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": String(bytes.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func bodyData() throws -> Data {
        if let data = request.httpBody { return data }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buf = [UInt8](repeating: 0, count: 512)
        while true {
            let n = stream.read(&buf, maxLength: buf.count)
            guard n >= 0 else { throw stream.streamError ?? URLError(.cannotDecodeContentData) }
            if n == 0 { return bytes }
            bytes.append(contentsOf: buf.prefix(n))
        }
    }
}
