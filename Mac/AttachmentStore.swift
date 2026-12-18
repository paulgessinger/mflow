#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreSpotlight
import MFlowCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct AttachmentRecord: Codable, Hashable, Identifiable, Sendable {
    let file: MMFile
    let postID: String
    let channelID: String
    let userID: String
    let createdAt: Date
    let message: String
    var id: String { file.id }
}

struct StagedAttachment: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let url: URL
    let name: String
    let size: Int64
    let pageCount: Int?
}

/// Selection and preview navigation belong to the originating window, including detached threads.
@MainActor @Observable
final class AttachmentWindowState {
    #if os(macOS)
    let previewSources = NSHashTable<AttachmentSourceView>.weakObjects()
    weak var window: NSWindow?
    #endif
    var selectedID: String?
    var hoveredID: String?
    var selectedFiles: [MMFile] = []
    var hoveredFiles: [MMFile] = []
    @ObservationIgnored private(set) var selectionAtMouseDown: String?
    private(set) var spaceOwner: UUID?
    var pendingPreviewID: String?
    var previewRequest: AttachmentStore.PreviewRequest?

    func select(_ file: MMFile, among files: [MMFile], owner: UUID? = nil) {
        spaceOwner = owner; selectedID = file.id; selectedFiles = files
    }
    func deselect() {
        selectedID = nil
        selectedFiles = []
    }
    func mouseDown() {
        // A focusable card can gain keyboard focus between mouse-down and
        // recognition of its single-click gesture.
        selectionAtMouseDown = selectedID
        if hoveredID == nil { deselect() }
    }
    func claimSpace(for owner: UUID) {
        if spaceOwner != owner { resetFocus(); spaceOwner = owner }
    }
    func releaseSpace(for owner: UUID) {
        if spaceOwner == owner { resetFocus(); spaceOwner = nil }
    }
    func hover(_ file: MMFile, among files: [MMFile], inside: Bool) {
        if inside { hoveredID = file.id; hoveredFiles = files }
        else if hoveredID == file.id { hoveredID = nil; hoveredFiles = [] }
    }
    func resetFocus() {
        selectedID = nil; hoveredID = nil; selectedFiles = []; hoveredFiles = []
        pendingPreviewID = nil
        previewRequest = nil
    }

}

extension EnvironmentValues {
    @Entry var attachmentWindow: AttachmentWindowState? = nil
    @Entry var attachmentSpaceOwner: UUID? = nil
}

#if os(macOS)
/// Keep one lease per application and URL without observing individual apps via KVO.
@MainActor
final class ExternalAttachmentFiles {
    private var files: [NSRunningApplication: [URL: AttachmentOriginalLease]] = [:]
    private let center: NotificationCenter
    private var terminationObserver: NSObjectProtocol?

    init(center: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.center = center
        terminationObserver = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                 object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.files[app] = nil }
        }
    }

    isolated deinit {
        if let terminationObserver { center.removeObserver(terminationObserver) }
    }

    func keep(_ file: AttachmentOriginalLease, for app: NSRunningApplication) {
        // The viewer may have exited before NSWorkspace.open returned.
        guard !app.isTerminated else { return }
        files[app, default: [:]][file.url] = file
    }

    func removeAll() {
        files.removeAll()
    }
}
#endif

/// Track the subscript a card read. Updating a normal observable dictionary
/// would also invalidate the layout of every other card in the transcript.
@MainActor @Observable
final class AttachmentValues<Value: Equatable> {
    @ObservationIgnored fileprivate var snapshot: [String: Value]

    init(_ values: [String: Value] = [:]) { snapshot = values }

    fileprivate(set) subscript(id: String) -> Value? {
        get {
            access(keyPath: \.[id])
            return snapshot[id]
        }
        set {
            guard snapshot[id] != newValue else { return }
            withMutation(keyPath: \.[id]) { snapshot[id] = newValue }
        }
    }
}

@MainActor @Observable
final class AttachmentStore {
    private struct PreviewKey: Hashable {
        let id: String
        let allowOriginal: Bool
        let preferPreview: Bool
    }
    private final class PreviewJob {
        let task: Task<Void, Never>
        var users = Set<UUID>()
        init(_ task: Task<Void, Never>) { self.task = task }
    }
    private final class Download {
        let priority: AttachmentTransferPriority
        let task: Task<AttachmentTransferFile, Error>
        var users = Set<UUID>()

        init(client: MattermostClient, file: MMFile, cache: AttachmentCache, explicit: Bool) {
            let priority = AttachmentTransferPriority(explicit: explicit)
            self.priority = priority
            task = Task.detached(priority: explicit ? .userInitiated : .utility) {
                let source = try await cache.transferFile()
                try await client.downloadFile(file.id, to: source.url, onTaskCreated: priority.attach)
                return source
            }
        }
    }
    private(set) var libraryRevision = 0
    private(set) var scannedFiles: Int?
    private(set) var syncFailure: String?
    @ObservationIgnored private var librarySync: Task<Void, Never>?
    @ObservationIgnored private var nextSync = Date.distantPast
    private(set) var records: [String: AttachmentRecord] = [:]
    private var detailsByID = AttachmentValues<AttachmentInfo>()
    var details: [String: AttachmentInfo] { detailsByID.snapshot }
    private var previewURLs = AttachmentValues<URL>()
    private(set) var thumbnailURLs = AttachmentValues<URL>()
    private(set) var localFiles: [String: URL] = [:]
    private(set) var failures: [String: String] = [:]
    private(set) var downloading: Set<String> = []
    var message: String?
    #if os(macOS)
    @ObservationIgnored private let windows = NSMapTable<NSWindow, AttachmentWindowState>.weakToWeakObjects()
    private let externalFiles = ExternalAttachmentFiles()
    @ObservationIgnored private var pinned: [NSPanel] = []
    #else
    /// The original Quick Look shows, leased until the preview closes.
    private var quickLookLease: AttachmentOriginalLease?
    #endif
    private var staging: [String: [StagedAttachment]] = [:]
    @ObservationIgnored private var jobs: [String: Download] = [:]
    @ObservationIgnored private var previews: [PreviewKey: PreviewJob] = [:]
    @ObservationIgnored private var indexing = Set<String>()
    @ObservationIgnored private var unavailablePreviews = Set<String>()
    @ObservationIgnored private var unavailableThumbnails = Set<String>()
    @ObservationIgnored private var unrenderable = Set<String>()
    @ObservationIgnored private var cache: AttachmentCache?
    @ObservationIgnored private var maintenance: Task<Void, Never>?
    @ObservationIgnored private let previewQueue = AttachmentPreviewQueue()
    @ObservationIgnored private var metadataJobs: Set<String> = []
    @ObservationIgnored private var removedPosts: Set<String> = []
    @ObservationIgnored private var revokedFiles: Set<String> = []
    @ObservationIgnored private var permittedChannels: Set<String>?
    @ObservationIgnored private var client: MattermostClient?
    @ObservationIgnored private var accountID: String?
    @ObservationIgnored private var generation = UUID()
    private let cacheRoot: URL
    private let supportRoot: URL
    @ObservationIgnored private var disk: WorkspaceDisk

