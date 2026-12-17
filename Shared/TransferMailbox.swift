import Foundation
import Security

/// Data exchanged between the signed app, its share extension and command-line helper.
/// The shared container carries files and user-approved send requests, never the session token.
struct TransferThread: Codable, Hashable, Identifiable { let id: String; let title: String }

struct TransferDestination: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let team: String?
    let latestThread: String?
    let latestThreadTitle: String?
    var slug: String?
    var threads: [TransferThread]?

    func matches(_ value: String) -> Bool {
        let term = value.hasPrefix("#") ? String(value.dropFirst()) : value
        return id == term || [name, slug].compactMap { $0 }.contains { $0.caseInsensitiveCompare(term) == .orderedSame }
    }
}

struct TransferDirectory: Codable {
    let accountID: String
    let unread: Int
    let destinations: [TransferDestination]
}

struct TransferJob: Codable {
    let id: UUID
    let accountID: String
    let destination: String
    let thread: String?
    let message: String
    let names: [String]
}

struct TransferReceipt: Codable { let success: Bool; let message: String }

enum TransferMailbox {
    /// The group follows the signing team and bundle ID, so each target reads it from its own entitlements.
    static let group: String? = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return nil }
        return (SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) as? [String])?.first
        #else
        return nil
        #endif
    }()

    static var root: URL {
        get throws {
            guard let group, let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
                throw TransferFailure("MFlow’s shared container could not be opened.")
            }
            return groupURL.appending(path: "Transfers")
        }
    }

    static func directory() throws -> TransferDirectory {
        let file = try root.appending(path: "directory.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw TransferFailure("Open MFlow and sign in before sending.")
        }
        return try JSONDecoder().decode(TransferDirectory.self, from: Data(contentsOf: file))
    }

    static func writeDirectory(_ directory: TransferDirectory) throws {
        let folder = try root
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "directory.json")
        let data = try JSONEncoder().encode(directory)
        if (try? Data(contentsOf: url)) != data { try data.write(to: url, options: .atomic) }
    }

    static func submit(files: [URL], directory: TransferDirectory, channel: TransferDestination,
                       thread: String?, message: String, in workspace: URL? = nil) throws -> UUID {
        guard !files.isEmpty || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TransferFailure("Choose a file or enter a message.")
        }
        let id = UUID()
        let folder = try jobFolder(id, in: workspace)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            var names: [String] = []
            for (index, url) in files.enumerated() {
                guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw TransferFailure("Choose regular files to send.")
                }
                let subfolder = folder.appending(path: String(index))
                try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
                let name = url.lastPathComponent
                try FileManager.default.copyItem(at: url.resolvingSymlinksInPath(), to: subfolder.appending(component: name))
                names.append(name)
            }
            let job = TransferJob(id: id, accountID: directory.accountID, destination: channel.id,
                                  thread: thread, message: message, names: names)
            try JSONEncoder().encode(job).write(to: folder.appending(path: "request.json"), options: .atomic)
            return id
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
    }

    static func jobFolder(_ id: UUID, in workspace: URL? = nil) throws -> URL {
        try (workspace ?? root).appending(path: id.uuidString)
    }

    static func attachments(for job: TransferJob, in workspace: URL? = nil) throws -> [URL] {
        let folder = try jobFolder(job.id, in: workspace)
        return try job.names.enumerated().map { index, name in
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
                throw TransferFailure("Invalid attachment name.")
            }
            let url = folder.appending(path: String(index)).appending(component: name)
            guard url.resolvingSymlinksInPath().path.hasPrefix(folder.resolvingSymlinksInPath().path + "/") else {
                throw TransferFailure("Invalid attachment location.")
            }
            return url
        }
    }

    static func finish(_ job: TransferJob, receipt: TransferReceipt, in workspace: URL? = nil) throws {
        let folder = try jobFolder(job.id, in: workspace)
        try JSONEncoder().encode(receipt).write(to: folder.appending(path: "result.json"), options: .atomic)
        for index in job.names.indices { try? FileManager.default.removeItem(at: folder.appending(path: String(index))) }
        try? FileManager.default.removeItem(at: folder.appending(path: "request.json"))
    }
}

struct TransferFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
