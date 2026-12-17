import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MFlowCore

final class FavoriteTests: XCTestCase {
    func testMovePreservesUnrelatedCategoryFieldsAndNeverWritesAStaleUnfavorite() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FavoriteFixture.self]
        let client = try MattermostClient(server: URL(string: "https://fixture.invalid")!, token: "fixture", configuration: config)
        let dm = try JSONDecoder().decode(MMChannel.self, from: Data(#"{"id":"dm","type":"D","team_id":"","name":"dm","display_name":"DM","last_post_at":0}"#.utf8))
        let ids = try await client.favorites(userID: "user", teamID: "team")
        XCTAssertEqual(ids, ["other"])
        let stale = try await client.favoriteMove(userID: "user", teamID: "team", channel: dm, adding: false)
        XCTAssertNil(stale)
        let add = try await client.favoriteMove(userID: "user", teamID: "team", channel: dm, adding: true)
        let move = try XCTUnwrap(add)
        XCTAssertEqual(move.previousCustomCategory, "Lab")
        XCTAssertEqual(move.changesMuteTo, false)
        try await client.applyFavoriteMove(move)

        let other = try JSONDecoder().decode(MMChannel.self, from: Data(#"{"id":"other","type":"G","team_id":"","name":"other","display_name":"Group","last_post_at":0}"#.utf8))
        let remove = try await client.favoriteMove(userID: "user", teamID: "team", channel: other, adding: false)
        try await client.applyFavoriteMove(XCTUnwrap(remove))
    }
}

private final class FavoriteFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(url.path, "/api/v4/users/user/teams/team/channels/categories")
        let data: Data
        if request.httpMethod == "GET" {
            data = Data(#"""
            {"categories":[
                {"type":"favorites","user_id":"user","team_id":"team","channel_ids":["other"],"sorting":"manual","collapsed":true,"future_field":23},
                {"type":"custom","user_id":"user","team_id":"team","display_name":"Lab","muted":true,"channel_ids":["first","dm","last"]},
                {"type":"direct_messages","user_id":"user","team_id":"team","channel_ids":null}
            ]}
            """#.utf8)
        } else {
            XCTAssertEqual(request.httpMethod, "PUT")
            let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream!
            stream.open()
            defer { stream.close() }
            let changes = try! JSONSerialization.jsonObject(with: stream) as! [[String: Any]]
            XCTAssertEqual(changes.count, 2)
            let adding = changes[0]["type"] as? String == "favorites"
            let stars = changes[adding ? 0 : 1]
            XCTAssertEqual(stars["future_field"] as? Int, 23)
            XCTAssertEqual(stars["sorting"] as? String, "manual")
            XCTAssertEqual(stars["collapsed"] as? Bool, true)
            XCTAssertEqual(stars["channel_ids"] as? [String], adding ? ["dm", "other"] : [])
            if adding {
                XCTAssertEqual(changes[1]["channel_ids"] as? [String], ["first", "last"])
            } else {
                XCTAssertEqual(changes[0]["type"] as? String, "direct_messages")
                XCTAssertEqual(changes[0]["channel_ids"] as? [String], ["other"])
            }
            data = try! JSONSerialization.data(withJSONObject: changes)
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