    struct PreviewRequest {
        let id = UUID()
        let file: MMFile
        let files: [MMFile]
        #if os(macOS)
        weak var window: NSWindow?
        #endif
    }

    init(cacheRoot: URL? = nil, supportRoot: URL? = nil) {
        self.cacheRoot = cacheRoot ?? URL.cachesDirectory.appending(path: "MFlowAttachments")
        self.supportRoot = supportRoot ?? URL.applicationSupportDirectory.appending(path: "MFlowAttachments")
        disk = supportRoot.map { WorkspaceDisk(root: $0.appending(path: ".workspaces")) } ?? WorkspaceDisk()
    }

    private var serverDirectory: String?

    private func scopedRoot(_ root: URL) -> URL {
        serverDirectory.map { root.appending(component: $0, directoryHint: .isDirectory) } ?? root
    }

    func useWorkspaceDisk(_ disk: WorkspaceDisk, serverDirectory: String? = nil) {
        self.serverDirectory = serverDirectory
        self.disk = disk
    }

    func configure(client: MattermostClient?, accountID: String?) {
        self.client = client
        guard self.accountID != accountID else { return }
        librarySync?.cancel()
        librarySync = nil; scannedFiles = nil; syncFailure = nil; nextSync = .distantPast
        libraryRevision += 1
        for job in jobs.values { job.task.cancel() }
        for job in previews.values { job.task.cancel() }
        previews = [:]; indexing = []; unavailablePreviews = []; unavailableThumbnails = []; unrenderable = []
        previewURLs = AttachmentValues(); thumbnailURLs = AttachmentValues()
        #if os(macOS)
        externalFiles.removeAll()
        #endif
        if let old = cache { scheduleMaintenance { await old.invalidate() } }
        cache = nil
        jobs = [:]; downloading = []; metadataJobs = []
        removedPosts = []; revokedFiles = []; permittedChannels = nil
        generation = UUID()
        self.accountID = accountID
        records = [:]; detailsByID = AttachmentValues(); localFiles = [:]; failures = [:]; staging = [:]
        windowStates.forEach { $0.resetFocus() }; message = nil
    #if os(macOS)
        for panel in pinned { panel.close() }
        pinned = []
    #endif
        guard let accountID else { return }
        do {
            let stored = try disk.withDatabase(accountID) { try $0.loadAttachments() }
            records = stored.records
            detailsByID = AttachmentValues(stored.details)
            staging = stored.staging.mapValues { items in
                items.filter { validStagedURL($0) && FileManager.default.fileExists(atPath: $0.url.path) }
            }
        } catch { message = "Could not load local attachments. \(error.localizedDescription)" }
        if let stagingDirectory {
            do { try disk.withDatabase(accountID) { try $0.removeAbandonedStaging(in: stagingDirectory) } }
            catch { message = "Could not clean up old uploads. \(error.localizedDescription)" }
        }
        let session = generation
        let cache = AttachmentCache(root: scopedRoot(cacheRoot), accountID: accountID, onEviction: { [weak self] kind, id, url in
            Task { @MainActor in
                guard let self, self.generation == session else { return }
                switch kind {
                case .original: if self.localFiles[id] == url { self.localFiles[id] = nil }
                case .preview: if self.previewURLs[id] == url { self.previewURLs[id] = nil }
                case .thumbnail: if self.thumbnailURLs[id] == url { self.thumbnailURLs[id] = nil }
                }
            }
        })
        self.cache = cache
        scheduleMaintenance { try await cache.sweep() }
    }

    // Serialize destructive cache operations with the next session, even on a rapid sign-out/sign-in.
    @discardableResult private func scheduleMaintenance(_ work: @escaping @Sendable () async throws -> Void) -> Task<Void, Never> {
        let previous = maintenance
        let task = Task {
            await previous?.value
            do { try await work() }
            catch { message = "Could not maintain the attachment cache. \(error.localizedDescription)" }
        }
        maintenance = task
        return task
    }

    func purgeCurrentAccount() async {
        await purge(keepingStagedFiles: false)
    }

    func purgeCachedAttachments() async {
        await purge(keepingStagedFiles: true)
    }

