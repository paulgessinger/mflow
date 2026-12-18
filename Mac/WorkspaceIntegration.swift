#if os(macOS)
import AppKit
import Carbon.HIToolbox
#else
import UIKit
#endif
import CoreSpotlight
import MFlowCore
import Observation
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import UserNotifications

extension Notification.Name {
    static let mflowShowJumpPalette = Notification.Name("MFlow.showJumpPalette")
    static let mflowNewChannel = Notification.Name("MFlow.newChannel")
    static let mflowCompose = Notification.Name("MFlow.compose")
    static let mflowSignOut = Notification.Name("MFlow.signOut")
}

struct PendingRoute: Identifiable, Equatable {
    let id = UUID()
    let route: JumpRoute
}

@MainActor
@Observable
final class WorkspaceIntegration: NSObject, UNUserNotificationCenterDelegate {
    static let shared = WorkspaceIntegration()
    weak var store: ChatStore?
    var pendingRoute: PendingRoute?
    #if os(macOS)
    var shareFiles: [URL] = []
    var showShare = false
    private var processing: Set<UUID> = []
    #endif
    private struct NotificationAction {
        let account: String
        let item: String?
        let channel: String
        let post: String
        let root: String?
        let file: String?
        let action: String
        let text: String?
    }
    private var pendingActions = [NotificationAction]()
    private var authorizedAccount: String?
    #if os(macOS)
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var hotKey: EventHotKeyRef?
    private let mailboxQueue = DispatchQueue(label: "MFlow.share-directory", qos: .utility)
    #else
    @ObservationIgnored private var badge: Int?
    #endif
    private var offered: Set<String> = []
    private let searchIndex = WorkspacePostIndex()
    @ObservationIgnored var openInbox: (() -> Void)?

