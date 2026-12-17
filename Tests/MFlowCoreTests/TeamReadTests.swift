import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(os)
import os
#endif
import XCTest
@testable import MFlowCore

final class TeamReadTests: XCTestCase {
    private func makeClient(host: String) throws -> MattermostClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TeamReadTransport.self]
        return try MattermostClient(server: URL(string: "https://" + host)!, token: "fixture", configuration: config)
    }

    func testReadsAllUnreadTeamChannelsAndThreadsThroughTheirFetchedBoundaries() async throws {
        let host = "scope.invalid"
        defer { TeamReadTransport.sessions.withLock { $0[host] = nil } }
        let client = try makeClient(host: host)
        let plan = try await client.prepareTeamRead("team", userID: "reader")
        XCTAssertEqual(plan.channelCount, 5)
        XCTAssertEqual(plan.threadCount, 2)
        XCTAssertNil(TeamReadTransport.sessions.withLock { $0[host] }, "Previewing must not mark anything read")
        try await client.markTeamRead(plan, collapsed: true)

        let state = TeamReadTransport.sessions.withLock { $0[host] }
        XCTAssertEqual(state?.channelViews.sorted(), ["mention", "muted", "quiet", "rootmention", "skim"])
        XCTAssertEqual(state?.threadReads.sorted(), ["alpha/read/1700000000123", "beta/read/1700000000456"])
    }

    func testSectionReadIsLimitedToSelectedChannelsAndTheirThreads() async throws {
        let host = "section.invalid"
        defer { TeamReadTransport.sessions.withLock { $0[host] = nil } }
        let client = try makeClient(host: host)
        let plan = try await client.prepareTeamRead("team", userID: "reader", channelIDs: ["quiet", "direct", "foreign"])
        XCTAssertEqual(plan.channelCount, 1)
        XCTAssertEqual(plan.threadCount, 1)
        try await client.markTeamRead(plan, collapsed: false)
        let state = TeamReadTransport.sessions.withLock { $0[host] }
        XCTAssertEqual(state?.channelViews, ["quiet"])
        XCTAssertEqual(state?.threadReads, ["beta/read/1700000000456"])
    }

    func testRetryAfterPartialFailureReadsOnlyRemainingWork() async throws {
        let host = "retry.invalid"
        TeamReadTransport.sessions.withLock { $0[host] = .init(failOnceOnBeta: true) }
        defer { TeamReadTransport.sessions.withLock { $0[host] = nil } }
        let client = try makeClient(host: host)
        do {
            let plan = try await client.prepareTeamRead("team", userID: "reader")
            try await client.markTeamRead(plan, collapsed: false)
            XCTFail("The failed thread read should reach the caller.")
        } catch let error as MattermostError {
            guard case .http(status: 503, _) = error else { return XCTFail("Unexpected error \(error)") }
        }
        let partial = TeamReadTransport.sessions.withLock { $0[host] }
        XCTAssertEqual(partial?.channelViews.count, 5)
        XCTAssertEqual(partial?.completedThreads, ["alpha"])

        let remaining = try await client.prepareTeamRead("team", userID: "reader")
        XCTAssertEqual(remaining.channelCount, 0)
        XCTAssertEqual(remaining.threadCount, 1)
        try await client.markTeamRead(remaining, collapsed: false)
        let finished = TeamReadTransport.sessions.withLock { $0[host] }
        XCTAssertEqual(finished?.channelViews, partial?.channelViews)
        XCTAssertEqual(finished?.threadReads, ["alpha/read/1700000000123", "beta/read/1700000000456", "beta/read/1700000000456"])
        XCTAssertEqual(finished?.completedThreads, ["alpha", "beta"])
    }
}

#if !canImport(os)
/// The lock operations these tests need where Apple's os module is unavailable.
private final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    init(initialState: State) { state = initialState }

    func withLock<Result>(_ body: (inout State) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
}
#endif

private final class TeamReadTransport: URLProtocol {
    struct State {
        var channelViews: [String] = []
        var threadReads: [String] = []
        var completedThreads: Set<String> = []
        var failOnceOnBeta = false
    }
    static let sessions = OSAllocatedUnfairLock(initialState: [String: State]())

