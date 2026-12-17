import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MFlowCore

final class InboxAPITests: XCTestCase {
    func testFollowLevelsRoundTripWithoutDiscardingOtherPreferences() {
        let original = ["desktop": "default", "push": "all", "email": "mention", "other_setting": "x"]
        XCTAssertEqual(FollowLevel(notifications: original, globalDesktop: "all"), .everything)
        XCTAssertEqual(FollowLevel(notifications: original, globalDesktop: nil), .mentions)
        for level in FollowLevel.allCases {
            let updated = level.applying(to: original)
            XCTAssertEqual(FollowLevel(notifications: updated, globalDesktop: nil), level)
            XCTAssertEqual(updated["push"], level == .muted ? "none" : "all")
            XCTAssertEqual(updated["email"], "mention")
            XCTAssertEqual(updated["other_setting"], "x")
            XCTAssertEqual(updated["channel_auto_follow_threads"], level == .everything ? "on" : "off")
        }
    }

    func testExpandedHistoryRequestsIncludeReplies() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxAPIFixture.self]
        let client = try MattermostClient(server: URL(string: "https://example.invalid")!, token: "fixture", configuration: config)
        let context = try await client.unreadTimeline(userID: "user", channelID: "expanded", collapsed: false)
        let newer = try await client.timeline(after: "root", in: "expanded", collapsed: false)
        XCTAssertEqual(context.map(\.id), ["reply"])
        XCTAssertEqual(newer.map(\.id), ["reply"])
    }

    func testPaginatedUnreadBoundaryAndThreadContents() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxAPIFixture.self]
        let client = try MattermostClient(server: URL(string: "https://example.invalid")!, token: "fixture", configuration: config)
        let members = try await client.memberships(userID: "user")
        XCTAssertEqual(members.count, 201)
        let posts = try await client.unreadPosts(userID: "user", channelID: "channel", since: Date(timeIntervalSince1970: 2), collapsed: false)
        XCTAssertEqual(posts.map(\.id), ["p3", "p4", "p5"])
        let context = try await client.unreadTimeline(userID: "user", channelID: "channel")
        XCTAssertEqual(context.map(\.id), ["p2", "p3", "p4"])
        let latest = try await client.latestTimelinePost(channelID: "channel")
        XCTAssertEqual(latest?.id, "p5")
        let thread = try await client.thread("root")
        XCTAssertEqual(thread.count, 102)
        XCTAssertEqual(thread.first?.id, "root")
        XCTAssertEqual(thread.last?.id, "reply102")
        try await client.markThreadUnread("root", teamID: "team", userID: "user", from: "p4")
        try await client.markThreadRead("root", teamID: "team", userID: "user", through: Date(timeIntervalSince1970: 4))
        try await client.updateDesktopNotifications("none", in: "channel", userID: "user")
    }

    func testChannelActivityFindsUnfollowedRepliesAcrossPagesUsingTheCapturedCursor() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxAPIFixture.self]
        let client = try MattermostClient(server: URL(string: "https://activity.invalid")!, token: "fixture", configuration: config)
        let boundary = Date(timeIntervalSince1970: 2)
        let captured = try await client.unreadPosts(userID: "user", channelID: "channel", since: boundary,
                                                    collapsed: false, fromLatestPage: true)
        let current = try await client.unreadPosts(userID: "user", channelID: "channel", since: boundary, collapsed: false)
        XCTAssertEqual(captured.map(\.id), (3...107).map { "p\($0)" })
        XCTAssertEqual(current, captured)
        XCTAssertEqual(captured.filter { !$0.rootID.isEmpty }.map(\.id), ["p4", "p106"])
    }

    func testScopedFollowLookupAndUnreadDirectoryFilters() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InboxAPIFixture.self]
        let client = try MattermostClient(server: URL(string: "https://example.invalid")!, token: "fixture", configuration: config)
        let list = try await client.followedThreads(userID: "user", teamID: "team", unreadOnly: true, excludeDirect: true)
        XCTAssertEqual(list.map(\.id), ["followed"])
        let followed = try await client.followedThread("followed", teamID: "team", userID: "user")
        XCTAssertEqual(followed, list.first)
        let absent = try await client.followedThread("absent", teamID: "team", userID: "user")
        XCTAssertNil(absent)
        do {
            _ = try await client.followedThread("forbidden", teamID: "team", userID: "user")
            XCTFail("A forbidden lookup must not be treated as an unfollowed thread")
        } catch MattermostError.http(status: 403, message: _) {}
    }
}