    private func purge(keepingStagedFiles: Bool) async {
        guard let accountID, Self.safeID(accountID), let support else { return }
        let oldCache = cache
        cache = nil
        configure(client: nil, accountID: nil)
        do {
            try disk.withDatabase(accountID) { db in
                try db.transaction {
                    try db.execute("DELETE FROM attachment_files")
                    try db.execute("DELETE FROM file_sync")
                    if !keepingStagedFiles {
                        try db.execute("DELETE FROM staged_attachments")
                        try db.execute("DELETE FROM attachment_uploads")
                    }
                }
            }
        } catch { message = "Could not clear the local file index. \(error.localizedDescription)" }
        if !keepingStagedFiles, FileManager.default.fileExists(atPath: support.path) {
            do { try FileManager.default.removeItem(at: support) }
            catch { message = "Could not clear staged attachments. \(error.localizedDescription)" }
        }
        if let oldCache { await scheduleMaintenance { try await oldCache.purge() }.value }
    }

    func prune(keepingChannels ids: Set<String>) {
        guard permittedChannels != ids else { return }
        librarySync?.cancel()
        librarySync = nil; nextSync = .distantPast; scannedFiles = nil
        permittedChannels = ids
        removeMatching("channel <> '' AND channel NOT IN (SELECT value FROM json_each(?))",
                       .text(String(decoding: (try? JSONEncoder().encode(ids)) ?? Data(), as: UTF8.self)))
    }

    func removeAttachments(forPostID id: String) {
        removedPosts.insert(id)
        removeMatching("post=?", .text(id))
    }

    private func removeMatching(_ predicate: String, _ value: SQLValue) {
        guard let accountID else { return }
        do {
            let removed = try disk.withDatabase(accountID) { db in
                try db.query("SELECT record FROM attachment_files WHERE " + predicate, [value]) {
                    try $0.decode(AttachmentRecord.self, 0)
                }
            }
            removeRecords(removed)
        } catch { message = "Could not prune the local file index. \(error.localizedDescription)" }
    }

    private func canRead(post: String, channel: String) -> Bool {
        !removedPosts.contains(post) && (channel.isEmpty || permittedChannels?.contains(channel) != false)
    }

