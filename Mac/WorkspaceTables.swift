import Foundation
import MFlowCore

// Each row holds one Codable model. Only fields used for SQL lookup and ordering
// are projected into additional columns, so API payloads retain their full fidelity.
enum RecordTable: String, CaseIterable {
    case channels, users, drafts, outbox
    case lastThreads = "last_threads"
    case memberships, threads
    case threadTeams = "thread_teams"
    case inboxItems = "inbox_items"
    case inboxAuthors = "inbox_authors"
    case inboxSkim = "inbox_skim"
}

private struct InboxState: Codable {
    let userID: String
    let snoozed: [String: Date]
    let keptUnread: Set<String>?
    let collapsed: Bool
    let hasLoadedMemberships: Bool
    var localThreadReads: [String: [String: Date]]?
    var favorites: FavoriteDirectory?
    var threadsLoaded: [String: Date]?
}

extension WorkspaceDatabase {
    static var workspaceSchema: String {
        let tables = RecordTable.allCases.map { table in
            """
            CREATE TABLE \(table.rawValue) (
                id TEXT PRIMARY KEY NOT NULL, position INTEGER NOT NULL, payload BLOB NOT NULL
            ) WITHOUT ROWID;
            """
        }.joined(separator: "\n")
        return tables + """
            CREATE TABLE account (singleton INTEGER PRIMARY KEY CHECK(singleton = 1), payload BLOB NOT NULL);
            CREATE TABLE inbox_state (singleton INTEGER PRIMARY KEY CHECK(singleton = 1), payload BLOB NOT NULL);
            CREATE TABLE timelines (channel TEXT PRIMARY KEY NOT NULL, has_older INTEGER NOT NULL, latest_fetched TEXT) WITHOUT ROWID;
            CREATE TABLE posts (
                id TEXT PRIMARY KEY NOT NULL,
                channel TEXT NOT NULL,
                created REAL NOT NULL,
                thread TEXT NOT NULL,
                in_timeline INTEGER NOT NULL,
                message TEXT NOT NULL,
                payload BLOB NOT NULL
            );
            CREATE INDEX posts_timeline ON posts(channel, created, id);
            CREATE INDEX posts_recent ON posts(created, id);
            CREATE INDEX posts_thread ON posts(channel, thread, created DESC, id DESC) WHERE thread != '';
            """
    }

    func write(_ state: WorkspaceSnapshot, changes: WorkspaceChanges) throws {
        try saveSingleton(state.user, in: "account")
        if changes.channels {
            try replaceOrdered(.channels, with: state.channels)
        }
        if changes.users { try replaceKeyed(.users, with: state.users) }
        if changes.inbox { try saveInbox(state.inbox) }
        if changes.lastThreads { try replaceKeyed(.lastThreads, with: state.lastThreads ?? [:]) }
        for key in changes.draftKeys {
            if let draft = state.drafts[key] {
                try put(.drafts, id: key, position: 0, draft)
            } else {
                try execute("DELETE FROM drafts WHERE id = ?", [.text(key)])
            }
        }
        if changes.outbox { try replaceOrdered(.outbox, with: state.outbox) }
        for id in changes.detachedFileIDs {
            try execute("DELETE FROM staged_attachments WHERE id = ?", [.text(id)])
        }
        for channel in changes.historyChannels {
            let posts = state.history[channel] ?? []
            try saveHistory(posts, in: channel, hasOlder: state.historyHasOlder[channel] ?? false, latestFetched: state.latestFetchedIDs[channel])
        }
        if changes.channels {
            // A refreshed membership list is authoritative even when a removed channel was never opened this run.
            try execute("DELETE FROM posts WHERE channel NOT IN (SELECT id FROM channels)")
            try execute("DELETE FROM timelines WHERE channel NOT IN (SELECT id FROM channels)")
        }
    }

