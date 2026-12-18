import Foundation
import os
import XCTest
@testable import MFlow
@testable import MFlowCore

enum PresentationFixture {
    static func decode<T: Decodable>(_ value: Any) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    }
    static let base = 1_797_000_000_000
    static var profiles: [String: [String: Any]] {
        ["sam": person("sam", "Sam Martin"), "lina": person("lina", "Lina Rossi"),
         "alex": person("alex", "Alex Chen"), "reader": person("reader", "Reader")]
    }
    static func person(_ id: String, _ name: String) -> [String: Any] { ["id": id, "username": id, "nickname": name] }
    static func channel(_ id: String, _ name: String, type: String = "O") -> [String: Any] {
        ["id": id, "team_id": type == "D" ? "" : "physics", "name": id, "display_name": name, "type": type,
         "last_post_at": base, "total_msg_count": 64, "header": id == "tracking" ? "Detector alignment and tracking performance" : ""]
    }
    static func file(_ id: String, _ name: String) -> [String: Any] {
        let ext = (name as NSString).pathExtension
        return ["id": id, "name": name, "size": 4000, "mime_type": ext == "pdf" ? "application/pdf" : ext == "png" ? "image/png" : "text/csv", "extension": ext]
    }
    static func post(_ id: String, _ who: String, _ text: String, _ minute: Int, in room: String = "tracking",
                     root: String = "", files: [[String: Any]] = [], replies: Int = 0) -> [String: Any] {
        ["id": id, "channel_id": room, "user_id": who, "message": text, "create_at": base + minute * 60_000,
         "root_id": root, "reply_count": replies, "file_ids": files.compactMap { $0["id"] },
         "metadata": ["files": files, "reactions": id == "handbook" ? [["user_id": "sam", "emoji_name": "+1"]] : []]]
    }
    static func followed(_ id: String, in channel: String) -> [String: Any] {
        ["id": id, "post": post(id, "alex", id, 1, in: channel), "last_viewed_at": base, "last_reply_at": base, "unread_replies": 0]
    }
    static var history: [[String: Any]] {
        [post("check", "lina", "The overnight alignment jobs have finished. Do we have the latest validation?", 0),
         post("handbook", "alex", "The barrel residuals look consistent across runs. Here is the comparison after the alignment update.", 6,
              files: [file("plot", "track-residual.pdf")], replies: 2),
         post("ready", "sam", "Great. I’ll include this plot in the performance summary.", 8),
         post("deck", "lina", "Updated slides for Friday’s tracking meeting.", 10, files: [file("slides", "tracking-review.pdf")])]
    }
    static var replies: [[String: Any]] {
        [post("replyone", "lina", "Does the blue curve include the latest constants?", 11, root: "handbook"),
         post("replytwo", "alex", "Yes, both fits use the constants from the same overnight run.", 15, root: "handbook")]
    }
    static func page(_ array: [[String: Any]]) -> [String: Any] {
        ["order": array.compactMap { $0["id"] }, "posts": Dictionary(uniqueKeysWithValues: array.map { ($0["id"] as! String, $0) })]
    }
    static func snapshot(directName: String = "direct") throws -> WorkspaceSnapshot {
        let people: [MMUser] = try decode(["sam", "lina", "alex"].map { profiles[$0]! })
        let users = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        var directChannel = channel("direct", "Lina Rossi", type: "D")
        directChannel["name"] = directName
        let channels: [MMChannel] = try decode([channel("tracking", "tracking-performance"), channel("alignment", "alignment"),
                                                directChannel, channel("dm", "Alex Chen", type: "D"),
                                                channel("software", "software-support"), channel("general", "general")])
        let thread: [MMPost] = try decode(replies)
        let history: [MMPost] = try decode(Self.history)
        let direct: [MMPost] = try decode([post("directone", "lina", "Are you joining the tracking review this afternoon?", 2, in: "direct"),
                                            post("directtwo", "lina", "I added the alignment update to the agenda.", 3, in: "direct")])
        let alignment: [MMPost] = try decode([
            post("maps", "alex", "Barrel occupancy and beam-spot stability during the fill.", 7, in: "alignment",
                 files: [file("occupancy", "barrel-occupancy.png"), file("beam", "beam-spot.pdf"), file("residuals", "alignment-runs.csv")]),
            post("shift", "lina", "The alignment working group review is ready.", 5, in: "alignment",
                 files: [file("review", "alignment-review.pdf")])
        ])
        var inbox = InboxSnapshot()
        inbox.userID = "sam"; inbox.authors = users
        inbox.items = [InboxItem(channel: channels[2], kind: .direct, posts: direct, root: nil, omittedCount: 0),
                       InboxItem(channel: channels[0], kind: .following, posts: [history[1]], root: nil, omittedCount: 0),
                       InboxItem(channel: channels[0], kind: .thread, posts: thread, root: history[1], omittedCount: 0)]
        inbox.skim = [channels[1], channels[4]]
        for channel in channels {
            let followed = channel.id == "tracking" || channel.id == "alignment"
            let membership: MMMembership = try decode(["channel_id": channel.id, "last_viewed_at": base + 300_000, "msg_count": 62,
                                                       "mention_count": 0, "notify_props": ["desktop": followed ? "all" : "mention"]])
            inbox.memberships[channel.id] = membership
        }
        return WorkspaceSnapshot(user: people[0], channels: channels, users: users,
                                 history: ["tracking": history, "direct": direct, "alignment": alignment], inbox: inbox)
    }
}