    private struct Channel {
        let id: String
        var team = "team"
        var type = "O"
        var level = FollowLevel.mentions
        var unread = 0
        var unreadRoots = 0
        var mentions = 0
        var rootMentions = 0

        var json: [String: Any] {
            ["id": id, "team_id": team, "type": type, "name": id, "display_name": id,
             "last_post_at": 3000, "total_msg_count": 10, "total_msg_count_root": 5]
        }
        func membership(viewed: Bool) -> [String: Any] {
            ["channel_id": id, "msg_count": viewed ? 10 : 10 - unread,
             "msg_count_root": viewed ? 5 : 5 - unreadRoots, "mention_count": viewed ? 0 : mentions,
             "mention_count_root": viewed ? 0 : rootMentions, "last_viewed_at": viewed ? 3000 : 2000,
             "notify_props": level.applying(to: [:])]
        }
    }
    private static let channels = [
        Channel(id: "quiet", level: .quiet, unread: 1), Channel(id: "muted", type: "P", level: .muted, unreadRoots: 1),
        Channel(id: "skim", unread: 2), Channel(id: "mention", mentions: 1), Channel(id: "rootmention", rootMentions: 1),
        Channel(id: "caughtup"), Channel(id: "direct", type: "D", unread: 1), Channel(id: "group", type: "G", unread: 1),
        Channel(id: "foreign", team: "elsewhere", unread: 1)
    ]
    private func thread(_ root: String, in channel: String, lastReplyAt: Int64) -> [String: Any] {
        let post: [String: Any] = ["id": root, "channel_id": channel, "user_id": "peer", "create_at": 1000, "message": root]
        return ["id": root, "post": post, "last_viewed_at": 2000, "last_reply_at": lastReplyAt, "unread_replies": 2]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            let host = try XCTUnwrap(url.host)
            let team = "/api/v4/users/reader/teams/team/"
            var status = 200
            let json: Any
            switch (request.httpMethod, url.path) {
            case ("GET", team + "channels"):
                json = Self.channels.map(\.json)
            case ("GET", team + "channels/members"):
                let seen = Self.sessions.withLock { $0[host]?.channelViews ?? [] }
                json = Self.channels.map { $0.membership(viewed: seen.contains($0.id)) }
            case ("GET", team + "threads"):
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertTrue(query?.contains(.init(name: "unread", value: "true")) == true)
                let completed = Self.sessions.withLock { $0[host]?.completedThreads ?? [] }
                let threads = [thread("alpha", in: "caughtup", lastReplyAt: 1_700_000_000_123),
                               thread("beta", in: "quiet", lastReplyAt: 1_700_000_000_456),
                               thread("dmroot", in: "direct", lastReplyAt: 3000),
                               thread("otherroot", in: "foreign", lastReplyAt: 4000)]
                json = ["threads": threads.filter { !completed.contains($0["id"] as! String) }]
            case ("POST", "/api/v4/channels/members/reader/view"):
                let fields = try viewPayload()
                let channel = try XCTUnwrap(fields["channel_id"] as? String)
                XCTAssertEqual(fields["collapsed_threads_supported"] as? Bool, host == "scope.invalid")
                Self.sessions.withLock { $0[host, default: State()].channelViews.append(channel) }
                json = ["last_viewed_at_times": [channel: 3000]]
            case ("PUT", let path) where path.hasPrefix(team + "threads/"):
                let read = String(path.dropFirst((team + "threads/").count))
                let root = String(try XCTUnwrap(read.split(separator: "/").first))
                let failed = Self.sessions.withLock { states in
                    states[host, default: State()].threadReads.append(read)
                    if root == "beta", states[host]?.failOnceOnBeta == true {
                        states[host]?.failOnceOnBeta = false
                        return true
                    }
                    states[host]?.completedThreads.insert(root)
                    return false
                }
                status = failed ? 503 : 200
                json = failed ? ["message": "Retry later"] : ["status": "OK"]
            default:
                XCTFail("Unexpected request \(request.httpMethod ?? "") \(url.path)")
                throw URLError(.badURL)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: json))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    private func viewPayload() throws -> [String: Any] {
        if let data = request.httpBody {
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: stream) as? [String: Any])
    }
}