    private func saveHistory(_ posts: [MMPost], in channel: String, hasOlder: Bool, latestFetched: String?) throws {
        let retained = posts.suffix(400)
        let old = try query("SELECT id FROM posts WHERE channel = ? AND in_timeline = 1", [.text(channel)]) { $0.text(0) }
        try deletePosts(Set(old).subtracting(retained.map(\.id)), in: channel)
        for post in retained {
            guard post.channelID == channel else { throw CocoaError(.coderInvalidValue) }
            try putPost(post, inTimeline: true)
        }
        try execute("""
            INSERT INTO timelines(channel, has_older, latest_fetched) VALUES (?,?,?)
            ON CONFLICT(channel) DO UPDATE SET has_older=excluded.has_older, latest_fetched=excluded.latest_fetched
            WHERE has_older != excluded.has_older OR latest_fetched IS NOT excluded.latest_fetched
            """, [.text(channel), .integer(hasOlder || posts.count > retained.count ? 1 : 0), latestFetched.map(SQLValue.text) ?? .null])
        try trimPosts(in: channel)
    }

    // Thread pages are sparse. Upserting a reply must not fill a gap in the channel timeline.
    func saveThread(_ posts: [MMPost], channel: String, root: String) throws {
        guard posts.allSatisfy({ $0.channelID == channel && ($0.rootID == root || $0.id == root) }) else {
            throw CocoaError(.coderInvalidValue)
        }
        let prior = try query("SELECT id FROM posts WHERE channel = ? AND (id = ? OR thread = ?)",
                              [.text(channel), .text(root), .text(root)]) { $0.text(0) }
        try deletePosts(Set(prior).subtracting(posts.map(\.id)), in: channel)
        for post in posts.suffix(400) { try putPost(post, inTimeline: false) }
        try trimPosts(in: channel)
    }

    func putPost(_ post: MMPost, inTimeline: Bool) throws {
        let thread = !post.rootID.isEmpty ? post.rootID : (post.replyCount > 0 ? post.id : "")
        let sql = """
            INSERT INTO posts(id, channel, created, thread, message, payload, in_timeline) VALUES (?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET channel=excluded.channel, created=excluded.created,
                thread=excluded.thread, message=excluded.message, payload=excluded.payload,
                in_timeline=max(posts.in_timeline, excluded.in_timeline)
            WHERE posts.payload != excluded.payload OR posts.in_timeline < excluded.in_timeline
            """
        try execute(sql, [.text(post.id), .text(post.channelID), .real(post.createdAt.timeIntervalSinceReferenceDate),
                          .text(thread), .text(post.message), try .encoded(post), .integer(inTimeline ? 1 : 0)])
    }

    private func deletePosts(_ ids: Set<String>, in channel: String) throws {
        for id in ids {
            try execute("DELETE FROM posts WHERE channel = ? AND id = ?", [.text(channel), .text(id)])
        }
    }

    private func trimPosts(in channel: String) throws {
        let overflow = try query("""
            SELECT id, in_timeline FROM posts WHERE channel = ?
            ORDER BY created DESC, id DESC LIMIT -1 OFFSET 400
            """, [.text(channel)]) { ($0.text(0), $0.integer(1) != 0) }
        try deletePosts(Set(overflow.map { $0.0 }), in: channel)
        if overflow.contains(where: { $0.1 }) {
            try execute("UPDATE timelines SET has_older = 1 WHERE channel = ? AND has_older = 0", [.text(channel)])
        }
    }

    func ordered<T: Decodable>(_ table: RecordTable, as: T.Type) throws -> [T] {
        try query("SELECT payload FROM " + table.rawValue + " ORDER BY position, id") { try $0.decode(T.self, 0) }
    }

    func keyed<T: Decodable>(_ table: RecordTable, as: T.Type) throws -> [String: T] {
        Dictionary(uniqueKeysWithValues: try query("SELECT id, payload FROM " + table.rawValue) {
            ($0.text(0), try $0.decode(T.self, 1))
        })
    }