    private func removeRecords(_ removed: [AttachmentRecord]) {
        guard !removed.isEmpty else { return }
        let ids = Set(removed.map(\.id))
        revokedFiles.formUnion(ids)
        for item in removed {
            jobs[item.id]?.task.cancel()
            for (key, job) in previews where key.id == item.id { job.task.cancel() }
            previewURLs[item.id] = nil
            unavailablePreviews.remove(item.id)
            thumbnailURLs[item.id] = nil
            unavailableThumbnails.remove(item.id); unrenderable.remove(item.id)
            metadataJobs.remove(item.id)
            if let cache { scheduleMaintenance { try await cache.remove(fileID: item.id) } }
            records[item.id] = nil; detailsByID[item.id] = nil; localFiles[item.id] = nil; failures[item.id] = nil
        }
        let spotlightIDs = removed.map { "mflow://file/" + $0.channelID + "/" + $0.postID + "/" + $0.id }
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: spotlightIDs, completionHandler: nil)
        for state in windowStates {
            if state.selectedFiles.contains(where: { ids.contains($0.id) }) ||
                state.hoveredFiles.contains(where: { ids.contains($0.id) }) ||
                state.previewRequest?.files.contains(where: { ids.contains($0.id) }) == true { state.resetFocus() }
        }
    #if os(macOS)
        for panel in pinned where panel.identifier.map({ ids.contains($0.rawValue) }) == true { panel.close() }
        pinned.removeAll { !$0.isVisible }
    #endif
        updateIndex { try $0.deleteAttachmentRecords(ids) }
    }

    private static func safeID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    private var support: URL? {
        guard let accountID, Self.safeID(accountID) else { return nil }
        return scopedRoot(supportRoot).appending(component: accountID, directoryHint: .isDirectory)
    }

    // The legacy JSON index used Staging/. Only the SQLite-owned directory is swept on open.
    private var stagingDirectory: URL? { support?.appending(path: "StagedFiles") }

    private func updateIndex(refresh: Bool = true, _ body: @escaping @Sendable (WorkspaceDatabase) throws -> Void) {
        guard let accountID else { return }
        let session = generation
        if refresh { libraryRevision += 1 }
        disk.enqueueWrite(accountID, body) { [weak self] error in
            guard let self, generation == session else { return }
            message = "Could not update the local file index. \(error.localizedDescription)"
        }
    }

    func ingest(_ posts: [MMPost]) {
        var changed: [AttachmentRecord] = []
        for post in posts where canRead(post: post.id, channel: post.channelID) {
            for file in post.files {
                revokedFiles.remove(file.id)
                let record = AttachmentRecord(file: file, postID: post.id, channelID: post.channelID,
                                              userID: post.userID, createdAt: post.createdAt, message: post.message)
                if records[file.id] != record {
                    records[file.id] = record
                    changed.append(record)
                }
            }
        }
        if !changed.isEmpty { updateIndex { [changed] in try $0.storeAttachmentRecords(changed) } }
    }

    func resolveMetadata(for post: MMPost) async {
        ingest([post])
        guard let client, canRead(post: post.id, channel: post.channelID) else { return }
        let current = generation
        for id in post.fileIDs where records[id] == nil && !metadataJobs.contains(id) {
            metadataJobs.insert(id)
            do {
                let file = try await client.fileInfo(id)
                guard current == generation, canRead(post: post.id, channel: post.channelID) else { return }
                revokedFiles.remove(id)
                let record = AttachmentRecord(file: file, postID: post.id, channelID: post.channelID,
                                              userID: post.userID, createdAt: post.createdAt, message: post.message)
                records[id] = record
                updateIndex { try $0.storeAttachmentRecords([record]) }
            } catch { if current == generation { failures[id] = error.localizedDescription } }
            if current == generation { metadataJobs.remove(id) }
        }
    }

    func files(for post: MMPost) -> [MMFile] {
        guard !post.fileIDs.isEmpty || !post.files.isEmpty else { return [] }
        // Hovering an attachment builds the Quick Look order for the whole conversation.
        if post.files.count == 1, post.fileIDs.isEmpty || (post.fileIDs.count == 1 && post.fileIDs[0] == post.files[0].id) {
            return post.files
        }
        let known = Dictionary(post.files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        return (post.fileIDs + post.files.map(\.id)).compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return known[id] ?? records[id]?.file
        }
    }

    func search(_ terms: String, page: Int = 0) async throws -> [AttachmentRecord] {
        guard let client else { return [] }
        let current = generation
        let files = try await client.searchFiles(terms, page: page)
        guard current == generation, !Task.isCancelled else { throw CancellationError() }
        let found = files.filter { canRead(post: $0.postID ?? "", channel: $0.channelID ?? "") }.map { file in
            records[file.id] ?? AttachmentRecord(file: file, postID: file.postID ?? "", channelID: file.channelID ?? "",
                                                  userID: file.userID ?? "", createdAt: file.createdAt ?? .distantPast, message: "")
        }
        let added = found.filter { records[$0.id] != $0 }
        for entry in added { revokedFiles.remove(entry.id) }
        if !added.isEmpty { updateIndex { try $0.storeAttachmentRecords(added, onlyMissing: true) } }
        return found
    }

    func libraryRecord(_ id: String) async throws -> AttachmentRecord? {
        guard !revokedFiles.contains(id) else { return nil }
        if let record = records[id] { return record }
        guard let accountID else { return nil }
        let session = generation
        let result = try await disk.libraryOperation(accountID) { try $0.attachment(id) }
        guard generation == session, !revokedFiles.contains(id) else { throw CancellationError() }
        return result
    }

    func indexedPages(_ id: String) async throws -> [String] {
        guard let accountID, detailsByID[id]?.indexedPages != nil else { return [] }
        let session = generation
        let pages = try await disk.libraryOperation(accountID) { try $0.attachmentInfo(id)?.textPages ?? [] }
        guard session == generation, !revokedFiles.contains(id) else { throw CancellationError() }
        return pages
    }

    func libraryPage(_ filter: LibraryFilter, limit: Int, offset: Int = 0) async throws -> LibraryPage {
        guard let accountID else { return LibraryPage() }
        let session = generation
        let result = try await disk.libraryOperation(accountID) { try $0.libraryPage(filter, limit: limit, offset: offset) }
        guard generation == session else { throw CancellationError() }
        return result
    }

    func syncLibrary(force: Bool = false) {
        guard librarySync == nil, let accountID, let client, let permittedChannels,
              force || Date() >= nextSync else { return }
        let membership = permittedChannels.sorted().joined(separator: ",")
        let start = Date()
        scannedFiles = 0; syncFailure = nil
        librarySync = Task(priority: .utility) {
            defer {
                if !Task.isCancelled { librarySync = nil; scannedFiles = nil; libraryRevision += 1 }
            }
            do {
                // The first sync implementation mistook an empty second page for complete history.
                // Version the membership key so existing accounts get one new full scan.
                let syncKey = "v2:" + membership
                let since = try await disk.libraryOperation(accountID) { db in
                    try db.query("SELECT since FROM file_sync WHERE channels=?", [.text(syncKey)]) { $0.text(0) }.first
                }
                var cursor = FileHistoryCursor(since: since ?? "1970-01-01")
                var batches = 0
                while true {
                    try Task.checkCancellation()
                    let files = try await client.searchFiles(cursor.terms, page: cursor.page)
                    try Task.checkCancellation()
                    if files.isEmpty { break }
                    let more = try cursor.advance(files)
                    let batch = files.filter { canRead(post: $0.postID ?? "", channel: $0.channelID ?? "") }.map {
                        AttachmentRecord(file: $0, postID: $0.postID ?? "", channelID: $0.channelID ?? "",
                                         userID: $0.userID ?? "", createdAt: $0.createdAt ?? .distantPast, message: "")
                    }
                    try await disk.libraryOperation(accountID) { try $0.storeAttachmentRecords(batch, onlyMissing: true) }
                    try Task.checkCancellation()
                    scannedFiles? += files.count
                    if batches % 5 == 0 { libraryRevision += 1 }
                    batches += 1
                    if !more { break }
                    try await Task.sleep(for: .milliseconds(250))
                }
                if let day = cursor.saturatedDay {
                    // A rapid retry cannot get past a full day on a date-only backend.
                    syncFailure = "Mattermost returned 100 files for \(day). Some files from that day may be missing."
                    nextSync = Date().addingTimeInterval(86400)
                    return
                }
                // Overlap the date boundary for uploads arriving during pagination.
                let date = start.addingTimeInterval(-86400).ISO8601Format(.iso8601.year().month().day().dateSeparator(.dash))
                try await disk.libraryOperation(accountID) { db in
                    try db.execute("INSERT OR REPLACE INTO file_sync VALUES (1,?,?)", [.text(syncKey), .text(date)])
                }
                try Task.checkCancellation()
                nextSync = start.addingTimeInterval(900)
            } catch {
                guard !Task.isCancelled else { return }
                syncFailure = "File sync paused. " + error.localizedDescription
                nextSync = Date().addingTimeInterval(120)
            }
        }
    }

    func thumbnailURL(for file: MMFile) -> URL? { previewURLs[file.id] ?? thumbnailURLs[file.id] }

    func info(for file: MMFile) -> AttachmentInfo? { detailsByID[file.id] }

    private func check(_ cache: AttachmentCache, file: MMFile) throws {
        try Task.checkCancellation()
        guard self.cache === cache else { throw CancellationError() }
        guard !revokedFiles.contains(file.id) else { throw CocoaError(.fileReadNoPermission) }
    }

    private func lease(_ entry: AttachmentCache.Lease, in cache: AttachmentCache) -> AttachmentOriginalLease {
        AttachmentOriginalLease(url: entry.url) { Task { await cache.release(entry) } }
    }

    private func cached(_ kind: AttachmentCache.Kind, file: MMFile, cache: AttachmentCache) async throws -> AttachmentOriginalLease? {
        try check(cache, file: file)
        guard let entry = try await cache.acquire(kind, file: file) else { return nil }
        let result = lease(entry, in: cache)
        try check(cache, file: file)
        publish(entry.url, for: file.id, kind: kind)
        return result
    }

    private func install(_ kind: AttachmentCache.Kind, file: MMFile, source: URL,
                         cache: AttachmentCache) async throws -> AttachmentOriginalLease {
        try check(cache, file: file)
        let entry = try await cache.store(kind, file: file, copying: source)
        let result = lease(entry, in: cache)
        try check(cache, file: file)
        publish(entry.url, for: file.id, kind: kind)
        return result
    }

    private func publish(_ url: URL, for id: String, kind: AttachmentCache.Kind) {
        switch kind {
        case .original: if localFiles[id] != url { localFiles[id] = url }
        case .preview: previewURLs[id] = url
        case .thumbnail: thumbnailURLs[id] = url
        }
    }

    /// A shared temporary original stays alive through rasterization or promotion to the original cache.
    private func download(_ file: MMFile, cache: AttachmentCache, explicit: Bool) async throws -> AttachmentOriginalLease {
        try check(cache, file: file)
        guard let client else { throw URLError(.notConnectedToInternet) }
        let job: Download
        if let running = jobs[file.id] {
            job = running
            if explicit { job.priority.promote() }
        } else {
            job = Download(client: client, file: file, cache: cache, explicit: explicit)
            jobs[file.id] = job
            downloading.insert(file.id)
            failures[file.id] = nil
        }
        let token = UUID()
        job.users.insert(token)
        let release: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.finishDownload(file.id, token: token) }
        }
        do {
            let source = try await withTaskCancellationHandler { try await job.task.value } onCancel: { release() }
            try check(cache, file: file)
            return AttachmentOriginalLease(url: source.url) {
                withExtendedLifetime(source) { release() }
            }
        } catch {
            finishDownload(file.id, token: token)
            throw error
        }
    }

    private func finishDownload(_ id: String, token: UUID) {
        guard let job = jobs[id], job.users.remove(token) != nil, job.users.isEmpty else { return }
        job.task.cancel()
        jobs[id] = nil
        downloading.remove(id)
    }

    func acquireOriginal(_ file: MMFile) async throws -> AttachmentOriginalLease {
        guard let cache else { throw URLError(.userAuthenticationRequired) }
        await maintenance?.value
        do {
            let original: AttachmentOriginalLease
            if let hit = try await cached(.original, file: file, cache: cache) {
                original = hit
            } else {
                let source = try await download(file, cache: cache, explicit: true)
                defer { source.release() }
                original = try await install(.original, file: file, source: source.url, cache: cache)
            }
            failures[file.id] = nil
            if (file.isPDF || file.isImage), indexing.insert(file.id).inserted {
                // Hold an independent lease for indexing. The user's open can proceed immediately.
                Task(priority: .utility) {
                    defer { if self.cache === cache { indexing.remove(file.id) } }
                    guard let retained = try? await cached(.original, file: file, cache: cache) else { return }
                    defer { retained.release() }
                    try? await inspectOriginal(retained.url, file: file, cache: cache, indexText: true)
                }
            }
            return original
        } catch {
            if self.cache === cache, !Task.isCancelled, !revokedFiles.contains(file.id),
               !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                failures[file.id] = error.localizedDescription
            }
            throw error
        }
    }

    private func saveInfo(_ info: AttachmentInfo, for file: MMFile) {
        guard detailsByID[file.id] != info else { return }
        detailsByID[file.id] = info.summary
        updateIndex(refresh: !file.isImage) { try $0.storeAttachmentDetails(info, for: file.id) }
    }

    private func inspectOriginal(_ source: URL, file: MMFile, cache: AttachmentCache, indexText: Bool) async throws {
        let renderer = AttachmentRenderer.shared
        let info: AttachmentInfo
        if let previous = detailsByID[file.id], previous.isImage || previous.pageCount != nil || previous.isLocked {
            info = previous
        } else {
            info = await renderer.inspect(source, pdf: file.isPDF)
        }
        let kind: AttachmentCache.Kind = file.isImage ? .preview : .thumbnail
        if try await cached(kind, file: file, cache: cache) == nil {
            if let bytes = await renderer.thumbnail(source, pdf: file.isPDF) {
                let temp = try await cache.transferFile()
                try await Task.detached(priority: .utility) { try bytes.write(to: temp.url) }.value
                _ = try await install(kind, file: file, source: temp.url, cache: cache)
            } else {
                try check(cache, file: file)
                unrenderable.insert(file.id)
            }
        }
        try check(cache, file: file)
        // Publishing the classification can replace the visible card. Its successor must find the thumbnail on disk.
        if detailsByID[file.id]?.indexedPages == nil { saveInfo(info, for: file) }
        if indexText, file.isPDF, let count = detailsByID[file.id]?.pageCount, detailsByID[file.id]?.indexedPages != count {
            let pages = await AttachmentRenderer.extractText(source)
            try check(cache, file: file)
            guard var info = detailsByID[file.id] else { return }
            info.textPages = pages
            saveInfo(info, for: file)
            if let accountID, let record = try await libraryRecord(file.id) {
                WorkspaceIntegration.shared.indexAttachment(id: file.id, name: file.name, text: pages.joined(separator: "\n"),
                                                           channel: record.channelID, post: record.postID, account: accountID)
            }
        }
    }

    func importLocal(_ localURL: URL, as file: MMFile) async throws {
        guard let cache else { throw URLError(.userAuthenticationRequired) }
        await maintenance?.value
        let original = try await install(.original, file: file, source: localURL, cache: cache)
        defer { original.release() }
        if file.isImage || file.isPDF { try await inspectOriginal(original.url, file: file, cache: cache, indexText: true) }
    }

    func prepare(_ file: MMFile, allowOriginal: Bool = true, preferPreview: Bool = false) async {
        guard (file.isPDF || file.isImage), let cache, !Task.isCancelled else { return }
        let key = PreviewKey(id: file.id, allowOriginal: allowOriginal, preferPreview: preferPreview && file.isImage)
        let job: PreviewJob
        if let running = previews[key] {
            job = running
        } else {
            job = PreviewJob(Task(priority: .utility) {
                await maintenance?.value
                do {
                    try await previewQueue.enter()
                    defer { previewQueue.leave() }
                    try await prepareThumbnail(file, request: key, cache: cache)
                } catch {
                    // An unavailable derivative still leaves the file's explicit open action available.
                }
            })
            previews[key] = job
        }
        let token = UUID()
        job.users.insert(token)
        await withTaskCancellationHandler { await job.task.value } onCancel: {
            Task { @MainActor in self.finishPreview(key, token: token) }
        }
        finishPreview(key, token: token)
    }

    func acquireVisibleThumbnail(_ file: MMFile, allowOriginal: Bool, preferPreview: Bool) async -> AttachmentOriginalLease? {
        guard let cache else { return nil }
        // A known preview already satisfies every image request. Still acquire a
        // checked lease so eviction, revocation and account changes are respected.
        if file.isImage, previewURLs[file.id] != nil {
            await maintenance?.value
            if let preview = try? await cached(.preview, file: file, cache: cache) { return preview }
            guard self.cache === cache else { return nil }
        }
        await prepare(file, allowOriginal: allowOriginal, preferPreview: preferPreview)
        return try? await cachedPicture(file, cache: cache)
    }

    private func cachedPicture(_ file: MMFile, cache: AttachmentCache) async throws -> AttachmentOriginalLease? {
        if file.isImage, let preview = try await cached(.preview, file: file, cache: cache) { return preview }
        return try await cached(.thumbnail, file: file, cache: cache)
    }

    private func finishPreview(_ key: PreviewKey, token: UUID) {
        guard let job = previews[key], job.users.remove(token) != nil, job.users.isEmpty else { return }
        previews[key] = nil
        job.task.cancel()
    }

    private func prepareThumbnail(_ file: MMFile, request: PreviewKey, cache: AttachmentCache) async throws {
        let allowOriginal = request.allowOriginal
        if file.isImage, try await cached(.preview, file: file, cache: cache) != nil { return }
        let thumbnail = try await cached(.thumbnail, file: file, cache: cache)
        defer { thumbnail?.release() }
        let needsPageInfo = file.isPDF && allowOriginal && detailsByID[file.id] == nil
        if (thumbnail != nil && !needsPageInfo && !request.preferPreview) || unrenderable.contains(file.id) { return }
        if let original = try await cached(.original, file: file, cache: cache) {
            defer { original.release() }
            try await inspectOriginal(original.url, file: file, cache: cache, indexText: false)
            return
        }
        if request.preferPreview, !unavailablePreviews.contains(file.id),
           try await fetchDerivative(.preview, file: file, cache: cache) { return }
        if thumbnail != nil && !needsPageInfo { return }
        if thumbnail == nil, !unavailableThumbnails.contains(file.id),
           try await fetchDerivative(.thumbnail, file: file, cache: cache), !needsPageInfo { return }
        if allowOriginal {
            let source = try await download(file, cache: cache, explicit: false)
            defer { source.release() }
            try await inspectOriginal(source.url, file: file, cache: cache, indexText: false)
        }
    }

    private func fetchDerivative(_ kind: AttachmentCache.Kind, file: MMFile, cache: AttachmentCache) async throws -> Bool {
        guard let client else { return false }
        let temp = try await cache.transferFile()
        do {
            if kind == .preview {
                try await client.downloadPreview(file.id, to: temp.url)
            } else {
                try await client.downloadThumbnail(file.id, to: temp.url)
            }
            let info = await AttachmentRenderer.shared.inspect(temp.url, pdf: false)
            try check(cache, file: file)
            if info.isImage {
                if file.isImage { saveInfo(info, for: file) }
                _ = try await install(kind, file: file, source: temp.url, cache: cache)
                return true
            }
        } catch let MattermostError.http(status, _) where [400, 404, 501].contains(status) {
            try check(cache, file: file)
        }
        if kind == .preview { unavailablePreviews.insert(file.id) }
        else { unavailableThumbnails.insert(file.id) }
        return false
    }

    #if os(macOS)
    private var windowStates: [AttachmentWindowState] {
        windows.objectEnumerator()?.allObjects.compactMap { $0 as? AttachmentWindowState } ?? []
    }

    func bind(_ state: AttachmentWindowState, to window: NSWindow?) {
        if let old = state.window, windows.object(forKey: old) === state { windows.removeObject(forKey: old) }
        state.window = window
        if let window { windows.setObject(state, forKey: window) }
    }

    func quickLook(_ file: MMFile, among files: [MMFile], in source: AttachmentWindowState? = nil) {
        let active = (NSApp.keyWindow.flatMap(windows.object(forKey:))) ?? NSApp.mainWindow.flatMap(windows.object(forKey:))
        guard let state = source ?? active, let window = state.window else { return }
        state.select(file, among: files, owner: state.spaceOwner)
        var ids: Set<String> = []
        let items = (files + [file]).filter { ids.insert($0.id).inserted }
        state.previewRequest = PreviewRequest(file: file, files: items, window: window)
    }
    #else
    private var windowStates: [AttachmentWindowState] { [] }

    var quickLookURL: URL? {
        get { quickLookLease?.url }
        set { if newValue == nil { quickLookLease?.release(); quickLookLease = nil } }
    }

    // shortcut: previews only this file; swiping through `files` needs each original downloaded first.
    func quickLook(_ file: MMFile, among files: [MMFile] = [], in source: AttachmentWindowState? = nil) {
        let current = generation
        Task {
            do {
                let original = try await acquireOriginal(file)
                guard current == generation else { original.release(); return }
                quickLookLease?.release()
                quickLookLease = original
            } catch where !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                if current == generation { message = "Could not open \(file.name). \(error.localizedDescription)" }
            } catch {}
        }
    }
    #endif

    func cancelDownload(_ file: MMFile) { jobs[file.id]?.task.cancel() }

    #if os(macOS)
    func saveAs(_ file: MMFile) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (file.name as NSString).lastPathComponent
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            Task {
                do {
                    try await self.export(file, to: destination)
                } catch { self.message = error.localizedDescription }
            }
        }
    }
    #endif

    func export(_ file: MMFile, to destination: URL) async throws {
        let original = try await acquireOriginal(file)
        defer { original.release() }
        let origin = original.url
        let scope = destination.startAccessingSecurityScopedResource()
        defer { if scope { destination.stopAccessingSecurityScopedResource() } }
        try await Task.detached(priority: .userInitiated) {
            // The replacement directory is on the destination's volume. Interrupted copies leave the existing export intact.
            let fm = FileManager.default
            let working = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                     appropriateFor: destination, create: true)
            defer { try? fm.removeItem(at: working) }
            let copy = working.appending(component: destination.lastPathComponent)
            try fm.copyItem(at: origin, to: copy)
            if fm.fileExists(atPath: destination.path) { _ = try fm.replaceItemAt(destination, withItemAt: copy) }
            else { try fm.moveItem(at: copy, to: destination) }
        }.value
    }

    #if os(macOS)
    func open(_ file: MMFile) {
        Task {
            do {
                let original = try await acquireOriginal(file)
                let app = try await NSWorkspace.shared.open(original.url, configuration: NSWorkspace.OpenConfiguration())
                // The external application can lazily read the file until it exits.
                externalFiles.keep(original, for: app)
            } catch { message = "Could not open \(file.name). \(error.localizedDescription)" }
        }
    }
    #endif

    func notificationImage(for file: MMFile) async -> URL? {
        guard let cache, file.isImage || (file.isPDF && info(for: file)?.isPlot == true) else { return nil }
        do {
            await maintenance?.value
            guard let thumbnail = try await cachedPicture(file, cache: cache) else { return nil }
            defer { thumbnail.release() }
            guard let data = await AttachmentRenderer.shared.png(thumbnail.url, pdf: false, pixelWidth: 640) else { return nil }
            try check(cache, file: file)
            let output = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString + ".png")
            try await Task.detached(priority: .utility) { try data.write(to: output, options: .atomic) }.value
            return output
        } catch { return nil }
    }

    #if os(macOS)
    func copyPNG(_ file: MMFile) {
        Task {
            do {
                let original = try await acquireOriginal(file)
                defer { original.release() }
                let fileURL = original.url
                guard let data = await AttachmentRenderer.shared.png(fileURL, pdf: file.isPDF) else { throw CocoaError(.fileReadCorruptFile) }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setData(data, forType: .png)
            } catch { message = error.localizedDescription }
        }
    }

    func pin(_ file: MMFile) {
        let current = generation
        Task { [self] in
            do {
                let original = try await acquireOriginal(file)
                defer { original.release() }
                let fileURL = original.url
                guard let cg = await AttachmentRenderer.shared.image(fileURL, pdf: file.isPDF, pixelWidth: 1800),
                      current == generation, !revokedFiles.contains(file.id) else { return }
                let size = NSSize(width: 430, height: min(600, max(130, 430 / Double(cg.width) * Double(cg.height))) + 36)
                let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .utilityWindow],
                                    backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.level = .floating
                panel.identifier = NSUserInterfaceItemIdentifier(file.id)
                panel.title = file.name
                let plot = PinnedPlot(image: cg, name: file.name) { [weak self] in
                    guard let self, self.generation == current else { throw CancellationError() }
                    let route = try await self.originalMessage(for: file)
                    WorkspaceIntegration.shared.reveal(route)
                }
                panel.contentView = NSHostingView(rootView: plot)
                panel.center(); panel.orderFront(nil)
                pinned.removeAll { !$0.isVisible }; pinned.append(panel)
            } catch { if current == generation { message = error.localizedDescription } }
        }
    }
    #endif

    func originalMessage(for file: MMFile) async throws -> JumpRoute {
        let record = try await libraryRecord(file.id)
        let postID = record?.postID ?? file.postID ?? ""
        guard !postID.isEmpty else {
            throw TransferFailure("The original message is unavailable.")
        }
        var channelID = record?.channelID ?? file.channelID ?? ""
        if channelID.isEmpty {
            guard let client else { throw URLError(.notConnectedToInternet) }
            let current = generation
            channelID = try await client.singlePost(postID).channelID
            guard current == generation else { throw CancellationError() }
        }
        guard !channelID.isEmpty, canRead(post: postID, channel: channelID), !revokedFiles.contains(file.id) else {
            throw TransferFailure("The original message is unavailable.")
        }
        return .message(channelID: channelID, postID: postID)
    }

    var stagingKeys: [String] { staging.compactMap { $0.value.isEmpty ? nil : $0.key } }

    func staged(for key: String) -> [StagedAttachment] { staging[key] ?? [] }

    func stage(urls: [URL], for key: String) async throws {
        guard let accountID, let stagingDirectory else { throw URLError(.userAuthenticationRequired) }
        let current = generation
        let fm = FileManager.default
        for source in urls {
            guard source.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
            let scope = source.startAccessingSecurityScopedResource()
            defer { if scope { source.stopAccessingSecurityScopedResource() } }
            let properties = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard properties.isRegularFile == true, properties.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
            let id = UUID()
            let dir = stagingDirectory.appending(component: id.uuidString)
            let url = dir.appending(component: source.lastPathComponent)
            try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: stagingDirectory, create: true)
            defer { try? fm.removeItem(at: work) }
            let copy = work.appending(component: source.lastPathComponent)
            try await Task.detached(priority: .userInitiated) { try FileManager.default.copyItem(at: source, to: copy) }.value
            let info = await AttachmentRenderer.shared.inspect(copy, pdf: copy.pathExtension.lowercased() == "pdf")
            guard current == generation else { throw CancellationError() }
            let item = StagedAttachment(id: id, url: url, name: source.lastPathComponent, size: Int64(properties.fileSize ?? 0), pageCount: info.pageCount)
            do {
                try disk.withDatabase(accountID) { db in
                    try db.transaction {
                        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                        try fm.moveItem(at: copy, to: url)
                        try db.stage(item, for: key)
                    }
                }
                staging[key, default: []].append(item)
            } catch { try? fm.removeItem(at: dir); throw error }
        }
    }

    func stage(_ urls: [URL], for key: String) {
        Task {
            do { try await stage(urls: urls, for: key) } catch { message = error.localizedDescription }
        }
    }

    #if os(macOS)
    func pickFiles(for key: String) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.begin { response in
            if response == .OK { self.stage(panel.urls, for: key) }
        }
    }

    func pasteFiles(from pasteboard: NSPasteboard, for key: String) -> Bool {
        if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
            stage(files, for: key); return true
        }
        let payload: (Data, String)?
        if let data = pasteboard.data(forType: .pdf) { payload = (data, "Pasted document.pdf") }
        else if let data = pasteboard.data(forType: .png) { payload = (data, "Pasted image.png") }
        else if let data = pasteboard.data(forType: .tiff) { payload = (data, "Pasted image.tiff") }
        else { payload = nil }
        guard let (data, name) = payload else { return false }
        Task {
            let dir = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let file = dir.appending(component: name)
                try data.write(to: file)
                try await stage(urls: [file], for: key)
            } catch { message = error.localizedDescription }
        }
        return true
    }
    #endif

    func uploadStaged(_ items: [StagedAttachment], in channelID: String) async throws -> [String] {
        guard let client, let accountID else { throw URLError(.notConnectedToInternet) }
        let current = generation
        var result: [String] = []
        for item in items {
            guard validStagedURL(item) else { throw CocoaError(.fileReadInvalidFileName) }
            if let id = try disk.withDatabase(accountID, { try $0.uploadedID(for: item.id, in: channelID) }) {
                result.append(id)
                continue
            }
            let files = try await client.uploadFile(item.url, in: channelID)
            guard current == generation, let file = files.first else { throw CancellationError() }
            try disk.withDatabase(accountID) { try $0.storeUpload(file.id, for: item.id, in: channelID) }
            result.append(file.id)
        }
        return result
    }

    private func validStagedURL(_ item: StagedAttachment) -> Bool {
        guard let stagingDirectory else { return false }
        return item.url.deletingLastPathComponent().standardizedFileURL.path == stagingDirectory.appending(component: item.id.uuidString, directoryHint: .isDirectory).standardizedFileURL.path
    }

    /// Called after the outbox transaction transferred ownership of these files.
    func didEnqueue(_ items: [StagedAttachment], for key: String) {
        let ids = Set(items.map(\.id))
        staging[key]?.removeAll { ids.contains($0.id) }
    }

    @discardableResult func discardSubmitted(_ items: [StagedAttachment]) -> Bool {
        let files = items.filter { validStagedURL($0) }
        guard !files.isEmpty, let accountID else { return true }
        do {
            try disk.withDatabase(accountID) { try $0.discardAttachments(Set(files.map(\.id))) }
        } catch {
            message = "Could not clear staged attachments. \(error.localizedDescription)"
            return false
        }
        for item in files where FileManager.default.fileExists(atPath: item.url.path) {
            do { try FileManager.default.removeItem(at: item.url.deletingLastPathComponent()) }
            catch { message = "Could not remove \(item.name). \(error.localizedDescription)" }
        }
        return true
    }

    func removeStaged(_ items: [StagedAttachment], for key: String) {
        if discardSubmitted(items) { didEnqueue(items, for: key) }
    }
}