    func start(store: ChatStore) {
        self.store = store
        #if os(macOS)
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "tray.full", accessibilityDescription: "MFlow Inbox")
        item.button?.imagePosition = .imageLeading
        item.button?.target = self
        item.button?.action = #selector(toggleInbox)
        statusItem = item
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: StatusInbox(store: store, integration: self))
        let signature: OSType = 0x4d466c77
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var identifier = EventHotKeyID()
            guard let event, GetEventParameter(event, EventParamName(kEventParamDirectObject),
                  EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr,
                  identifier.signature == 0x4d466c77, identifier.id == 1 else { return OSStatus(eventNotHandledErr) }
            Task { @MainActor in WorkspaceIntegration.shared.toggleInbox() }
            return noErr
        }, 1, &eventType, nil, nil)
        RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(controlKey | optionKey),
                            EventHotKeyID(signature: signature, id: 1), GetApplicationEventTarget(), 0, &hotKey)
        #else
        guard UNUserNotificationCenter.current().delegate == nil else { return }
        #endif
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let read = UNNotificationAction(identifier: "read", title: "Mark read", options: [])
        let preview = UNNotificationAction(identifier: "preview", title: "Quick Look", options: [.foreground])
        center.setNotificationCategories([UNNotificationCategory(identifier: "message", actions: [reply, read],
                                        intentIdentifiers: [], options: []),
                                        UNNotificationCategory(identifier: "attachment", actions: [reply, read, preview],
                                        intentIdentifiers: [], options: [])])
        #if os(macOS)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(submissionArrived(_:)),
            name: .init("com.paulgessinger.MFlow.delivery"), object: nil)
        #endif
    }

    #if os(macOS)
    @objc private func toggleInbox() {
        guard let button = statusItem?.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else { popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
    }
    #endif

    func reveal(_ route: JumpRoute) {
        pendingRoute = PendingRoute(route: route)
        showWorkspace()
    }

    func showWorkspace() {
        #if os(macOS)
        popover.performClose(nil)
        openInbox?()
        NSApp.activate()
        #else
        openInbox?()
        #endif
    }

    func update(_ store: ChatStore) {
        guard let account = store.localAccount else { return }
        if !store.channels.isEmpty && !pendingActions.isEmpty {
            let pending = pendingActions
            pendingActions.removeAll()
            Task {
                for action in pending where action.account == store.localAccount { await perform(action, in: store) }
            }
        }
        let count = store.inbox.conversationCount
        #if os(macOS)
        NSApp.dockTile.badgeLabel = store.inbox.settings.showBadge && count > 0 ? String(count) : nil
        statusItem?.button?.title = count == 0 ? "" : " " + String(count)
        #else
        let shown = store.inbox.settings.showBadge ? count : 0
        if badge != shown {
            badge = shown
            UNUserNotificationCenter.current().setBadgeCount(shown)
        }
        #endif
        if store.inbox.settings.notificationsEnabled, authorizedAccount != account {
            authorizedAccount = account
            Task {
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
                #if os(iOS)
                // iOS drops a badge set before permission, so set it again.
                badge = nil
                if let store = self.store { update(store) }
                #endif
            }
        }
        #if os(macOS)
        let channels = store.channels, recent = store.recentThreads, lastThreads = store.lastThreads
        mailboxQueue.async {
            let destinations = channels.map { channel in
                var threads = recent[channel.id] ?? []
                if let last = lastThreads[channel.id] {
                    let thread = threads.first { $0.id == last } ?? TransferThread(id: last, title: "Last opened thread")
                    threads.removeAll { $0.id == last }
                    threads.insert(thread, at: 0)
                }
                return TransferDestination(id: channel.id, name: channel.displayName, team: channel.teamDisplayName,
                                           latestThread: threads.first?.id, latestThreadTitle: threads.first?.title,
                                           slug: channel.name, threads: Array(threads.prefix(20)))
            }
            try? TransferMailbox.writeDirectory(TransferDirectory(accountID: account, unread: count, destinations: destinations))
            let jobs = Self.pendingSubmissions()
            guard !jobs.isEmpty else { return }
            Task { @MainActor in
                for id in jobs where store.localAccount == account { await self.deliver(id) }
            }
        }
        #endif
    }

    func clear(account: String) {
        #if os(macOS)
        WorkspaceWindows.shared.clear()
        showShare = false
        shareFiles = []
        NSApp.dockTile.badgeLabel = nil
        statusItem?.button?.title = ""
        #else
        badge = 0
        UNUserNotificationCenter.current().setBadgeCount(0)
        #endif
        authorizedAccount = nil
        offered = []
        pendingActions = []
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        searchIndex.clear()
        #if os(macOS)
        // Wait for any publication for the old account before erasing its shared directory.
        mailboxQueue.sync {
            if let dir = try? TransferMailbox.root, FileManager.default.fileExists(atPath: dir.path) {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        #endif
    }

    func removeChannelFromIndex(_ channel: String, account: String) {
        searchIndex.remove(channelID: channel, account: account)
    }

    func index(_ posts: [MMPost], in store: ChatStore) {
        guard let account = store.user?.id else { return }
        searchIndex.index(posts, channels: store.channels, account: account)
    }

    func indexAttachment(id: String, name: String, text: String, channel: String, post: String, account: String) {
        guard store?.user?.id == account else { return }
        let attributes = CSSearchableItemAttributeSet(contentType: .pdf)
        attributes.title = name; attributes.textContent = text; attributes.contentDescription = String(text.prefix(200))
        let key = "mflow://file/" + channel + "/" + post + "/" + id
        CSSearchableIndex.default().indexSearchableItems([CSSearchableItem(uniqueIdentifier: key, domainIdentifier: account + "." + channel,
                                                        attributeSet: attributes)], completionHandler: nil)
    }

    func removeIndex(for post: MMPost) {
        searchIndex.remove(post)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [post.id])
    }

    func notify(pending: [MMPost], store: ChatStore) async {
        guard store.inbox.settings.notificationsEnabled, !pending.isEmpty, let me = store.user, let account = store.localAccount else { return }
        #if os(macOS)
        let focus = await MFlowFocusFilter.activeMode(fallback: store.inbox.settings.focusMode)
        #else
        // iOS has no MFlow Focus filter; the system Focus silences notifications there.
        let focus = store.inbox.settings.focusMode
        #endif
        for post in pending {
            guard let channel = store.channel(withID: post.channelID), !offered.contains(post.id),
                  store.inbox.shouldNotify(post, in: channel, user: me) else { continue }
            let direct = channel.isDM
            if focus == .directOnly && !direct { continue }
            let root = store.inbox.isFollowing(thread: post.rootID) ? post.rootID : ""
            let key = root.isEmpty ? channel.id : "thread-" + root
            let item = store.inbox.items.first { $0.id == key }
            let content = UNMutableNotificationContent()
            content.categoryIdentifier = post.files.isEmpty ? "message" : "attachment"
            content.threadIdentifier = key
            content.targetContentIdentifier = (direct ? "direct." : "channel.") + key
            content.title = focus == .hideText ? "MFlow" : (item?.title ?? channel.workspaceTitle)
            content.body = focus == .hideText ? "New message" : (post.message.isEmpty ? (post.files.first?.name ?? "New attachment") : post.message)
            content.userInfo = ["account": account, "item": key, "channel": post.channelID, "post": post.id,
                                "root": post.rootID, "file": post.files.first?.id ?? ""]
            if focus != .hideText, let file = post.files.first,
               let imageURL = await store.attachments.notificationImage(for: file),
               let attachment = try? UNNotificationAttachment(identifier: file.id, url: imageURL) { content.attachments = [attachment] }
            guard store.inbox.settings.notificationsEnabled, store.localAccount == account else { return }
            guard !offered.contains(post.id) else { continue }
            offered.insert(post.id)
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: post.id, content: content, trigger: nil))
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let data = response.notification.request.content.userInfo.compactMapValues { $0 as? String }
        await handleNotification(account: data["account"], itemID: data["item"], channel: data["channel"],
                                 post: data["post"], root: data["root"], file: data["file"], action: response.actionIdentifier,
                                 text: (response as? UNTextInputNotificationResponse)?.userText)
    }

    private func handleNotification(account: String?, itemID: String?, channel: String?, post: String?,
                                    root: String?, file: String?, action: String, text: String?) async {
        guard let account, let channel, let post else { return }
        let request = NotificationAction(account: account, item: itemID, channel: channel, post: post,
                                         root: root, file: file, action: action, text: text)
        guard let store, store.user != nil, !store.channels.isEmpty else {
            pendingActions.append(request)
            openInbox?()
            return
        }
        await perform(request, in: store)
    }

    private func perform(_ request: NotificationAction, in store: ChatStore) async {
        guard store.localAccount == request.account, store.channels.contains(where: { $0.id == request.channel }) else { return }
        let root = request.root.flatMap { $0.isEmpty ? nil : $0 }
        switch request.action {
        case "reply":
            guard let text = request.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            do { _ = try await store.post(text: text, channelID: request.channel, rootID: root) }
            catch is BroadcastCancelled { return }
            catch { store.showError(error) }
        case "read":
            if let item = store.inbox.items.first(where: { $0.id == request.item }) { await store.inbox.markRead(item) }
            else if let channel = store.channel(withID: request.channel) {
                let thread = root.flatMap { store.inbox.snapshot.threads[$0] }
                _ = await store.inbox.markRead(channel: channel, rootID: thread?.id, through: thread?.lastReplyAt ?? channel.lastPostAt)
            }
        case "preview":
            if let file = request.file, !file.isEmpty { reveal(.file(channelID: request.channel, postID: request.post, fileID: file)) }
        default:
            if let root { reveal(.thread(channelID: request.channel, rootID: root)) }
            else { reveal(.message(channelID: request.channel, postID: request.post)) }
        }
    }

    #if os(macOS)
    @objc private func submissionArrived(_ note: Notification) {
        if let raw = note.object as? String, let id = UUID(uuidString: raw) { Task { await deliver(id) } }
    }
    private nonisolated static func pendingSubmissions() -> [UUID] {
        guard let root = try? TransferMailbox.root, let folders = try? FileManager.default.contentsOfDirectory(at: root,
              includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        var jobs: [UUID] = []
        for folder in folders {
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            if FileManager.default.fileExists(atPath: folder.appending(path: "request.json").path) {
                if !FileManager.default.fileExists(atPath: folder.appending(path: "result.json").path) { jobs.append(id) }
            }
            else if let mtime = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                    mtime < Date.now.addingTimeInterval(-86400) { try? FileManager.default.removeItem(at: folder) }
        }
        return jobs
    }

    func deliver(_ id: UUID) async {
        guard let store, let account = store.localAccount, !store.channels.isEmpty, processing.insert(id).inserted else { return }
        defer { processing.remove(id) }
        guard let folder = try? TransferMailbox.jobFolder(id),
              !FileManager.default.fileExists(atPath: folder.appending(path: "result.json").path),
              let bytes = try? Data(contentsOf: folder.appending(path: "request.json")),
              let job = try? JSONDecoder().decode(TransferJob.self, from: bytes), job.id == id else { return }
        let key = "transfer-" + id.uuidString
        defer { store.attachments.removeStaged(store.attachments.staged(for: key), for: key) }
        do {
            guard job.accountID == account, store.channels.contains(where: { $0.id == job.destination }) else {
                throw TransferFailure("This conversation is unavailable under the current account.")
            }
            let marker = folder.appending(path: "delivering")
            if FileManager.default.fileExists(atPath: marker.path) {
                if let entry = store.queuedMessages.first(where: { $0.id == job.id.uuidString }) {
                    try TransferMailbox.finish(job, receipt: .init(success: entry.failure == nil, message: entry.failure ?? "Queued for delivery"))
                    return
                }
                throw TransferFailure("Delivery was interrupted. Check the conversation before retrying.")
            }
            try Data().write(to: marker, options: .withoutOverwriting)
            let files = try TransferMailbox.attachments(for: job)
            try await store.attachments.stage(urls: files, for: key)
            guard store.localAccount == account else { throw CancellationError() }
            let post = try await store.submit(text: job.message, channelID: job.destination, rootID: job.thread, key: key, id: id.uuidString)
            try TransferMailbox.finish(job, receipt: .init(success: true, message: post.id == post.pendingPostID ? "Queued for delivery" : "Posted to Mattermost"))
        } catch {
            try? TransferMailbox.finish(job, receipt: .init(success: false, message: error.localizedDescription))
            store.showError(error)
        }
    }

    #endif

    func handle(_ url: URL) {
        #if os(macOS)
        if url.isFileURL { presentShare([url]); return }
        #endif
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme == "mflow",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return }
        let values = parts.path.split(separator: "/").map(String.init)
        switch (parts.host, values.count) {
        #if os(macOS)
        case ("deliver", 1): if let id = UUID(uuidString: values[0]) { Task { await deliver(id) } }
        #endif
        case ("channel", 1): reveal(.channel(values[0]))
        case ("message", 2): reveal(.message(channelID: values[0], postID: values[1]))
        case ("thread", 2): reveal(.thread(channelID: values[0], rootID: values[1]))
        case ("file", 3): reveal(.file(channelID: values[0], postID: values[1], fileID: values[2]))
        default: break
        }
    }
    #if os(macOS)
    func presentShare(_ urls: [URL]) {
        for url in urls where url.isFileURL && !shareFiles.contains(url) { shareFiles.append(url) }
        showShare = !shareFiles.isEmpty
        openInbox?()
        NSApp.activate()
    }
    #endif
}

