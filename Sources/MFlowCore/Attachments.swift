import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct MMFile: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let size: Int64
    public let mimeType: String
    public let fileExtension: String
    public let postID: String?
    public let userID: String?
    public let channelID: String?
    public let createdAt: Date?
    public let width: Int?
    public let height: Int?

    public var isPDF: Bool { mimeType.lowercased() == "application/pdf" || fileExtension.lowercased() == "pdf" }
    public var isImage: Bool { mimeType.lowercased().hasPrefix("image/") }

    /// Reserve space for an inline image before its preview arrives.
    public var imageAspectRatio: Double? {
        guard isImage, let width, let height, width > 0, height > 0 else { return nil }
        return Double(width) / Double(height)
    }

    enum CodingKeys: String, CodingKey {
        case id, name, size, width, height, mimeType = "mime_type", fileExtension = "extension"
        case postID = "post_id", userID = "user_id", channelID = "channel_id", createdAt = "create_at"
    }

    public init(id: String, name: String, size: Int64, mimeType: String, fileExtension: String,
                postID: String? = nil, userID: String? = nil, channelID: String? = nil, createdAt: Date? = nil,
                width: Int? = nil, height: Int? = nil) {
        self.id = id
        self.name = name
        self.size = size
        self.mimeType = mimeType
        self.fileExtension = fileExtension
        self.postID = postID
        self.userID = userID
        self.channelID = channelID
        self.createdAt = createdAt
        self.width = width
        self.height = height
    }
}

extension MattermostClient {
    public func fileInfo(_ id: String) async throws -> MMFile {
        try await get(["files", id, "info"])
    }

    public static let fileSearchPageSize = 60

    public func searchFiles(_ terms: String, page: Int = 0) async throws -> [MMFile] {
        struct Search: Encodable { let terms: String; let page: Int; let per_page = MattermostClient.fileSearchPageSize }
        struct Result: Decodable { let order: [String]; let file_infos: [String: MMFile] }
        let bytes = try await request(["files", "search"], method: "POST",
                                      body: JSONEncoder().encode(Search(terms: terms, page: page)))
        let result = try decode(Result.self, from: bytes)
        return result.order.compactMap { result.file_infos[$0] }
    }

    /// Transfer straight to disk. The caller owns the destination directory.
    /// Foundation on Linux has no task creation callback, so `onTaskCreated` is never called there.
    public func downloadFile(_ id: String, to destination: URL,
                             onTaskCreated: (@Sendable (URLSessionTask) -> Void)? = nil) async throws {
        try await download(["files", id], to: destination, accept: "*/*", onTaskCreated: onTaskCreated)
    }

    public func downloadPreview(_ id: String, to destination: URL) async throws {
        try await download(["files", id, "preview"], to: destination, accept: "image/*", onTaskCreated: nil)
    }

    public func downloadThumbnail(_ id: String, to destination: URL) async throws {
        try await download(["files", id, "thumbnail"], to: destination, accept: "image/*", onTaskCreated: nil)
    }

    private func download(_ path: [String], to destination: URL, accept: String,
                          onTaskCreated: (@Sendable (URLSessionTask) -> Void)?) async throws {
        var request = try authenticatedRequest(path)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let (temp, response) = try await session.download(for: request, delegate: RefuseRedirects(onTaskCreated: onTaskCreated))
        defer { try? FileManager.default.removeItem(at: temp) }
        try validate(response)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    public func uploadFile(_ localURL: URL, in channelID: String) async throws -> [MMFile] {
        // Mattermost v11.7's simple upload endpoint accepts the raw file and URL-encoded metadata.
        // URLSession streams it from disk, including multi-gigabyte binaries.
        var request = try authenticatedRequest(["files"], query: [
            URLQueryItem(name: "channel_id", value: channelID),
            URLQueryItem(name: "filename", value: localURL.lastPathComponent)
        ], method: "POST")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.upload(for: request, fromFile: localURL)
        try validate(response, data: data)
        struct Upload: Decodable { let file_infos: [MMFile] }
        let files = try decode(Upload.self, from: data).file_infos
        guard !files.isEmpty else { throw MattermostError.invalidResponse }
        return files
    }
}
