import Foundation
import MFlowCore

/// Live events from the server.
package protocol LiveFeed: Sendable {
    func receive() async throws -> MMLiveEvent
    func close()
}

/// A change to one team's favorites that the server has not been told about yet.
package struct FavoriteChange: Sendable {
    package let teamID: String
    /// A side effect worth confirming first.
    package let note: String?
    /// Returns the team's favorites afterwards.
    package let apply: @Sendable () async throws -> Set<String>
}

/// The server operations the app uses, so tests and the sample workspace can stand in for Mattermost.
package protocol ChatService: Sendable {
    func currentUser() async throws -> MMUser
    func channelsWithPartners(for userID: String, username: String?) async throws -> (channels: [MMChannel], partners: [String: MMUser])
    func memberships(userID: String) async throws -> [MMMembership]
    func collapsedThreadsEnabled(userID: String) async throws -> Bool
    func teamIDs(userID: String) async throws -> [String]
    func favorites(userID: String, teamID: String) async throws -> Set<String>
    func users(ids: [String]) async throws -> [String: MMUser]
    func searchPeople(_ term: String, channelID: String?) async throws -> [MMUser]
    func memberCount(in channelID: String) async throws -> Int
    func messages(in channelID: String, before postID: String?) async throws -> (posts: [MMPost], hasOlder: Bool)
    func thread(_ rootID: String, unreadAfter: Date?) async throws -> [MMPost]
    func send(_ message: String, in channelID: String, pendingPostID: String?, rootID: String?, fileIDs: [String]) async throws -> MMPost
    func uploadFile(_ localURL: URL, in channelID: String) async throws -> [MMFile]
    func viewChannel(_ channelID: String, userID: String, collapsed: Bool) async throws -> Date?
    func profileImage(userID: String) async throws -> Data
    func teamIcon(teamID: String) async throws -> Data?
    func downloadPreview(_ id: String, to destination: URL) async throws
    func fetchFile(_ id: String, to destination: URL) async throws
    func customEmoji() async throws -> [MMEmoji]
    func emojiImage(id: String) async throws -> Data
    func react(_ emoji: String, add: Bool, postID: String, userID: String) async throws
    func savedPostIDs(userID: String) async throws -> Set<String>
    func savedMessages(userID: String, page: Int) async throws -> [MMPost]
    func setSaved(_ saved: Bool, postID: String, userID: String) async throws
    func favoriteChange(userID: String, teamID: String, channel: MMChannel, adding: Bool) async throws -> FavoriteChange?
    func followedThreads(userID: String, teamID: String, unreadOnly: Bool, excludeDirect: Bool) async throws -> [MMFollowedThread]
    func markThreadRead(_ rootID: String, teamID: String, userID: String, through date: Date) async throws
    func unreadPosts(userID: String, channelID: String, since lastViewed: Date, collapsed: Bool, fromLatestPage: Bool) async throws -> [MMPost]
    func statuses(for ids: [String]) async throws -> [String: MMPresence]
    func searchMessages(_ terms: String, teamID: String?, page: Int) async throws -> [MMPost]
    func context(around postID: String, in channelID: String) async throws -> [MMPost]
    func timeline(after postID: String, in channelID: String, collapsed: Bool) async throws -> [MMPost]
    @discardableResult func editMessage(_ message: String, postID: String) async throws -> MMPost
    func deleteMessage(_ postID: String) async throws
    func openFeed() throws -> any LiveFeed
    func logout() async throws
}

extension MMLiveConnection: LiveFeed {}

extension MattermostClient: ChatService {
    package func messages(in channelID: String, before postID: String?) async throws -> (posts: [MMPost], hasOlder: Bool) {
        let page = try await postPage(in: channelID, before: postID)
        return (page.posts, page.hasOlder)
    }
    package func favoriteChange(userID: String, teamID: String, channel: MMChannel, adding: Bool) async throws -> FavoriteChange? {
        guard let move = try await favoriteMove(userID: userID, teamID: teamID, channel: channel, adding: adding) else { return nil }
        var notes: [String] = []
        if let category = move.previousCustomCategory { notes.append("It moves out of your category “\(category)”.") }
        if let muted = move.changesMuteTo { notes.append(muted ? "It becomes muted." : "It is no longer muted.") }
        return FavoriteChange(teamID: teamID, note: notes.isEmpty ? nil : notes.joined(separator: " ")) { try await self.applyFavoriteMove(move) }
    }

    package func fetchFile(_ id: String, to destination: URL) async throws { try await downloadFile(id, to: destination) }
    package func openFeed() throws -> any LiveFeed { try openLiveConnection() }
}
