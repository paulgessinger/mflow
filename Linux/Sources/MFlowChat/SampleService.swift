import Foundation
import MFlowCore

/// An invented workspace for trying the interface and running tests without a server.
package actor SampleService: ChatService {
    private var posts: [String: [[String: Any]]] = [:]
    private var unread: [String: Int] = ["general": 2, "lena": 1, "muted": 1, "seminars": 1]
    private var number = 0
    private let picture: URL?
    private let feed = SampleFeed()
    private var uploads: [MMFile] = []
    private var uploaded: [String: URL] = [:]
    package private(set) var uploadCount = 0
    private var starred: [String: Set<String>] = ["team": ["tracking"], "institute": ["marco"]]
    private var saved: Set<String> = ["slides"]
    /// When each followed thread was last read.
    private var followed: [String: Double] = [:]
    private var presence = MMPresence.online
    private var notifyProps: [String: [String: String]] = ["muted": ["mark_unread": "mention"]]
    package private(set) var viewed: [String] = []
    package var failsToSend = false
    package func setFailsToSend(_ value: Bool) { failsToSend = value }
    /// Messages outside of threads that only one of the server's two counters takes for unread.
    private var miscounted: [String: Int] = [:]
    package func miscount(_ count: Int, in channelID: String) { miscounted[channelID] = count }
    /// Pretends that the server does not keep what was read.
    private var ignoresViews = false
    package func setIgnoresViews(_ value: Bool) { ignoresViews = value }
    /// Marks messages as unread, as another app would.
    package func markUnread(_ count: Int, in channelID: String) throws {
        unread[channelID] = count
        feed.push(try decode(["event": "post_unread", "broadcast": ["channel_id": channelID]] as [String: Any]))
    }
    /// How many messages came since the start.
    private var arrived: [String: Int] = [:]

    private static let people = [("me", "alex", "Alex", "Meyer"), ("lena", "lena", "Lena", "Hoffmann"), ("marco", "marco", "Marco", "Rossi"),
                                 ("aiko", "aiko", "Aiko", "Tanaka"), ("tomas", "tomas", "Tomás", "Silva"),
                                 // Has never written anything, and is not in any channel.
                                 ("noor", "noor.haddad", "Noor", "Haddad"), ("paula", "paula.k", "Paula", "Krüger")]
    private static let teams = ["": ("", ""), "team": ("Experiment", "experiment"), "institute": ("Physics Institute", "institute")]
    private static let rooms: [(id: String, type: String, name: String, title: String, header: String)] = [
        ("tracking", "O", "tracking", "tracking-performance", "Weekly meeting Thursday 14:00"),
        ("general", "O", "general", "general-software", ""), ("plots", "P", "plots", "quality-plots", ""),
        ("muted", "O", "muted", "town-square", ""), ("seminars", "O", "seminars", "seminars", ""), ("lena", "D", "lena__me", "", ""), ("marco", "D", "marco__me", "", "")]

    package init(now: Date = .now, history: Int = 0, picture: URL? = nil) {
        self.picture = picture
        var made: [String: [[String: Any]]] = [:]
        var count = 0
        func add(_ channel: String, _ user: String, _ minutes: Double, _ text: String, _ more: [String: Any] = [:]) {
            count += 1
            var post: [String: Any] = ["id": "post\(count)", "channel_id": channel, "user_id": user, "message": text,
                                       "create_at": ((now.timeIntervalSince1970 - minutes * 60) * 1000).rounded()]
            post.merge(more) { _, new in new }
            made[channel, default: []].append(post)
        }
        for index in stride(from: history, to: 0, by: -1) {
            let user = ["marco", "aiko", "tomas"][index % 3]
            add("tracking", user, 3000 + Double(index) * 20, "Archived message \(index): " + String(repeating: "residuals look stable. ", count: index % 7 + 1))
        }
        add("tracking", "marco", 1500, "Nightly validation is **green** again after the material map fix. Fake rate is back under 1% everywhere. :tada:")
        add("tracking", "aiko", 40, "Slides for today, comments welcome before 13:00.", ["id": "slides", "reply_count": 2, "metadata": ["files": [
            ["id": "pdf", "name": "tracking_status_week50.pdf", "size": 3_100_000, "mime_type": "application/pdf", "extension": "pdf"]]]])
        add("tracking", "lena", 38, "Slide 7: the pull widths look 5% too wide in the endcaps. Is that the old alignment tag?", ["id": "reply1", "root_id": "slides"])
        add("tracking", "aiko", 30, "Good catch, yes. That sample predates the December tag.", ["id": "reply2", "root_id": "slides"])
        add("tracking", "tomas", 25, "Pulls with the new alignment tag:\n\n| Parameter | Width | Mean |\n|---|---|---|\n| d0 | 1.02 ± 0.01 | 0.003 |\n| z0 | 1.04 ± 0.01 | -0.001 |\n\nSee [the job page](https://example.com/jobs/42) or run:\n```\npython compare_pulls.py --tag new_align_v2\n```")
        add("tracking", "tomas", 24, "", ["metadata": ["files": [["id": "plot", "name": "pull_d0.png", "size": 48_000, "mime_type": "image/png", "extension": "png", "width": 640, "height": 420]],
                                                         "reactions": [["user_id": "lena", "emoji_name": "thumbsup"], ["user_id": "me", "emoji_name": "thumbsup"], ["user_id": "aiko", "emoji_name": "eyes"]]]])
        add("tracking", "marco", 10, "> Is that the old alignment tag?\n\nThanks @alex, the `hit_map_v2` file is the right one :mflow_peaks: Can you:\n- rerun with *both* tags\n- update the wiki")
        add("general", "marco", 300, "Release candidate is out.")
        add("general", "aiko", 12, "@alex could you check the build?")
        add("general", "aiko", 11, "It fails for me with a strange linker error.")
        add("lena", "lena", 8, "Do you have five minutes for the endcap plots?")
        add("marco", "marco", 5000, "Thanks!")
        add("plots", "tomas", 9000, "New plots are up.")
        add("muted", "marco", 200, "Cake in the kitchen")
        add("seminars", "tomas", 100, "Colloquium moved to the large lecture hall.")
        add("seminars", "tomas", 99, "Coffee is at 15:30.")
        add("plots", "aiko", 8900, "The pull width as a single page:", ["metadata": ["files": [
            ["id": "pdfplot", "name": "pull_width.pdf", "size": 21_000, "mime_type": "application/pdf", "extension": "pdf"]],
            "reactions": [["user_id": "tomas", "emoji_name": "mflow_spin"]]]])
        posts = made
        number = count
        followed["slides"] = made["tracking"]?.compactMap { $0["create_at"] as? Double }.max()
    }

    private func decode<T: Decodable>(_ value: Any) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    }

    private static func profile(_ person: (String, String, String, String)) -> [String: Any] {
        ["id": person.0, "username": person.1, "first_name": person.2, "last_name": person.3]
    }

    package func currentUser() async throws -> MMUser { try decode(Self.profile(Self.people[0])) }

    package func users(ids: [String]) async throws -> [String: MMUser] {
        let users: [MMUser] = try decode(Self.people.filter { ids.contains($0.0) }.map(Self.profile))
        return Dictionary(uniqueKeysWithValues: users.map { ($0.id, $0) })
    }

    package func searchPeople(_ term: String, channelID: String?) async throws -> [MMUser] {
        if failsToSend { throw URLError(.notConnectedToInternet) }
        let room = Self.rooms.first { $0.id == channelID }
        let people = Self.people.filter { person in
            let isHere = room.map { $0.type == "D" ? ["me", $0.id].contains(person.0) : person.0 != "paula" } ?? true
            return isHere && [person.1, person.2, person.3].contains { $0.lowercased().hasPrefix(term.lowercased()) }
        }
        return try decode(people.map(Self.profile))
    }
    package func memberCount(in channelID: String) async throws -> Int { channelID == "general" ? 42 : 5 }

    package func channelsWithPartners(for userID: String, username: String?) async throws -> (channels: [MMChannel], partners: [String: MMUser]) {
        let partners = try await users(ids: ["lena", "marco"])
        let channels: [MMChannel] = try decode(Self.rooms.map { room -> [String: Any] in
            let last = posts[room.id]?.last?["create_at"] ?? 0
            let team = room.type == "D" ? "" : ["muted", "seminars"].contains(room.id) ? "institute" : "team"
            return ["id": room.id, "team_id": team, "teamDisplayName": Self.teams[team]!.0, "teamSlug": Self.teams[team]!.1, "type": room.type, "name": room.name,
                    "display_name": partners[room.id]?.displayName ?? room.title, "header": room.header, "last_post_at": last, "last_root_post_at": last,
                    "total_msg_count": 100 + arrived[room.id, default: 0], "total_msg_count_root": 100 + arrived[room.id, default: 0]]
        })
        return (channels, partners)
    }

    package func memberships(userID: String) async throws -> [MMMembership] {
        try decode(Self.rooms.map { room -> [String: Any] in
            let count = unread[room.id] ?? 0
            let times = (posts[room.id] ?? []).compactMap { $0["create_at"] as? Double }
            let total = 100 + arrived[room.id, default: 0], miscounted = miscounted[room.id] ?? 0
            let seen = count + miscounted == 0 ? (times.last ?? 0) : (times.dropLast(count + miscounted).last ?? 1)
            return ["channel_id": room.id, "last_viewed_at": seen, "msg_count": total - count, "msg_count_root": total - count - miscounted,
                    "mention_count": room.type == "D" ? count : min(count, room.id == "general" ? 1 : 0),
                    "notify_props": notifyProps[room.id] ?? [:]]
        })
    }

    package func collapsedThreadsEnabled(userID: String) async throws -> Bool { true }
    package func teamIDs(userID: String) async throws -> [String] { ["team", "institute"] }
    package func favorites(userID: String, teamID: String) async throws -> Set<String> { starred[teamID] ?? [] }

    package func messages(in channelID: String, before postID: String?) async throws -> (posts: [MMPost], hasOlder: Bool) {
        let all = posts[channelID] ?? []
        let end = postID.flatMap { id in all.firstIndex { $0["id"] as? String == id } } ?? all.count
        let first = max(0, end - 60)
        return (try decode(Array(all[first..<end])), first > 0)
    }

    package func thread(_ rootID: String, unreadAfter: Date?) async throws -> [MMPost] {
        try decode(posts.values.joined().filter { $0["id"] as? String == rootID || $0["root_id"] as? String == rootID })
    }

    package func send(_ message: String, in channelID: String, pendingPostID: String?, rootID: String?, fileIDs: [String]) async throws -> MMPost {
        try await Task.sleep(for: .milliseconds(50))
        if failsToSend { throw URLError(.notConnectedToInternet) }
        return try add(message, from: "me", in: channelID, rootID: rootID, pendingID: pendingPostID, files: uploads.filter { fileIDs.contains($0.id) })
    }

    private func add(_ message: String, from user: String, in channel: String, rootID: String?, pendingID: String?, files: [MMFile] = []) throws -> MMPost {
        number += 1
        let files = try JSONSerialization.jsonObject(with: JSONEncoder().encode(files))
        let post: [String: Any] = ["id": "post\(number)", "metadata": ["files": files], "channel_id": channel, "user_id": user, "message": message, "root_id": rootID ?? "",
                                   "pending_post_id": pendingID ?? "", "create_at": (Date.now.timeIntervalSince1970 * 1000).rounded()]
        posts[channel, default: []].append(post)
        if rootID == nil {
            arrived[channel, default: 0] += 1
            if user != "me" { unread[channel, default: 0] += 1 }
        }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: post), as: UTF8.self)
        let event: [String: Any] = ["event": "posted", "data": ["post": text], "broadcast": ["channel_id": channel]]
        feed.push(try decode(event))
        if let rootID, followed[rootID] != nil {
            if user == "me" { followed[rootID] = post["create_at"] as? Double }
            feed.push(try decode(["event": "thread_updated"]))
        }
        return try decode(post)
    }

    package func uploadFile(_ localURL: URL, in channelID: String) async throws -> [MMFile] {
        uploadCount += 1
        let size = try Data(contentsOf: localURL).count
        let type = localURL.pathExtension.lowercased()
        let file = MMFile(id: "upload\(uploadCount)", name: localURL.lastPathComponent, size: Int64(size),
                          mimeType: ["png", "gif"].contains(type) ? "image/" + type : "application/octet-stream", fileExtension: type)
        uploads.append(file)
        uploaded[file.id] = localURL
        return [file]
    }

    /// Delivers a message from somebody else, as if it had just been written.
    package func simulate(_ message: String, from user: String, in channel: String, rootID: String? = nil) throws {
        _ = try add(message, from: user, in: channel, rootID: rootID, pendingID: nil)
    }

    /// Deletes a message, as if its author had just done so.
    package func simulateDeletion(of id: String, in channel: String) throws {
        guard let index = posts[channel]?.firstIndex(where: { $0["id"] as? String == id }), let post = posts[channel]?.remove(at: index) else { return }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: post), as: UTF8.self)
        feed.push(try decode(["event": "post_deleted", "data": ["post": text], "broadcast": ["channel_id": channel]] as [String: Any]))
    }

    package func viewChannel(_ channelID: String, userID: String, collapsed: Bool) async throws -> Date? {
        viewed.append(channelID)
        // Like the real one, which looks at a single counter.
        if !ignoresViews, unread[channelID, default: 0] > 0 { unread[channelID] = 0; miscounted[channelID] = nil }
        return .now
    }

    package func profileImage(userID: String) async throws -> Data { throw URLError(.fileDoesNotExist) }
    package func customEmoji() async throws -> [MMEmoji] { try decode([["id": "peaks", "name": "mflow_peaks"], ["id": "spin", "name": "mflow_spin"]]) }
    package func emojiImage(id: String) async throws -> Data { try id == "spin" ? Data(base64Encoded: Self.spin)! : Data(contentsOf: picture ?? URL(filePath: "/nonexistent")) }

    package func react(_ emoji: String, add: Bool, postID: String, userID: String) async throws {
        if failsToSend { throw URLError(.notConnectedToInternet) }
        for (channel, list) in posts {
            guard let index = list.firstIndex(where: { $0["id"] as? String == postID }) else { continue }
            var metadata = list[index]["metadata"] as? [String: Any] ?? [:]
            var reactions = (metadata["reactions"] as? [[String: String]] ?? []).filter { $0 != ["user_id": userID, "emoji_name": emoji] }
            if add { reactions.append(["user_id": userID, "emoji_name": emoji]) }
            metadata["reactions"] = reactions
            posts[channel]![index]["metadata"] = metadata
        }
    }

    package func savedPostIDs(userID: String) async throws -> Set<String> { saved }
    package func savedMessages(userID: String, page: Int) async throws -> [MMPost] {
        page > 0 ? [] : try decode(posts.values.joined().filter { saved.contains($0["id"] as? String ?? "") })
    }
    package func setSaved(_ value: Bool, postID: String, userID: String) async throws {
        if failsToSend { throw URLError(.notConnectedToInternet) }
        if value { saved.insert(postID) } else { saved.remove(postID) }
    }
    package func favoriteChange(userID: String, teamID: String, channel: MMChannel, adding: Bool) async throws -> FavoriteChange? {
        FavoriteChange(teamID: teamID, note: channel.id == "plots" && adding ? "It moves out of your category “Plots”." : nil) {
            await self.star(channel.id, in: teamID, adding)
        }
    }
    private func star(_ id: String, in team: String, _ adding: Bool) -> Set<String> {
        if adding { starred[team, default: []].insert(id) } else { starred[team]?.remove(id) }
        return starred[team] ?? []
    }

    package func teamIcon(teamID: String) async throws -> Data? { nil }
    package func downloadPreview(_ id: String, to destination: URL) async throws {
        guard let picture = uploaded[id] ?? picture else { throw URLError(.fileDoesNotExist) }
        try FileManager.default.copyItem(at: picture, to: destination)
    }
    package func fetchFile(_ id: String, to destination: URL) async throws {
        if uploaded[id] == nil, id.hasPrefix("pdf") { try Self.pdf(pages: id == "pdf" ? 12 : 1).write(to: destination); return }
        try await downloadPreview(id, to: destination)
    }

    // MARK: - Threads, Inbox and search

    package func followedThreads(userID: String, teamID: String, unreadOnly: Bool, excludeDirect: Bool) async throws -> [MMFollowedThread] {
        try decode(followed.compactMap { root, viewed -> [String: Any]? in
            for (channel, list) in posts {
                guard let first = list.first(where: { $0["id"] as? String == root }) else { continue }
                let replies = list.filter { $0["root_id"] as? String == root }
                let new = replies.filter { ($0["create_at"] as? Double ?? 0) > viewed && $0["user_id"] as? String != userID }
                let team = ["muted", "seminars"].contains(channel) ? "institute" : "team"
                guard team == teamID, !unreadOnly || !new.isEmpty else { return nil }
                return ["id": root, "post": first, "last_viewed_at": viewed, "last_reply_at": replies.last?["create_at"] ?? viewed,
                        "unread_replies": new.count, "unread_mentions": 0, "reply_count": replies.count]
            }
            return nil
        })
    }

    package func follow(_ rootID: String) { followed[rootID] = Date.now.timeIntervalSince1970 * 1000 }

    package func markThreadRead(_ rootID: String, teamID: String, userID: String, through date: Date) async throws {
        if followed[rootID] != nil { followed[rootID] = date.timeIntervalSince1970 * 1000 }
        viewed.append(rootID)
    }

    package func unreadPosts(userID: String, channelID: String, since lastViewed: Date, collapsed: Bool, fromLatestPage: Bool) async throws -> [MMPost] {
        let all: [MMPost] = try decode(posts[channelID] ?? [])
        return all.filter { $0.createdAt > lastViewed && (!collapsed || $0.rootID.isEmpty) }
    }

    package func statuses(for ids: [String]) async throws -> [String: MMPresence] { Dictionary(uniqueKeysWithValues: ids.map { ($0, presence) }) }
    package func setPresence(_ value: MMPresence) throws {
        presence = value
        feed.push(try decode(["event": "status_change", "data": ["user_id": "me", "status": value.rawValue]] as [String: Any]))
    }
    package func setNotifyProps(_ props: [String: String], in channelID: String) { notifyProps[channelID] = props }

    package func searchMessages(_ terms: String, teamID: String?, page: Int) async throws -> [MMPost] {
        if failsToSend { throw URLError(.notConnectedToInternet) }
        let words = terms.lowercased().split(separator: " ").map(String.init)
        let room = words.first { $0.hasPrefix("in:") }?.dropFirst(3)
        if room != nil, teamID == nil { return [] }
        let found: [MMPost] = try decode(posts.filter { channel, _ in room.map { $0 == channel } ?? true }.values.joined().filter { post in
            let text = (post["message"] as? String ?? "").lowercased()
            return words.allSatisfy { $0.hasPrefix("in:") || text.contains($0) }
        })
        return page > 0 ? [] : found.sorted { $0.createdAt > $1.createdAt }
    }

    package func context(around postID: String, in channelID: String) async throws -> [MMPost] {
        let all = posts[channelID] ?? []
        guard let index = all.firstIndex(where: { $0["id"] as? String == postID }) else { throw MattermostError.http(status: 404, message: "This message no longer exists.") }
        return try decode(Array(all[max(0, index - 30)..<min(all.count, index + 31)]))
    }

    package func timeline(after postID: String, in channelID: String, collapsed: Bool) async throws -> [MMPost] {
        let all = posts[channelID] ?? []
        guard let index = all.firstIndex(where: { $0["id"] as? String == postID }) else { return [] }
        return try decode(Array(all[(index + 1)...].prefix(60)))
    }

    package func editMessage(_ message: String, postID: String) async throws -> MMPost {
        if failsToSend { throw URLError(.notConnectedToInternet) }
        for (channel, list) in posts {
            guard let index = list.firstIndex(where: { $0["id"] as? String == postID }) else { continue }
            posts[channel]![index]["message"] = message
            posts[channel]![index]["edit_at"] = (Date.now.timeIntervalSince1970 * 1000).rounded()
            return try decode(posts[channel]![index])
        }
        throw MattermostError.http(status: 404, message: nil)
    }

    package func deleteMessage(_ postID: String) async throws {
        if failsToSend { throw URLError(.notConnectedToInternet) }
        for channel in posts.keys { posts[channel]!.removeAll { $0["id"] as? String == postID || $0["root_id"] as? String == postID } }
    }

    /// A dot running around a circle, as a moving emoji.
    static let spin = """
    R0lGODlhGAAYAIEAAAAAAApzheZ4HgAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQJDAAAACwAAAAAGAAYAAAIbgABCBxIsKDBgwgTKhQYoKHDhQUdSnwIkSJBiwgbKtSYMUBFjwY5KhRAEuRFkwdJqi\
    R5cuFKlS0Tvlw5UGTKmSwZojSIMycAmzdfxpQ5M+LOoEeBJlT682hIpzo3Qq2pFOPSiRIhnsyqtavXrgEBACH5BAkMAAAALAIAAgAUABQAgQAAAApzheZ4HgAAAAhfAAEIHAgggMGDBBMOPMgQoUKB\
    DglGlBjg4cKKFC1mhIhR40WOHjMaDJmQIUmKI09yTKlRgMuVHRW6nOnSpEWaM0eyJIiTJkiZPV/+5BlUwEaiOBVODPqw4cGZIZ0+DAgAIfkECQwAAAAsAgACABQAFQCBAAAACnOF5ngeAAAACGAAAQ\
    gcCCCAwYMEEw48yBChQoEOCUaUGODhwooULWaEiFHjRY4eMxoMmZAhSYojT3JMqdKkyoITBQqY+XAky5k4aX6EOTAnzo08feYESVHoT5YSjc5EWtIoU4VGX/60GBAAIfkECQwAAAAsAgACABQAFACB\
    AAAACnOF5ngeAAAACF8AAQgcCCCAwYMEEw48yBChQoEOCUaUGODhwooULWaEiFHjRY4eMxoMmZAhSYojT3IcKaAlyYMtY7rUCFPmTIsGbcrEWVFnTJ4AfN7cGFTnw5QCfZZESjBmQ5Mhnz4MCAAh+Q\
    QJDAAAACwAAAIAFgAUAIEAAAAKc4XmeB4AAAAIYgABCBw4MIDBgwQTJjzIEKFCgg4hGnwocCJFABYXBrhYcCNBASA5dhQIsmRIjhZNlhSJMYBKkyINvlyJ0uVMATE3zmQ5cWfOgTR/jmTZUiNPj0Yv\
    ZlQYsSNSig0bEm3J8GFAACH5BAkMAAAALAIAAgAUABQAgQAAAApzheZ4HgAAAAheAAEIFEAQQICDCAUqVEiwIUGEEBcOdFhwYUKGFBtKNBgAY0YBGzlO/BhSJACSJQ8aRJkyocaSCiPC3ChzpsWLNm\
    PizClSJU+fPnMGDQqTqMmWIXcKVHoTYs2iTkMGBAAh+QQJDAAAACwCAAAAFAAWAIEAAAAKc4XmeB4AAAAIaAABCBwoUIBBgggTGlx4MKFChg0dDoTIMIBEAAEoLgxgMSFHjQc5IhQJQONAkhg7lqRI\
    kCTKghFPWnx5USbNmilv1uSo8yJPlTgF/gzacibQnR17elSpVObIo08d8lwK1ebPqTivVg0IACH5BAkMAAAALAIAAgAUABQAgQAAAApzheZ4HgAAAAhhAAEIHAgggMGDAhISXHgQYcKHAhYWNEgQ4k\
    OGARZahDiQosaNCidKBAAypEeJIDOeRLmx4ciKJg++fOlypsSaNgnizCmQ4kqbHn/OPCn0ZkadR2kmRbq0Z1GnDXcqlSowIAA7
    """

    /// A small drawing with a title on every page.
    private static func pdf(pages: Int) -> Data {
        var objects = ["<< /Type /Catalog /Pages 2 0 R >>", "", "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"], pageNumbers: [Int] = []
        for page in 1...pages {
            let curve = (0..<90).map { x in "\(60 + x * 5) \(Int(80 + 190 * exp(-pow(Double(x - 45 + page) / 16, 2)))) \(x == 0 ? "m" : "l")" }.joined(separator: " ")
            let drawing = "0.04 0.45 0.52 RG 2 w \(curve) S 0 G 1 w 60 60 m 60 310 l S 60 60 m 520 60 l S BT /F1 22 Tf 60 350 Td (Pull width, page \(page)) Tj ET"
            objects.append("<< /Length \(drawing.utf8.count) >>\nstream\n\(drawing)\nendstream")
            objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 420] /Contents \(objects.count) 0 R /Resources << /Font << /F1 3 0 R >> >> >>")
            pageNumbers.append(objects.count)
        }
        objects[1] = "<< /Type /Pages /Count \(pages) /Kids [\(pageNumbers.map { "\($0) 0 R" }.joined(separator: " "))] >>"
        var text = "%PDF-1.4\n", offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(text.utf8.count)
            text += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let table = text.utf8.count
        text += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n" + offsets.map { String(repeating: "0", count: 10 - String($0).count) + "\($0) 00000 n \n" }.joined()
        return Data((text + "trailer << /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(table)\n%%EOF\n").utf8)
    }

    package func logout() async throws {}

    package nonisolated func openFeed() throws -> any LiveFeed { feed.push(try JSONDecoder().decode(MMLiveEvent.self, from: Data(#"{"event":"hello"}"#.utf8))); return feed }
}

private final class SampleFeed: LiveFeed {
    private let stream: AsyncStream<MMLiveEvent>
    private let continuation: AsyncStream<MMLiveEvent>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream() }
    func push(_ event: MMLiveEvent) { continuation.yield(event) }
    func close() { continuation.finish() }
    func receive() async throws -> MMLiveEvent {
        for await event in stream { return event }
        throw URLError(.networkConnectionLost)
    }
}
