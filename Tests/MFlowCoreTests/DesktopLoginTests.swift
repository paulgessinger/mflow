import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MFlowCore

final class DesktopLoginTests: XCTestCase {
    private let server = URL(string: "https://chat.example.org")!

    func testServerOriginAndProvider() {
        XCTAssertEqual(DesktopLogin.serverURL(" Chat.Example.org/ "), server)
        XCTAssertEqual(DesktopLogin.serverURL("https://chat.example.org:443"), server)
        for invalid in ["", "http://example.org", "https://", "user@example.org", "host/path",
                        "example.org?x", "example.org#login", "example.org:8443", "bad host"] {
            XCTAssertNil(DesktopLogin.serverURL(invalid), invalid)
        }
        let login = DesktopLogin(server: server, provider: .openid)
        XCTAssertEqual(login.browserURL.path, "/oauth/openid/login")
    }

    func testDiscoveryUsesPublicConfigAndServerLabels() async throws {
        let options = try await DesktopLogin.providers(for: server) { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.absoluteString, "https://chat.example.org/api/v4/config/client?format=old")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            let data = try JSONEncoder().encode([
                "EnableSignUpWithGitLab": "true", "GitLabButtonText": " Team SSO ",
                "EnableSignUpWithGoogle": "false", "EnableSignUpWithOpenId": "true",
                "OpenIdButtonText": "  ", "EnableSignUpWithOffice365": "true", "EnableSaml": "true"
            ])
            return (data, HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200,
                                         httpVersion: nil, headerFields: nil)!)
        }
        XCTAssertEqual(options.map(\.provider), [.gitlab, .openid, .office365])
        XCTAssertEqual(options.map(\.label), ["Team SSO", "OpenID Connect", "Microsoft 365"])
        XCTAssertEqual(DesktopLogin.Option.enabled(in: ["EnableSignUpWithGoogle": "true"]).map(\.provider), [.google])
        XCTAssertTrue(DesktopLogin.Option.enabled(in: ["EnableSaml": "true"]).isEmpty)
    }

    func testDiscoveryRejectsErrorsMalformedConfigAndForeignResponses() async throws {
        for (status, foreign, body) in [(403, false, "{}"), (200, false, "not JSON"), (200, true, "{}")] {
            do {
                _ = try await DesktopLogin.providers(for: server) { request in
                    let url = try XCTUnwrap(foreign ? URL(string: "https://example.org") : request.url)
                    return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
                XCTFail("Accepted an invalid configuration response")
            } catch {}
        }
    }

    private func nonce(_ login: DesktopLogin) throws -> String {
        let components = try XCTUnwrap(URLComponents(url: login.browserURL, resolvingAgainstBaseURL: false))
        return try XCTUnwrap(components.queryItems?.first { $0.name == "desktop_token" }?.value)
    }

    private func callback(_ login: DesktopLogin) throws -> URL {
        try XCTUnwrap(URL(string: "mattermost://chat.example.org/login/desktop?client_token=\(nonce(login))&server_token=one-use"))
    }

    func testGitLabLoginStartsWithFreshDesktopNonce() throws {
        let first = DesktopLogin(server: server, provider: .gitlab)
        XCTAssertEqual(first.browserURL.scheme, "https")
        XCTAssertEqual(first.browserURL.host, "chat.example.org")
        XCTAssertEqual(first.browserURL.path, "/oauth/gitlab/login")
        let token = try nonce(first)
        XCTAssertEqual(token.count, 64)
        XCTAssertTrue(token.allSatisfy(\.isHexDigit))
        XCTAssertNotEqual(token, try nonce(DesktopLogin(server: server, provider: .gitlab)))
    }

    func testExchangeConsumesCallbackAndReturnsMattermostSession() async throws {
        let login = DesktopLogin(server: server, provider: .gitlab) { request in
            XCTAssertEqual(request.url?.absoluteString, "https://chat.example.org/api/v4/users/login/desktop_token")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let body = try XCTUnwrap(request.httpBody)
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body), ["token": "one-use"])
            return HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                                   headerFields: ["token": "session-value"])!
        }
        let callback = try callback(login)
        let session = try await login.exchange(callback: callback)
        XCTAssertEqual(session, "session-value")
        do {
            _ = try await login.exchange(callback: callback)
            XCTFail("The same callback was exchanged twice")
        } catch {}
    }

    func testUnrelatedOrAmbiguousCallbacksAreRejectedBeforeExchange() async throws {
        let mutations: [(inout URLComponents) -> Void] = [
            { $0.scheme = "https" },
            { $0.host = "example.org" },
            { $0.user = "someone" },
            { $0.port = 9443 },
            { $0.path = "/login" },
            { $0.fragment = "fragment" },
            { $0.queryItems?[0].value = "other-attempt" },
            { $0.queryItems?.append(URLQueryItem(name: "client_token", value: "duplicate")) },
            { $0.queryItems?.append(URLQueryItem(name: "server_token", value: "duplicate")) },
            { $0.queryItems?.removeLast() },
            { $0.queryItems?[1].value = "" },
        ]
        for (index, mutate) in mutations.enumerated() {
            let login = DesktopLogin(server: server, provider: .gitlab) { _ in
                XCTFail("Unexpected HTTP call for callback variation \(index)")
                throw URLError(.badURL)
            }
            var parts = try XCTUnwrap(URLComponents(url: callback(login), resolvingAgainstBaseURL: false))
            mutate(&parts)
            let url = try XCTUnwrap(parts.url)
            do {
                _ = try await login.exchange(callback: url)
                XCTFail("Accepted callback variation \(index)")
            } catch {}
        }
    }

    func testRejectsUnsuccessfulExchangeMissingHeaderOrUnexpectedOrigin() async throws {
        let endpoint = server.appendingPathComponent("api/v4/users/login/desktop_token")
        for (url, status, headers): (URL, Int, [String: String]) in [
            (endpoint, 403, ["Token": "discard"]),
            (endpoint, 307, ["Location": "https://example.org"]),
            (endpoint, 200, [:]),
            (URL(string: "https://example.org")!, 200, ["Token": "discard"]),
        ] {
            let login = DesktopLogin(server: server, provider: .gitlab) { _ in
                HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
            }
            do {
                _ = try await login.exchange(callback: callback(login))
                XCTFail("Unexpected session for HTTP \(status) at \(url)")
            } catch {}
        }
    }
}
