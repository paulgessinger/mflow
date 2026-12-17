import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if os(Linux)
// Foundation on Linux writes every byte twice when an awaited download also has a download delegate.
// Without one, `byteLimit` only applies once the download is complete.
typealias DownloadDelegate = URLSessionTaskDelegate
#else
typealias DownloadDelegate = URLSessionDownloadDelegate
#endif

// Authenticated API endpoints return JSON directly. An HTTP redirect (including
// a redirect to an identity provider) must never forward this session's token.
final class RefuseRedirects: NSObject, DownloadDelegate {
    let onTaskCreated: (@Sendable (URLSessionTask) -> Void)?

    let byteLimit: Int?

    init(onTaskCreated: (@Sendable (URLSessionTask) -> Void)? = nil, byteLimit: Int? = nil) {
        self.byteLimit = byteLimit
        self.onTaskCreated = onTaskCreated
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if let byteLimit, max(totalBytesWritten, totalBytesExpectedToWrite) > byteLimit { downloadTask.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        onTaskCreated?(task)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public final class MattermostClient: Sendable {
    public static let pageSize = 60

    public let server: URL
    private let api: URL
    private let token: String
    let session: URLSession

    public convenience init(server: URL, token: String) throws {
        try self.init(server: server, token: token, configuration: .ephemeral)
    }

    init(server: URL, token: String, configuration: URLSessionConfiguration) throws {
        guard server.scheme?.lowercased() == "https", server.host?.isEmpty == false,
              server.user == nil, server.password == nil, server.query == nil, server.fragment == nil
        else { throw MattermostError.invalidServer }
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw MattermostError.invalidToken }

        self.server = server
        self.api = server.appending(path: "api/v4", directoryHint: .isDirectory)
        self.token = token
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 25
        self.session = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func isImageProxy(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil &&
        url.host?.lowercased() == server.host?.lowercased() && (url.port ?? 443) == (server.port ?? 443) &&
        url.path(percentEncoded: true) == api.appending(component: "image").path(percentEncoded: true)
    }

    /// Rebuild the endpoint from the configured server so message text can never select the token's destination.
    public func proxiedImage(for media: URL, byteLimit: Int) async throws -> Data {
        var request = try authenticatedRequest(["image"], query: [URLQueryItem(name: "url", value: media.absoluteString)])
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let (file, response) = try await session.download(for: request, delegate: RefuseRedirects(byteLimit: byteLimit))
        defer { try? FileManager.default.removeItem(at: file) }
        try validate(response)
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= byteLimit
        else { throw URLError(.dataLengthExceedsMaximum) }
        return try Data(contentsOf: file)
    }

    public func currentUser() async throws -> MMUser {
        try await get(["users", "me"])
    }

    public func channels(for userID: String, username: String? = nil) async throws -> [MMChannel] {
        try await channelsWithPartners(for: userID, username: username).channels
    }

    public func channelsWithPartners(for userID: String, username: String?) async throws -> (channels: [MMChannel], partners: [String: MMUser]) {
        let channels: [MMChannel] = try await get(["users", userID, "channels"])
        let partnerIDs = channels.compactMap { $0.directPartnerID(for: userID) }
        let groupIDs = channels.filter { $0.type == "G" }.map(\.id)
        async let fetchPartners = optionalNames { try await self.users(ids: partnerIDs) }
        async let fetchGroups = optionalNames {
            guard !groupIDs.isEmpty else { return [String: [MMUser]]() }
            let data = try await self.request(["users", "group_channels"], method: "POST",
                                              body: JSONEncoder().encode(groupIDs))
            return try self.decode([String: [MMUser]].self, from: data)
        }
        async let fetchTeams = optionalNames {
            guard channels.contains(where: { !$0.teamID.isEmpty }) else { return [String: Team]() }
            return try await self.teams(for: userID)
        }
        let (partners, groups, teams) = try await (fetchPartners, fetchGroups, fetchTeams)
        let groupTitles = try await groupDisplayNames(
            channels: channels, groups: groups, partners: partners, userID: userID, username: username
        )
        let named = channels.map { channel in
            var channel = channel
            let team = teams[channel.teamID]
            channel.teamDisplayName = team?.displayName
            channel.teamSlug = team?.name
            if let partnerID = channel.directPartnerID(for: userID) {
                channel.displayName = partners[partnerID]?.displayName ?? "Member \(partnerID.prefix(8))"
            } else if let title = groupTitles[channel.id] {
                channel.displayName = title
            } else if channel.displayName.isEmpty {
                channel.displayName = channel.name
            }
            return channel
        }.sorted {
            if $0.lastPostAt != $1.lastPostAt { return $0.lastPostAt > $1.lastPostAt }
            return $0.id < $1.id
        }
        return (named, partners)
    }

    private func groupDisplayNames(
        channels: [MMChannel], groups: [String: [MMUser]], partners: [String: MMUser],
        userID: String, username: String?
    ) async throws -> [String: String] {
        var profiles = [String: MMUser]()
        func remember(_ user: MMUser) {
            if let known = profiles[user.username], user.fullName == nil,
               known.fullName != nil || known.displayName != known.username { return }
            profiles[user.username] = user
        }
        for user in partners.values { remember(user) }
        for members in groups.values {
            for user in members { remember(user) }
        }

        func isCurrentUser(_ handle: String) -> Bool {
            if let profile = profiles[handle] { return profile.id == userID }
            return username?.caseInsensitiveCompare(handle) == .orderedSame
        }

        var usernames = [String: [String]]()
        for channel in channels where channel.type == "G" {
            if let members = groups[channel.id], !members.isEmpty {
                usernames[channel.id] = members.map(\.username)
            } else {
                // Mattermost can omit a group from the bulk response and leave
                // only its comma-separated usernames in display_name.
                let parts = channel.displayName.components(separatedBy: ",").map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                guard parts.count > 1, parts.allSatisfy({
                    !$0.isEmpty && !$0.contains(where: \.isWhitespace)
                }) else { continue }
                usernames[channel.id] = parts
            }
        }

        let missing = Set(usernames.values.joined()).filter {
            !isCurrentUser($0) && profiles[$0]?.fullName == nil
        }.sorted()
        for start in stride(from: 0, to: missing.count, by: 100) {
            let batch = Array(missing[start..<min(start + 100, missing.count)])
            let resolved = try await optionalNames {
                let users = try await self.users(usernames: batch)
                return Dictionary(users.map { ($0.username, $0) }, uniquingKeysWith: { first, _ in first })
            }
            for user in resolved.values { remember(user) }
        }
        return usernames.mapValues { members in
            let others = members.filter { !isCurrentUser($0) }
            guard !others.isEmpty else { return "Group message" }
            return others.map { profiles[$0]?.displayName ?? $0 }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }.joined(separator: ", ")
        }
    }

    private struct Team: Decodable, Sendable {
        let id: String
        let name: String?
        let displayName: String
        enum CodingKeys: String, CodingKey {
            case id, name, displayName = "display_name"
        }
    }

    /// A DM can be starred even in teams with no visible regular channels.
    public func favoriteTeamNames(userID: String) async throws -> [String: String] {
        try await teams(for: userID).mapValues(\.displayName)
    }

    private func teams(for userID: String) async throws -> [String: Team] {
        let teams: [Team] = try await get(["users", userID, "teams"])
        return Dictionary(teams.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    // A directory outage should not prevent opening a channel whose membership
    // was already established. A session-expired response still requires sign-in.
    private func optionalNames<T: Sendable>(
        _ lookup: @Sendable () async throws -> [String: T]
    ) async throws -> [String: T] {
        do {
            return try await lookup()
        } catch {
            try Task.checkCancellation()
            if (error as? MattermostError)?.isUnauthorized == true { throw error }
            return [:]
        }
    }

    public func users(ids: [String]) async throws -> [String: MMUser] {
        let ids = Set(ids.filter { !$0.isEmpty }).sorted()
        var result = [String: MMUser]()
        for start in stride(from: 0, to: ids.count, by: 100) {
            let batch = Array(ids[start..<min(start + 100, ids.count)])
            let data = try await request(["users", "ids"], method: "POST", body: JSONEncoder().encode(batch))
            for user in try decode([MMUser].self, from: data) {
                result[user.id] = user
            }
        }
        return result
    }

    public func postPage(in channelID: String, before postID: String? = nil) async throws -> MMPostPage {
        struct Page: Decodable {
            let order: [String]
            let posts: [String: MMPost]
            let previousID: String?
            enum CodingKeys: String, CodingKey {
                case order, posts, previousID = "prev_post_id"
            }
        }

        var query = [
            URLQueryItem(name: "per_page", value: String(Self.pageSize)),
            URLQueryItem(name: "skipFetchThreads", value: "true")
        ]
        if let postID { query.append(URLQueryItem(name: "before", value: postID)) }
        let page: Page = try await get(["channels", channelID, "posts"], query: query)
        // The dictionary can also contain thread context that is outside this page.
        let posts = page.order.compactMap { page.posts[$0] }.filter {
            $0.channelID == channelID && ($0.deletedAt?.timeIntervalSince1970 ?? 0) == 0
        }.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        }
        let hasOlder = page.previousID.map { !$0.isEmpty } ?? (page.order.count >= Self.pageSize)
        return MMPostPage(posts: posts, hasOlder: hasOlder)
    }

    public func send(_ message: String, in channelID: String, pendingPostID: String? = nil,
                     rootID: String? = nil, fileIDs: [String] = []) async throws -> MMPost {
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !fileIDs.isEmpty else {
            throw MattermostError.emptyMessage
        }
        struct Payload: Encodable {
            let channel_id: String
            let message: String
            let pending_post_id: String
            let root_id: String?
            let file_ids: [String]?
        }
        let fields = Payload(channel_id: channelID, message: message,
                             pending_post_id: pendingPostID ?? UUID().uuidString, root_id: rootID,
                             file_ids: fileIDs.isEmpty ? nil : fileIDs)
        let data = try await request(["posts"], method: "POST", body: JSONEncoder().encode(fields))
        var post = try decode(MMPost.self, from: data)
        // Some servers omit the client ID. Keep it for the outbox-to-transcript handoff.
        if post.pendingPostID?.isEmpty != false { post.pendingPostID = fields.pending_post_id }
        return post
    }

    public func logout() async throws {
        _ = try await request(["users", "logout"], method: "POST")
    }

    func get<T: Decodable>(_ path: [String], query: [URLQueryItem] = []) async throws -> T {
        let data = try await request(path, query: query)
        return try decode(T.self, from: data)
    }

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw MattermostError.invalidResponse
        }
    }

    func authenticatedRequest(_ path: [String], query: [URLQueryItem] = [],
                              method: String = "GET") throws -> URLRequest {
        var url = api
        for (index, part) in path.enumerated() {
            let alphanumeric = !part.isEmpty && part.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            }
            let isRoute = (index == path.count - 1 && (
                (part == "notify_props" && path.contains("members")) ||
                (part == "set_unread" && path.contains("posts")) ||
                (part == "channel_members" && path.first == "users")
            )) || (part == "group_channels" && path == ["users", "group_channels"])
                || (part == "set_unread" && index == 6 && path.count == 8 && path[4] == "threads")
            let isReaction = index == 5 && path.count == 6 && path[0] == "users"
                && path[2] == "posts" && path[4] == "reactions" && !part.isEmpty
                && part.utf8.allSatisfy { byte in
                    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                    || [43, 45, 95].contains(byte)
                }
            guard alphanumeric || isRoute || isReaction else { throw MattermostError.invalidIdentifier }
            url.append(component: part, directoryHint: .notDirectory)
        }
        if !query.isEmpty {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw MattermostError.invalidServer }
            components.queryItems = query
            // Go's query parser decodes literal plus signs as spaces (e.g. a filename "Z+jets.pdf").
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let encoded = components.url else { throw MattermostError.invalidServer }
            url = encoded
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    func validate(_ response: URLResponse, data: Data? = nil) throws {
        guard let http = response as? HTTPURLResponse else { throw MattermostError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            struct ErrorResponse: Decodable { let message: String }
            let error = data.flatMap { try? JSONDecoder().decode(ErrorResponse.self, from: $0) }
            throw MattermostError.http(status: http.statusCode, message: error?.message)
        }
    }

    func request(_ path: [String], query: [URLQueryItem] = [], method: String = "GET", body: Data? = nil) async throws -> Data {
        var request = try authenticatedRequest(path, query: query, method: method)
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        try validate(response, data: data)
        return data
    }
}