/// Spotlight submissions and their fingerprints share one serial order, including removals.
private final class WorkspacePostIndex: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MFlow.post-index", qos: .utility)
    private var indexContents: [String: Int] = [:]

    func clear() {
        queue.sync {
            indexContents = [:]
            CSSearchableIndex.default().deleteAllSearchableItems(completionHandler: nil)
        }
    }

    func remove(channelID channel: String, account: String) {
        queue.async { [self] in
            CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [account + "." + channel], completionHandler: nil)
            let prefix = "mflow://message/" + channel + "/"
            indexContents = indexContents.filter { !$0.key.hasPrefix(prefix) }
        }
    }

    func remove(_ post: MMPost) {
        queue.async { [self] in
            let key = "mflow://message/" + post.channelID + "/" + post.id
            let fileKeys = post.fileIDs.map { "mflow://file/" + post.channelID + "/" + post.id + "/" + $0 }
            indexContents.removeValue(forKey: key)
            CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [key] + fileKeys, completionHandler: nil)
        }
    }

    func index(_ posts: [MMPost], channels: [MMChannel], account: String) {
        queue.async { [self] in
            var entries = [CSSearchableItem]()
            var names: [String: String] = [:]
            for post in posts {
                let key = "mflow://message/" + post.channelID + "/" + post.id
                let fingerprint = post.hashValue
                guard indexContents[key] != fingerprint else { continue }
                indexContents[key] = fingerprint
                if names[post.channelID] == nil { names[post.channelID] = channels.first { $0.id == post.channelID }?.displayName ?? "Mattermost" }
                let attributes = CSSearchableItemAttributeSet(contentType: .text)
                attributes.title = (names[post.channelID] ?? "Mattermost") + " · " + String(post.message.prefix(90))
                attributes.contentDescription = post.message
                attributes.textContent = post.message
                attributes.contentCreationDate = post.createdAt
                entries.append(CSSearchableItem(uniqueIdentifier: key, domainIdentifier: account + "." + post.channelID, attributeSet: attributes))
            }
            if !entries.isEmpty { CSSearchableIndex.default().indexSearchableItems(entries, completionHandler: nil) }
        }
    }
}
