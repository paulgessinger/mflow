import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MFlowCore

final class ProfileImageTests: XCTestCase {
    private func client() throws -> MattermostClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageFixture.self]
        return try MattermostClient(server: URL(string: "https://fixture.invalid")!, token: "fixture", configuration: configuration)
    }

    func testPictureIsKnownFromTheUserRecord() throws {
        let decoder = JSONDecoder()
        let plain = try decoder.decode(MMUser.self, from: Data(#"{"id":"a","username":"a"}"#.utf8))
        let never = try decoder.decode(MMUser.self, from: Data(#"{"id":"a","username":"a","last_picture_update":0}"#.utf8))
        let uploaded = try decoder.decode(MMUser.self, from: Data(#"{"id":"a","username":"a","last_picture_update":1700000000000}"#.utf8))
        XCTAssertFalse(plain.hasProfilePicture)
        XCTAssertFalse(never.hasProfilePicture)
        XCTAssertTrue(uploaded.hasProfilePicture)
        XCTAssertEqual(uploaded.pictureVersion, 1_700_000_000_000)
    }

    func testImagesAreFetchedWithTheSessionAndAMissingTeamIconIsNotAnError() async throws {
        let client = try client()
        let picture = try await client.profileImage(userID: "reader")
        XCTAssertEqual(picture, Data([1, 2, 3]))
        let icon = try await client.teamIcon(teamID: "withicon")
        XCTAssertEqual(icon, Data([4, 5]))
        let missing = try await client.teamIcon(teamID: "plain")
        XCTAssertNil(missing)
        do {
            _ = try await client.teamIcon(teamID: "broken")
            XCTFail("A server failure is not the same as a team without an icon")
        } catch let error as MattermostError {
            guard case .http(status: 500, message: _) = error else { return XCTFail("Unexpected error \(error)") }
        }
    }
}

private final class ImageFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture" else {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired)); return
        }
        let (status, bytes): (Int, [UInt8]) = switch url.path {
        case "/api/v4/users/reader/image": (200, [1, 2, 3])
        case "/api/v4/teams/withicon/image": (200, [4, 5])
        case "/api/v4/teams/plain/image": (404, [])
        default: (500, [])
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(bytes))
        client?.urlProtocolDidFinishLoading(self)
    }
}
