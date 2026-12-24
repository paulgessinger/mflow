import Foundation

public struct MMLiveEvent: Decodable, Sendable {
    public let event: String?
    private let data: Payload?
    private let broadcast: Audience?
    public var channelID: String? { broadcast?.channelID?.isEmpty == false ? broadcast?.channelID : data?.channelID }
    public var updatedUser: MMUser? { data?.user?.profile }
    public var presence: MMPresence? { data?.status.flatMap(MMPresence.init(rawValue:)) }
    public var userID: String? { data?.userID }
    public var unfollowedThreadID: String? {
        event == "thread_follow_changed" && data?.state == .bool(false) ? data?.threadID : nil
    }
    /// The server sends the changed categories as a JSON string, including
    /// the complete Favorites category when a channel moves into or out of it.
    public struct CategoryUpdate: Decodable, Sendable {
        public let teamID: String
        public let userID: String
        public let type: String
        public let channelIDs: [String]?
        enum CodingKeys: String, CodingKey {
            case teamID = "team_id", userID = "user_id", type, channelIDs = "channel_ids"
        }
    }
    public var updatedCategories: [CategoryUpdate]? {
        guard let text = data?.updatedCategories else { return nil }
        return try? JSONDecoder().decode([CategoryUpdate].self, from: Data(text.utf8))
    }
    public var post: MMPost? {
        guard let text = data?.post else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(MMPost.self, from: Data(text.utf8))
    }
    private struct Audience: Decodable {
        let channelID: String?
        enum CodingKeys: String, CodingKey { case channelID = "channel_id" }
    }
    private struct ProfileUpdate: Decodable {
        let profile: MMUser?
        init(from decoder: Decoder) throws { profile = try? MMUser(from: decoder) }
    }

    private struct Payload: Decodable {
        let user: ProfileUpdate?
        let channelID: String?
        let userID: String?
        let status: String?
        let post: String?
        let updatedCategories: String?
        let threadID: String?
        let state: MMJSONValue?
        enum CodingKeys: String, CodingKey {
            case channelID = "channel_id", userID = "user_id", threadID = "thread_id", user, status, post, updatedCategories, state
        }
    }
}

public actor MMLiveConnection {
    private let task: URLSessionWebSocketTask
    private var sequence = 0

    init(task: URLSessionWebSocketTask) { self.task = task }

    public func receive() async throws -> MMLiveEvent {
        while true {
            let packet = try await task.receive()
            let bytes: Data
            switch packet {
            case .string(let string): bytes = Data(string.utf8)
            case .data(let data): bytes = data
            @unknown default: continue
            }
            // Unknown server events and action acknowledgements do not interrupt delivery.
            if let event = try? JSONDecoder().decode(MMLiveEvent.self, from: bytes), event.event != nil { return event }
        }
    }

    public func typing(channelID: String, rootID: String?) async throws {
        struct Action: Encodable {
            let seq: Int
            let action = "user_typing"
            let data: [String: String]
        }
        sequence += 1
        var data = ["channel_id": channelID]
        if let rootID { data["parent_id"] = rootID }
        let bytes = try JSONEncoder().encode(Action(seq: sequence, data: data))
        try await task.send(.string(String(decoding: bytes, as: UTF8.self)))
    }

    public nonisolated func close() { task.cancel(with: .goingAway, reason: nil) }
}

extension MattermostClient {
    public func openLiveConnection() throws -> MMLiveConnection {
        var request = try authenticatedRequest(["websocket"])
        guard let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https" else { throw MattermostError.invalidServer }
        parts.scheme = "wss"
        guard let socketURL = parts.url else { throw MattermostError.invalidServer }
        request.url = socketURL
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 4 * 1024 * 1024
        task.resume()
        return MMLiveConnection(task: task)
    }
}

public enum MMPresence: String, Decodable, Sendable {
    case online, away, dnd, offline
}

extension MattermostClient {
    public func setPresence(_ status: MMPresence, userID: String) async throws -> MMPresence {
        struct Response: Decodable { let status: MMPresence }
        let body = try JSONEncoder().encode(["user_id": userID, "status": status.rawValue])
        let data = try await request(["users", userID, "status"], method: "PUT", body: body)
        return try decode(Response.self, from: data).status
    }

    public func setCustomStatus(_ status: MMCustomStatus?, userID: String) async throws {
        let path = ["users", userID, "status", "custom"]
        if let status {
            _ = try await request(path, method: "PUT", body: JSONEncoder().encode(status))
        } else {
            _ = try await request(path, method: "DELETE")
        }
    }

    public func statuses(for ids: [String]) async throws -> [String: MMPresence] {
        struct Status: Decodable {
            let user_id: String
            let status: String
        }
        var result: [String: MMPresence] = [:]
        for start in stride(from: 0, to: ids.count, by: 100) {
            let batch = ids[start..<min(start + 100, ids.count)]
            let data = try await request(["users", "status", "ids"], method: "POST", body: JSONEncoder().encode(Array(batch)))
            for row in try decode([Status].self, from: data) {
                result[row.user_id] = MMPresence(rawValue: row.status)
            }
        }
        return result
    }
}
