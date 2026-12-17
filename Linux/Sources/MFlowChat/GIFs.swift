import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A moving picture found on GIPHY.
package struct GIF: Hashable, Sendable {
    /// The address that goes into the message.
    package let address: URL
    package let title: String
    /// A smaller version for choosing.
    package let preview: URL
    /// Width divided by height.
    package let ratio: Double

    package init(address: URL, title: String, preview: URL, ratio: Double) {
        self.address = address
        self.title = title
        self.preview = preview
        self.ratio = ratio
    }

    /// How Mattermost's own apps write it.
    package var markdown: String { "![\(title.filter { !"[]\\\n".contains($0) })](\(address.absoluteString))" }

    /// Messages only show GIFs from these places, by the rules of the Mac app. Anything else stays a link, because
    /// fetching a picture tells its server that the message was read.
    package static func accepts(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              url.pathExtension.lowercased() == "gif", let host = url.host?.lowercased() else { return false }
        return ["media.tenor.com", "c.tenor.com", "i.giphy.com", "media.giphy.com", "media0.giphy.com", "media1.giphy.com",
                "media2.giphy.com", "media3.giphy.com", "media4.giphy.com"].contains(host)
    }
}

/// Finds and fetches GIFs, so that tests and the sample workspace can do without the network.
package protocol GIFSource: Sendable {
    /// Whether the server lets people look for GIFs.
    func isAvailable() async -> Bool
    /// What is popular when there are no words to look for.
    func find(_ words: String, from offset: Int) async throws -> [GIF]
    func data(_ url: URL) async throws -> Data
}

/// GIPHY's search with the key that the Mattermost server gives to its clients, as in Mattermost's own apps.
package actor GiphySource: GIFSource {
    private let server: URL
    private let token: String
    private let web = WebFetcher()
    private var settings: Task<String?, any Error>?

    package init(server: URL, token: String) {
        self.server = server
        self.token = token
    }

    private func key() async throws -> String? {
        let load = settings ?? Task { [server, token, web] in
            let address = server.appendingPathComponent("api/v4/config/client").appending(queryItems: [URLQueryItem(name: "format", value: "old")])
            var request = URLRequest(url: address)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            let values = try JSONSerialization.jsonObject(with: try await web.data(for: request, limit: 1 << 20)) as? [String: Any]
            guard values?["EnableGifPicker"] as? String == "true", let key = values?["GiphySdkKey"] as? String, !key.isEmpty else { return nil }
            return key
        }
        settings = load
        do { return try await load.value } catch { settings = nil; throw error }
    }

    package func isAvailable() async -> Bool { (try? await key()) != nil }

    package func find(_ words: String, from offset: Int) async throws -> [GIF] {
        guard let key = try await key() else { return [] }
        return try Self.decode(await web.data(for: URLRequest(url: Self.address(words, from: offset, key: key)), limit: 4 << 20))
    }

    static func address(_ words: String, from offset: Int, key: String) -> URL {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        var items = [URLQueryItem(name: "api_key", value: key), .init(name: "limit", value: "24"), .init(name: "offset", value: String(offset)), .init(name: "rating", value: "g")]
        // GIPHY refuses longer searches.
        if !words.isEmpty { items.append(.init(name: "q", value: String(words.prefix(50)))) }
        return URL(string: "https://api.giphy.com/v1/gifs/" + (words.isEmpty ? "trending" : "search"))!.appending(queryItems: items)
    }

    static func decode(_ data: Data) throws -> [GIF] {
        struct Answer: Decodable {
            struct Item: Decodable { let id: String; let title: String?; let images: [String: Image] }
            struct Image: Decodable { let url: String?; let width: String?; let height: String? }
            let data: [Item]
        }
        return try JSONDecoder().decode(Answer.self, from: data).data.compactMap { item in
            let small = item.images["fixed_width_downsampled"] ?? item.images["fixed_width"]
            guard item.id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }), !item.id.isEmpty,
                  let preview = small?.url.flatMap(URL.init(string:)), GIF.accepts(preview),
                  // GIPHY's own addresses also carry codes for counting views.
                  let address = URL(string: "https://media.giphy.com/media/\(item.id)/200.gif") else { return nil }
            let size = (Double(small?.width ?? "") ?? 0, Double(small?.height ?? "") ?? 0)
            return GIF(address: address, title: item.title.flatMap { $0.isEmpty ? nil : $0 } ?? "GIF", preview: preview,
                       ratio: size.0 > 0 && size.1 > 0 ? min(max(size.0 / size.1, 0.4), 4) : 1)
        }
    }

    package func data(_ url: URL) async throws -> Data {
        guard GIF.accepts(url) else { throw URLError(.unsupportedURL) }
        return try await web.data(for: URLRequest(url: url), limit: 8 << 20)
    }
}

/// Fetches from other servers than Mattermost: without cookies, without following redirects, and only up to a limit.
private final class WebFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Transfer {
        let limit: Int
        var data = Data()
        let finish: CheckedContinuation<Data, any Error>
    }
    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]
    private let configuration: URLSessionConfiguration = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 40
        return configuration
    }()
    private lazy var session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)

    func data(for request: URLRequest, limit: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { finish in
            lock.withLock {
                let task = session.dataTask(with: request)
                transfers[task.taskIdentifier] = Transfer(limit: limit, finish: finish)
                task.resume()
            }
        }
    }

    private func finish(_ task: URLSessionTask, _ result: Result<Data, any Error>) {
        lock.withLock { transfers.removeValue(forKey: task.taskIdentifier) }?.finish.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let isTooLarge = lock.withLock { () -> Bool in
            guard var transfer = transfers.removeValue(forKey: dataTask.taskIdentifier) else { return false }
            transfer.data.append(data)
            transfers[dataTask.taskIdentifier] = transfer
            return transfer.data.count > transfer.limit
        }
        if isTooLarge { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let data = lock.withLock { transfers[task.taskIdentifier]?.data } ?? Data()
        if let error { finish(task, .failure(error)) }
        else if (task.response as? HTTPURLResponse)?.statusCode == 200 { finish(task, .success(data)) }
        else { finish(task, .failure(URLError(.badServerResponse))) }
    }
}
