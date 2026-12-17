import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MFlowCore

final class MattermostClientTests: XCTestCase {
    func client(token: String = "fixture") throws -> MattermostClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MattermostFixture.self]
        return try MattermostClient(
            server: URL(string: "https://example.invalid/chat")!, token: token, configuration: config
        )
    }

    func testRejectsInvalidServerOrToken() {
        for address in ["http://example.invalid", "https://user@example.invalid", "https://example.invalid?q=1"] {
            XCTAssertThrowsError(try MattermostClient(server: URL(string: address)!, token: "fixture"))
        }
        XCTAssertThrowsError(try client(token: "abc\r\nOther: header"))
    }

    func testResolvesDirectAndGroupConversations() async throws {
        let client = try client()
        let me = try await client.currentUser()
        let channels = try await client.channels(for: me.id)
        XCTAssertEqual(channels.map(\.displayName), ["Alex Chen", "Alex Chen, Jo Rivera", "Town Square", "Sam"])
        XCTAssertEqual(channels.map(\.type), ["D", "G", "O", "D"])
        XCTAssertEqual(channels[2].teamID, "team")
        XCTAssertEqual(channels[2].teamDisplayName, "Site Operations")
        XCTAssertNil(channels[0].teamDisplayName)
    }

    func testChannelTimeZonesAndDirectMessageCreation() async throws {
        let client = try client()
        let zones = try await client.channelTimeZones(in: "open")
        XCTAssertEqual(zones, ["Europe/Zurich", "Asia/Tokyo"])
        let dm = try await client.openDirectMessage(with: "alex", userID: "sam")
        XCTAssertEqual(dm.directPartnerID(for: "sam"), "alex")
    }

    func testGroupTitleResolvesMissingGroupsAndSparseProfiles() async throws {
        for token in ["omitted", "sparse"] {
            let channels = try await client(token: token).channels(for: "sam")
            XCTAssertEqual(channels[1].displayName, "Alex Chen, Jo Rivera")
        }
    }

    func testChannelDirectoryOutagesStillAllowBrowsing() async throws {
        let channels = try await client(token: "limited").channels(for: "sam", username: "sam")
        XCTAssertEqual(channels.count, 4)
        XCTAssertEqual(channels[0].displayName, "Member alex")
        XCTAssertEqual(channels[1].displayName, "alex, jo")
        XCTAssertEqual(channels[2].displayName, "Town Square")
        XCTAssertNil(channels[2].teamDisplayName)
    }

    func testChronologicalPageOmitsOutOfPageContextAndDeletedMessages() async throws {
        let page = try await client().postPage(in: "direct", before: "anchor")
        XCTAssertTrue(page.hasOlder)
        XCTAssertEqual(page.posts.map(\.id), ["old", "new"])
        XCTAssertEqual(page.posts.map(\.createdAt.timeIntervalSince1970), [1, 2])
    }

    func testFullPageWithEmptyPreviousIDIsTheBeginningOfHistory() async throws {
        let page = try await client().postPage(in: "direct")
        XCTAssertEqual(page.posts.count, MattermostClient.pageSize)
        XCTAssertFalse(page.hasOlder)
    }

    func testSendPreservesTextAndPendingID() async throws {
        let client = try client()
        let message = "  Text with #, ? and 🌱\n"
        let post = try await client.send(message, in: "direct", pendingPostID: "stableDraftID")
        XCTAssertEqual(post.message, message)
        XCTAssertEqual(post.pendingPostID, "stableDraftID")
        XCTAssertEqual(post.channelID, "direct")
        try await client.logout()
    }

    func testExpiredSessionRetainsStatus() async throws {
        do {
            _ = try await client(token: "expired").currentUser()
            XCTFail("Expected an authorization error")
        } catch let error as MattermostError {
            XCTAssertTrue(error.isUnauthorized)
            XCTAssertEqual(error.localizedDescription, "Session expired")
        }
    }
}