// Mattermost's SQL search ignores per_page, returns up to 100 newest files,
// and always returns an empty page 1. Other backends honor our 60-file pages.
// https://github.com/mattermost/mattermost/blob/v11.7.16/server/channels/store/sqlstore/file_info_store.go#L537-L557
struct FileHistoryCursor {
    let since: String
    private(set) var page = 0
    private(set) var saturatedDay: String?
    private var before: String?
    private var previous: [String] = []

    init(since: String) { self.since = since }

    var terms: String { "after:" + since + (before.map { " before:" + $0 } ?? "") }

    mutating func advance(_ files: [MMFile]) throws -> Bool {
        let ids = files.map(\.id)
        guard ids != previous else { throw TransferFailure("Server repeated a page of files.") }
        previous = ids
        if before == nil && files.count <= MattermostClient.fileSearchPageSize {
            page += 1
            return true
        }
        guard files.count >= 100 else { return false }
        let dates = files.compactMap(\.createdAt)
        guard dates.count == files.count, let oldest = dates.min(), let newest = dates.max() else {
            throw TransferFailure("Missing dates in Mattermost file search.")
        }
        let format = Date.ISO8601FormatStyle().year().month().day().dateSeparator(.dash)
        let day = oldest.formatted(format)
        // before: is exclusive in UTC. Include the oldest day again so a batch
        // ending partway through that day cannot drop the rest of its files.
        let next: String
        if newest.formatted(format) == day {
            saturatedDay = day
            next = day
        } else {
            next = oldest.addingTimeInterval(86400).formatted(format)
        }
        guard before.map({ next < $0 }) ?? true else { throw TransferFailure("Server ignored the file date filter.") }
        before = next
        page = 0
        return true
    }
}