    private func removeMissing(_ ids: Set<String>, from table: RecordTable) throws {
        let old = Set(try query("SELECT id FROM " + table.rawValue) { $0.text(0) })
        for id in old.subtracting(ids) {
            try execute("DELETE FROM " + table.rawValue + " WHERE id = ?", [.text(id)])
        }
    }

    private func put<T: Encodable>(_ table: RecordTable, id: String, position: Int, _ value: T) throws {
        try execute("""
            INSERT INTO \(table.rawValue)(id,position,payload) VALUES (?,?,?)
            ON CONFLICT(id) DO UPDATE SET position=excluded.position, payload=excluded.payload
            WHERE position != excluded.position OR payload != excluded.payload
            """, [.text(id), .integer(Int64(position)), try .encoded(value)])
    }

    private func replaceOrdered<T: Identifiable & Encodable>(_ table: RecordTable, with values: [T]) throws where T.ID == String {
        try removeMissing(Set(values.map(\.id)), from: table)
        for (position, value) in values.enumerated() { try put(table, id: value.id, position: position, value) }
    }

    private func replaceKeyed<T: Encodable>(_ table: RecordTable, with values: [String: T]) throws {
        try removeMissing(Set(values.keys), from: table)
        for (key, value) in values { try put(table, id: key, position: 0, value) }
    }

    private func saveSingleton<T: Encodable>(_ value: T, in table: String) throws {
        try execute("""
            INSERT INTO \(table)(singleton,payload) VALUES (1,?)
            ON CONFLICT(singleton) DO UPDATE SET payload=excluded.payload WHERE payload != excluded.payload
            """, [try .encoded(value)])
    }

    private func saveInbox(_ snapshot: InboxSnapshot?) throws {
        guard let snapshot else {
            try execute("DELETE FROM inbox_state")
            for table: RecordTable in [.memberships, .inboxItems, .threads, .threadTeams, .inboxAuthors, .inboxSkim] {
                try execute("DELETE FROM " + table.rawValue)
            }
            return
        }
        let state = InboxState(userID: snapshot.userID, snoozed: snapshot.snoozed, keptUnread: snapshot.keptUnread,
                               collapsed: snapshot.collapsed, hasLoadedMemberships: snapshot.hasLoadedMemberships,
                               localThreadReads: snapshot.localThreadReads, favorites: snapshot.favorites,
                               threadsLoaded: snapshot.threadsLoaded)
        try saveSingleton(state, in: "inbox_state")
        try replaceKeyed(.memberships, with: snapshot.memberships)
        try replaceOrdered(.inboxItems, with: snapshot.items)
        try replaceKeyed(.threads, with: snapshot.threads)
        try replaceKeyed(.threadTeams, with: snapshot.threadTeams)
        try replaceKeyed(.inboxAuthors, with: snapshot.authors)
        try replaceOrdered(.inboxSkim, with: snapshot.skim)
    }

    func loadInbox() throws -> InboxSnapshot? {
        guard let state = try query("SELECT payload FROM inbox_state", [], { try $0.decode(InboxState.self, 0) }).first else { return nil }
        return try InboxSnapshot(userID: state.userID, memberships: keyed(.memberships, as: MMMembership.self),
                                 items: ordered(.inboxItems, as: InboxItem.self), threads: keyed(.threads, as: MMFollowedThread.self),
                                 threadTeams: keyed(.threadTeams, as: String.self), authors: keyed(.inboxAuthors, as: MMUser.self),
                                 skim: ordered(.inboxSkim, as: MMChannel.self), snoozed: state.snoozed,
                                 keptUnread: state.keptUnread, collapsed: state.collapsed, hasLoadedMemberships: state.hasLoadedMemberships,
                                 localThreadReads: state.localThreadReads, favorites: state.favorites,
                                 threadsLoaded: state.threadsLoaded)
    }
}