final class PresentationProtocol: URLProtocol {
    static let handbookDetailRequests = OSAllocatedUnfairLock(initialState: 0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.host == "workspace.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let payload: Any
        var status = 200
        switch url.path {
        case "/api/v4/emoji":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertTrue(query.contains(URLQueryItem(name: "per_page", value: "200")))
            if query.contains(URLQueryItem(name: "page", value: "0")) {
                payload = (0..<200).map { ["id": "e\($0)", "name": "emoji-\($0)"] }
            } else {
                XCTAssertTrue(query.contains(URLQueryItem(name: "page", value: "1")))
                payload = [["id": "custom", "name": "git-pull-request-open"], ["id": "parrot", "name": "party-parrot"]]
            }
        case "/api/v4/emoji/parrot/image":
            // Two GIF frames, red for 50 ms and blue for 150 ms, looping indefinitely.
            let gif = Data(base64Encoded: "R0lGODlhBAAEAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQABQAAACwAAAAABAAEAAAICQABCBxIsCCAgAAh+QQBDwABACwAAAAABAAEAIEAAP8AAAAAAAAAAAAICQABCBxIsCCAgAA7")!
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/gif"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: gif)
            client?.urlProtocolDidFinishLoading(self)
            return
        case "/api/v4/users/status/ids":
            payload = [["user_id": "lina", "status": "online"]]
        case "/api/v4/emoji/custom/image":
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "image/*")
            let pixel = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")!
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: pixel)
            client?.urlProtocolDidFinishLoading(self)
            return
        // A window can open or scroll under a stationary pointer, triggering a profile card.
        case "/api/v4/users/ids":
            XCTAssertEqual(request.httpMethod, "POST")
            guard let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            stream.open()
            defer { stream.close() }
            guard let ids = try? JSONSerialization.jsonObject(with: stream) as? [String] else {
                XCTFail("Expected an array of user IDs")
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse)); return
            }
            let profiles = PresentationFixture.profiles
            XCTAssertTrue(Set(ids).isSubset(of: profiles.keys), "Unexpected profile request for \(ids)")
            payload = ids.compactMap { profiles[$0] }
        case let path where PresentationFixture.profiles.keys.contains(where: { path == "/api/v4/users/\($0)/image" }):
            XCTAssertEqual(request.httpMethod, "GET")
            status = 404
            payload = ["message": "No profile image"]
        case "/api/v4/users/sam/teams/physics/threads/handbook":
            Self.handbookDetailRequests.withLock { $0 += 1 }
            payload = PresentationFixture.followed("handbook", in: "tracking").merging(["reply_count": 2]) { _, new in new }
        case "/api/v4/users/sam/teams/physics/threads/directroot":
            payload = PresentationFixture.followed("directroot", in: "direct")
        case "/api/v4/users/sam/teams/physics/threads/supportroot",
             "/api/v4/users/sam/teams/physics/threads/releasecheck",
             "/api/v4/users/sam/teams/physics/threads/longroot":
            status = 404
            payload = ["message": "Thread not followed"]
        case "/api/v4/users/sam/teams/physics/threads":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertFalse(query.contains(URLQueryItem(name: "excludeDirect", value: "true")))
            XCTAssertTrue(query.contains(URLQueryItem(name: "unread", value: "false")))
            payload = ["threads": [PresentationFixture.followed("handbook", in: "tracking"),
                                   PresentationFixture.followed("directroot", in: "direct")]]
        case "/api/v4/users/sam/teams/adown/threads":
            status = 503
            payload = ["message": "Temporary failure"]
        case "/api/v4/posts/handbook/thread":
            payload = PresentationFixture.page([PresentationFixture.history[1]] + PresentationFixture.replies)
        case "/api/v4/posts/ready/patch":
            guard let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            stream.open()
            defer { stream.close() }
            let fields = try? JSONSerialization.jsonObject(with: stream) as? [String: String]
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(fields?["message"], "Corrected message")
            payload = PresentationFixture.post("ready", "sam", fields?["message"] ?? "", 8)
        case "/api/v4/posts" where request.httpMethod == "POST":
            guard let stream = request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            stream.open()
            defer { stream.close() }
            guard let fields = try? JSONSerialization.jsonObject(with: stream) as? [String: Any],
                  let channel = fields["channel_id"] as? String, let text = fields["message"] as? String else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse)); return
            }
            let root = fields["root_id"] as? String ?? ""
            payload = PresentationFixture.post(root.isEmpty ? "postedchannel" : "postedreply", "sam", text, 5, in: channel, root: root)
        case "/api/v4/posts/longroot":
            payload = PresentationFixture.post("longroot", "lina", "Thread root", -80, in: "software")
        case "/api/v4/posts/longroot/thread":
            let root = PresentationFixture.post("longroot", "lina", "Thread root", -80, in: "software")
            let replies = (0..<64).map { i in
                PresentationFixture.post("early-\(i)", "alex", "Earlier reply \(i)", i - 70, in: "software", root: "longroot")
            }
            payload = PresentationFixture.page([root] + replies)
        case "/api/v4/posts/supportroot/thread", "/api/v4/posts/releasecheck/thread":
            let root = url.deletingLastPathComponent().lastPathComponent
            payload = PresentationFixture.page([PresentationFixture.post(root, "sam", root, 1, in: "software")])
        case "/api/v4/channels/software/posts":
            if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(.init(name: "collapsedThreads", value: "false")) == true {
                payload = PresentationFixture.page([2, 3].map { i in
                    PresentationFixture.post("early-\(i)", "alex", "Earlier reply \(i)", i - 70, in: "software", root: "longroot")
                })
            } else {
                payload = PresentationFixture.page([PresentationFixture.post("supportroot", "sam", "Software support", 1, in: "software")])
            }
        case "/api/v4/channels/direct/pinned":
            payload = PresentationFixture.page([PresentationFixture.post("testpin", "alex", "Pinned for the layout test", 1, in: "direct")])
        case "/api/v4/channels/dm/pinned":
            payload = PresentationFixture.page([])
        case "/api/v4/channels/direct/posts":
            payload = PresentationFixture.page([PresentationFixture.post("privatehello", "lina", "Hello", 2, in: "direct")])
        case "/api/v4/channels/dm/posts":
            payload = PresentationFixture.page([PresentationFixture.post("dmhello", "alex", "Hello", 1, in: "dm")])
        case "/api/v4/channels/software/stats", "/api/v4/channels/general/stats": payload = ["member_count": 4]
        case "/api/v4/files/search": payload = ["order": [], "file_infos": [:]] as [String: Any]
        case "/api/v4/channels/tracking/stats": payload = ["member_count": 86]
        case "/api/v4/users/sam/preferences": payload = []
        case "/api/v4/users/sam/posts/flagged":
            payload = PresentationFixture.page([
                PresentationFixture.post("dmhello", "alex", "The new plots are ready for Friday’s review.", 18, in: "dm"),
                PresentationFixture.replies[1], PresentationFixture.history[1],
                PresentationFixture.post("report", "lina", "", -15000, in: "alignment", files: [PresentationFixture.file("review", "alignment-review.pdf")])
            ])
        case "/api/v4/users/reader/preferences":
            let ids = (0..<MattermostClient.pageSize).map { "save\($0)" } + ["directone"]
            payload = ids.map { ["name": $0, "category": "flagged_post", "value": "true"] }
        case "/api/v4/users/reader/posts/flagged":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(Set(query.map(\.name)), ["page", "per_page"])
            XCTAssertTrue(query.contains(.init(name: "per_page", value: String(MattermostClient.pageSize))))
            let first = PresentationFixture.post("save0", "alex", "Saved channel message", 2)
            if query.contains(.init(name: "page", value: "0")) {
                // A short page can precede older saves when channel permissions change.
                payload = PresentationFixture.page([first])
            } else {
                XCTAssertTrue(query.contains(.init(name: "page", value: "1")))
                payload = PresentationFixture.page([first, PresentationFixture.post("directone", "lina", "Saved DM", 1, in: "direct")])
            }
        case "/api/v4/posts/directone":
            payload = PresentationFixture.post("directone", "lina", "Saved DM", 1, in: "direct")
        case let path where path.hasPrefix("/api/v4/files/") && path.hasSuffix("/thumbnail"):
            status = 404
            payload = ["message": "No server thumbnail"]
        case "/api/v4/files/plot":
            // The Inbox feed shows every card's attachments, so it may ask for this file on any screen.
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        default:
            XCTFail("Unexpected presentation request \(request.httpMethod ?? "") \(url.path)")
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        do {
            let bytes = try JSONSerialization.data(withJSONObject: payload)
            let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}