private final class InboxAPIFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        var json: Any = ["status": "OK"]
        var status = 200
        switch url.path {
        case "/api/v4/users/user/channels/channel/posts/unread" where url.host == "activity.invalid":
            // Full initial page with an older server's empty cursor fields.
            json = activityPage(2...101)
        case "/api/v4/channels/channel/posts" where url.host == "activity.invalid":
            XCTAssertEqual(query["collapsedThreads"], "false")
            XCTAssertEqual(query["skipFetchThreads"], "true")
            switch (query["before"], query["after"]) {
            case (nil, nil):
                json = activityPage(8...107)
            case ("p8", nil):
                json = activityPage(1...8)
            case (nil, "p101"):
                var partial = activityPage(101...104)
                partial["has_next"] = true
                json = partial
            case (nil, "p104"):
                json = activityPage(104...107)
            default:
                XCTFail("Unexpected activity page \(query)")
                json = page([])
            }
        case "/api/v4/users/user/teams/team/threads":
            XCTAssertEqual(query["threadsOnly"], "true")
            XCTAssertEqual(query["unread"], "true")
            XCTAssertEqual(query["excludeDirect"], "true")
            json = ["threads": [followedRecord]]
        case "/api/v4/users/user/teams/team/threads/followed":
            json = followedRecord
        case "/api/v4/users/user/teams/team/threads/absent":
            status = 404
        case "/api/v4/users/user/teams/team/threads/forbidden":
            status = 403
        case "/api/v4/users/user/channel_members":
            XCTAssertEqual(query["per_page"], "200")
            XCTAssertTrue(["0", "1"].contains(query["page"]))
            let numbers = query["page"] == "0" ? 1...200 : 201...201
            json = numbers.map { ["channel_id": "c" + String($0), "last_viewed_at": 1000, "msg_count": 0,
                                    "mention_count": 0, "notify_props": [:]] as [String: Any] }
        case "/api/v4/users/user/channels/expanded/posts/unread", "/api/v4/channels/expanded/posts":
            XCTAssertEqual(query["collapsedThreads"], "false")
            var reply = post("reply", time: 2, root: "root")
            reply["channel_id"] = "expanded"
            json = page([reply])
        case "/api/v4/users/user/channels/channel/posts/unread":
            XCTAssertEqual(query["limit_after"], query["collapsedThreads"] == "true" ? String(MattermostClient.pageSize) : "100")
            json = page([post("p2", time: 2), post("p3", time: 3), post("p4", time: 4)], next: "p5")
        case "/api/v4/channels/channel/posts":
            if query["per_page"] == "1" {
                XCTAssertEqual(query["collapsedThreads"], "true")
                json = page([post("p5", time: 5)])
            } else {
                XCTAssertEqual(query["after"], "p4")
                json = page([post("p4", time: 4), post("p5", time: 5)])
            }
        case "/api/v4/posts/root/thread":
            XCTAssertEqual(query["direction"], "down")
            if let anchor = query["fromPost"] {
                XCTAssertEqual(anchor, "reply100")
                XCTAssertEqual(query["fromCreateAt"], "100000")
                json = page((100...102).map { post("reply" + String($0), time: $0, root: "root") })
            } else {
                json = page([post("root", time: 1)] + (2...100).map { post("reply" + String($0), time: $0, root: "root") })
            }
        case "/api/v4/users/user/teams/team/threads/root/set_unread/p4": XCTAssertEqual(request.httpMethod, "POST")
        case "/api/v4/users/user/teams/team/threads/root/read/4000": XCTAssertEqual(request.httpMethod, "PUT")
        case "/api/v4/channels/channel/members/user/notify_props":
            XCTAssertEqual(request.httpMethod, "PUT")
            let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream!
            stream.open()
            defer { stream.close() }
            let changes = try? JSONSerialization.jsonObject(with: stream) as? [String: String]
            XCTAssertEqual(changes, ["desktop": "none"])
        default: XCTFail("Unexpected request: " + url.path)
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
        client?.urlProtocolDidFinishLoading(self)
    }
    private var followedRecord: [String: Any] {
        ["id": "followed", "post": post("followed", time: 1), "last_viewed_at": 1000, "last_reply_at": 2000, "unread_replies": 1]
    }
    private func post(_ id: String, time: Int, root: String = "") -> [String: Any] {
        ["id": id, "channel_id": "channel", "user_id": "other", "create_at": time * 1000, "root_id": root, "message": id]
    }
    private func page(_ posts: [[String: Any]], next: String = "") -> [String: Any] {
        let ids = posts.map { $0["id"] as! String }
        return ["order": Array(ids.reversed()), "posts": Dictionary(uniqueKeysWithValues: zip(ids, posts)), "next_post_id": next]
    }
    private func activityPage(_ numbers: ClosedRange<Int>) -> [String: Any] {
        page(numbers.map { post("p\($0)", time: $0, root: [4, 106].contains($0) ? "old-thread" : "") })
    }
}
