import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One attempt at Mattermost's desktop SSO handoff.
public actor DesktopLogin {
    public enum Provider: String, CaseIterable, Sendable {
        case gitlab, openid, google, office365
    }

    public struct Option: Equatable, Sendable {
        public let provider: Provider
        public let label: String

        public static let manual = Provider.allCases.map { Option($0) }

        private init(_ provider: Provider, label: String? = nil) {
            self.provider = provider
            let custom = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !custom.isEmpty {
                self.label = custom
            } else {
                self.label = switch provider {
                case .gitlab: "GitLab"
                case .openid: "OpenID Connect"
                case .google: "Google"
                case .office365: "Microsoft 365"
                }
            }
        }

        static func enabled(in config: [String: String]) -> [Option] {
            var options: [Option] = []
            if config["EnableSignUpWithGitLab"] == "true" {
                options.append(Option(.gitlab, label: config["GitLabButtonText"]))
            }
            if config["EnableSignUpWithOpenId"] == "true" {
                options.append(Option(.openid, label: config["OpenIdButtonText"]))
            }
            if config["EnableSignUpWithGoogle"] == "true" { options.append(Option(.google)) }
            if config["EnableSignUpWithOffice365"] == "true" { options.append(Option(.office365)) }
            return options
        }
    }

    public static func providers(for server: URL) async throws -> [Option] {
        try await providers(for: server, fetch: sendRequest)
    }

    static func providers(for server: URL, fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse)) async throws -> [Option] {
        guard serverURL(server.absoluteString) == server else { throw URLError(.badURL) }
        let endpoint = server.appendingPathComponent("api/v4/config/client")
            .appending(queryItems: [URLQueryItem(name: "format", value: "old")])
        var request = URLRequest(url: endpoint, timeoutInterval: 6)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await fetch(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == endpoint else {
            throw MattermostError.invalidResponse
        }
        return Option.enabled(in: try JSONDecoder().decode([String: String].self, from: data))
    }

    /// Desktop callbacks and workspace links use a root HTTPS origin.
    public static func serverURL(_ address: String) -> URL? {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains("%"),
              var parts = URLComponents(string: value.contains("://") ? value : "https://" + value),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", parts.port == nil || parts.port == 443 else { return nil }
        parts.scheme = "https"
        parts.host = host.lowercased()
        parts.port = nil
        parts.path = ""
        return parts.url
    }

    private let server: URL
    public static let callbackScheme = "mattermost"

    public nonisolated let browserURL: URL
    private let nonce: String
    private var awaitingCallback = true
    private let send: @Sendable (URLRequest) async throws -> URLResponse

    public init(server: URL, provider: Provider) {
        self.init(server: server, provider: provider) { request in try await Self.sendRequest(request).1 }
    }

    init(server: URL, provider: Provider, send: @escaping @Sendable (URLRequest) async throws -> URLResponse) {
        let nonce = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        self.server = server
        self.nonce = nonce
        self.send = send
        self.browserURL = server.appendingPathComponent("oauth/\(provider.rawValue)/login")
            .appending(queryItems: [URLQueryItem(name: "desktop_token", value: nonce)])
    }

    public func exchange(callback: URL) async throws -> String {
        guard awaitingCallback else { throw LoginError.invalidCallback }
        awaitingCallback = false
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == Self.callbackScheme,
              parts.host?.lowercased() == server.host,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              parts.percentEncodedPath == "/login/desktop" else {
            throw LoginError.invalidCallback
        }

        let items = parts.queryItems ?? []
        let clientTokens = items.filter { $0.name == "client_token" }
        let serverTokens = items.filter { $0.name == "server_token" }
        guard clientTokens.count == 1, clientTokens[0].value == nonce,
              serverTokens.count == 1, let serverToken = serverTokens[0].value,
              !serverToken.isEmpty else {
            throw LoginError.invalidCallback
        }

        let endpoint = server.appendingPathComponent("api/v4/users/login/desktop_token")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["token": serverToken])
        let response = try await send(request)
        guard let http = response as? HTTPURLResponse, http.url == endpoint else {
            throw MattermostError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else { throw LoginError.exchangeFailed(http.statusCode) }
        guard let token = http.value(forHTTPHeaderField: "Token"), !token.isEmpty,
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw MattermostError.invalidToken }
        return token
    }

    private static func sendRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: LoginRedirectPolicy(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }

    private final class LoginRedirectPolicy: NSObject, URLSessionTaskDelegate {
        // Keep discovery and the single-use token exchange on the selected server.
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private enum LoginError: LocalizedError {
        case invalidCallback
        case exchangeFailed(Int)

        var errorDescription: String? {
            switch self {
            case .invalidCallback:
                return "The browser response did not match this sign-in. Start a new sign-in."
            case .exchangeFailed(let status):
                return "Mattermost could not complete sign-in (HTTP \(status)). Start a new sign-in."
            }
        }
    }
}