private final class MattermostFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let (status, json) = try response()
            let data = try JSONSerialization.data(withJSONObject: json)
            let http = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func response() throws -> (Int, Any) {
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.host, "example.invalid")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        let token = request.value(forHTTPHeaderField: "Authorization")
        if token == "Bearer expired" { return (401, ["message": "Session expired"]) }
        XCTAssertTrue(["Bearer fixture", "Bearer limited", "Bearer omitted", "Bearer sparse"].contains(token))

        let me = ["id": "sam", "username": "sam", "nickname": "Sam"]
        let alex = ["id": "alex", "username": "alex", "first_name": "Alex", "last_name": "Chen"]

        switch (request.httpMethod, url.path) {
        case ("GET", "/chat/api/v4/users/me"):
            return (200, me)
        case ("GET", "/chat/api/v4/users/sam/channels"):
            return (200, [
                channel("open", type: "O", name: "town-square", display: "Town Square", time: 2),
                channel("self", type: "D", name: "sam__sam", display: "", time: 1),
                channel("direct", type: "D", name: "alex__sam", display: "", time: 4),
                channel("group", type: "G", name: "group", display: "alex, jo, sam", time: 3)
            ])
        case ("POST", "/chat/api/v4/users/ids"):
            if token == "Bearer limited" { return (403, ["message": "Directory unavailable"]) }
            XCTAssertEqual(try JSONDecoder().decode([String].self, from: body()), ["alex", "sam"])
            return (200, [alex, me])
        case ("POST", "/chat/api/v4/users/usernames"):
            if token == "Bearer limited" { return (403, ["message": "Directory unavailable"]) }
            XCTAssertEqual(try JSONDecoder().decode([String].self, from: body()), ["jo"])
            return (200, [["id": "jo", "username": "jo", "first_name": "Jo", "last_name": "Rivera"]])
        case ("POST", "/chat/api/v4/users/group_channels"):
            if token == "Bearer omitted" { return (200, [:] as [String: Any]) }
            if token == "Bearer sparse" { return (200, ["group": [me, ["id": "alex", "username": "alex", "nickname": "Al"], ["id": "jo", "username": "jo"]]]) }
            if token == "Bearer limited" { return (503, ["message": "Directory unavailable"]) }
            XCTAssertEqual(try JSONDecoder().decode([String].self, from: body()), ["group"])
            return (200, ["group": [me, alex, ["id": "jo", "username": "jo", "nickname": "Jo Rivera"]]])
        case ("GET", "/chat/api/v4/users/sam/teams"):
            if token == "Bearer limited" { return (503, ["message": "Teams unavailable"]) }
            return (200, [
                ["id": "other", "display_name": "Site Operations", "name": "different-team"],
                ["id": "team", "display_name": "Site Operations", "name": "ops"]
            ])
        case ("GET", "/chat/api/v4/channels/open/timezones"):
            return (200, ["Europe/Zurich", "Asia/Tokyo"])
        case ("POST", "/chat/api/v4/channels/direct"):
            XCTAssertEqual(try JSONDecoder().decode([String].self, from: body()), ["sam", "alex"])
            return (201, channel("direct", type: "D", name: "alex__sam", display: "", time: 0))
        case ("GET", "/chat/api/v4/channels/direct/posts"):
            let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertTrue(query.contains(.init(name: "per_page", value: "60")))
            XCTAssertTrue(query.contains(.init(name: "skipFetchThreads", value: "true")))
            if !query.contains(where: { $0.name == "before" }) {
                let order = (1...60).reversed().map { String($0) }
                let posts = Dictionary(uniqueKeysWithValues: order.map { ($0, post($0, time: Int($0)!)) })
                return (200, ["order": order, "posts": posts, "prev_post_id": ""])
            }
            XCTAssertTrue(query.contains(.init(name: "before", value: "anchor")))
            return (200, [
                "order": ["deleted", "new", "old"],
                "prev_post_id": "earlier",
                "posts": [
                    "old": post("old", time: 1_000), "new": post("new", time: 2_000),
                    "deleted": post("deleted", time: 3_000, deleteAt: 4_000),
                    "context": post("context", time: 500)
                ]
            ])
        case ("POST", "/chat/api/v4/posts"):
            let fields = try JSONDecoder().decode([String: String].self, from: body())
            XCTAssertEqual(fields["channel_id"], "direct")
            XCTAssertEqual(fields["pending_post_id"], "stableDraftID")
            return (201, post("sent", time: 5_000, message: try XCTUnwrap(fields["message"])))
        case ("POST", "/chat/api/v4/users/logout"):
            return (200, ["status": "OK"])
        default:
            XCTFail("Unexpected fixture request to \(url.path)")
            return (404, ["message": "Unknown fixture route"])
        }
    }

    private func channel(_ id: String, type: String, name: String, display: String, time: Int) -> [String: Any] {
        ["id": id, "team_id": type == "O" ? "team" : "", "type": type,
         "name": name, "display_name": display, "last_post_at": time]
    }

    private func post(_ id: String, time: Int, deleteAt: Int = 0, message: String = "Text") -> [String: Any] {
        ["id": id, "channel_id": "direct", "user_id": "sam", "message": message,
         "create_at": time, "delete_at": deleteAt]
    }

    private func body() throws -> Data {
        if let body = request.httpBody { return body }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}
