#if os(Linux)
import Foundation
import FoundationNetworking
import Glibc
import XCTest
@testable import MFlowCore

/// Exercises real connections, because Foundation's networking on Linux differs from Apple's.
final class LinuxNetworkTests: XCTestCase {
    private static let bearer = "Bearer fixture"

    private func request(_ server: LoopbackServer, scheme: String, path: String = "/") -> URLRequest {
        var request = URLRequest(url: URL(string: "\(scheme)://127.0.0.1:\(server.port)\(path)")!, timeoutInterval: 5)
        request.setValue(Self.bearer, forHTTPHeaderField: "Authorization")
        return request
    }

    private func connect(_ server: LoopbackServer) -> MMLiveConnection {
        let socket = CurlWebSocket(request: request(server, scheme: "ws"), maximumMessageSize: 1 << 20)
        socket.resume()
        return MMLiveConnection(task: socket)
    }

    private static func event(_ name: String, padding: Int = 0) -> Data {
        Data(#"{"event":"\#(name)","data":{"post":"\#(String(repeating: "μ", count: padding))"}}"#.utf8)
    }

    func testMessagesSurviveNetworkAndFrameBoundaries() async throws {
        let server = try LoopbackServer { peer in
            XCTAssertTrue(peer.readHead().contains("Authorization: \(Self.bearer)"))
            peer.acceptWebSocket()
            // Larger than any single read, with two-byte characters on every possible boundary.
            peer.write(LoopbackServer.frame(Self.event("large", padding: 100_000)))
            // A short message whose header, text and multibyte characters arrive a few bytes at a time.
            let trickle = LoopbackServer.frame(Self.event("trickle", padding: 20))
            for start in stride(from: 0, to: trickle.count, by: 7) {
                peer.write(trickle[start..<min(start + 7, trickle.count)])
                usleep(2000)
            }
            // A fragmented message interrupted by a ping.
            let fragmented = Self.event("fragmented", padding: 50)
            peer.write(LoopbackServer.frame(fragmented[..<61], final: false))
            peer.write(LoopbackServer.frame(Data("now".utf8), opcode: 9))
            peer.write(LoopbackServer.frame(fragmented[61...], opcode: 0))
            let pong = peer.readFrame()
            XCTAssertEqual(pong.opcode, 10)
            XCTAssertEqual(pong.payload, Data("now".utf8))
            peer.write(LoopbackServer.frame(Self.event("after pong")))
            _ = peer.readFrame()
        }
        let live = connect(server)
        // The connection skips incomplete JSON, so a damaged message would be missing here.
        for name in ["large", "trickle", "fragmented", "after pong"] {
            let event = try await live.receive()
            XCTAssertEqual(event.event, name)
        }
        live.close()
        server.waitUntilFinished()
    }

    func testTypingAndServerClose() async throws {
        let server = try LoopbackServer { peer in
            _ = peer.readHead()
            peer.acceptWebSocket()
            let typing = peer.readFrame()
            XCTAssertEqual(typing.opcode, 1)
            let action = try? JSONSerialization.jsonObject(with: typing.payload) as? [String: Any]
            XCTAssertEqual(action?["action"] as? String, "user_typing")
            XCTAssertEqual(action?["data"] as? [String: String], ["channel_id": "channel", "parent_id": "root"])
            peer.write(LoopbackServer.frame(Data([0x03, 0xE9]), opcode: 8))
            let reply = peer.readFrame()
            XCTAssertEqual(reply.opcode, 8)
            XCTAssertEqual(reply.payload, Data([0x03, 0xE9]))
        }
        let live = connect(server)
        try await live.typing(channelID: "channel", rootID: "root")
        do { _ = try await live.receive(); XCTFail("Expected the connection to end") }
        catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        server.waitUntilFinished()
    }

    func testClosingReleasesAWaitingReceiver() async throws {
        let server = try LoopbackServer { peer in
            _ = peer.readHead()
            peer.acceptWebSocket()
            peer.write(LoopbackServer.frame(Self.event("hello")))
            let goodbye = peer.readFrame()
            XCTAssertEqual(goodbye.opcode, 8)
            XCTAssertEqual(goodbye.payload, Data([0x03, 0xE9]))
        }
        let live = connect(server)
        _ = try await live.receive()
        async let waiting = live.receive()
        try await Task.sleep(for: .milliseconds(100))
        live.close()
        do { _ = try await waiting; XCTFail("Expected the receiver to be released") }
        catch let error as URLError { XCTAssertEqual(error.code, .cancelled) }
        server.waitUntilFinished()
    }

    func testOversizedMessageEndsTheConnection() async throws {
        let server = try LoopbackServer { peer in
            _ = peer.readHead()
            peer.acceptWebSocket()
            peer.write(LoopbackServer.frame(Data(count: (1 << 20) + 1)))
        }
        do { _ = try await connect(server).receive(); XCTFail("Expected the size limit to apply") }
        catch let error as URLError { XCTAssertEqual(error.code, .dataLengthExceedsMaximum) }
    }

    func testUnreachableServerCountsAsOffline() async throws {
        let server = try LoopbackServer { _ in }
        server.stop()
        do { _ = try await connect(server).receive(); XCTFail("Expected no connection") }
        catch let error as URLError { XCTAssertEqual(error.code, .cannotConnectToHost) }
    }

    func testRedirectsNeverCarryTheTokenElsewhere() async throws {
        let elsewhere = try LoopbackServer { peer in
            XCTFail("A redirect was followed: \(peer.readHead())")
        }
        let server = try LoopbackServer(connections: 4) { peer in
            _ = peer.readHead()
            peer.write(Data("HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:\(elsewhere.port)/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        }
        let session = URLSession(configuration: .ephemeral, delegate: RefuseRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try Data("upload".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var post = request(server, scheme: "http")
        post.httpMethod = "POST"

        let loaded = try await session.data(for: request(server, scheme: "http")).1
        let downloaded = try await session.download(for: request(server, scheme: "http"), delegate: RefuseRedirects()).1
        let uploaded = try await session.upload(for: post, fromFile: file).1
        for response in [loaded, downloaded, uploaded] {
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 307)
        }
        do { _ = try await connect(server).receive(); XCTFail("Expected the handshake to fail") }
        catch let error as URLError { XCTAssertEqual(error.code, .badServerResponse) }
    }

    func testDownloadReachesDisk() async throws {
        let body = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let server = try LoopbackServer { peer in
            XCTAssertTrue(peer.readHead().contains("Authorization: \(Self.bearer)"))
            peer.write(Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body)
        }
        let session = URLSession(configuration: .ephemeral, delegate: RefuseRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (file, _) = try await session.download(for: request(server, scheme: "http"), delegate: RefuseRedirects())
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(try Data(contentsOf: file), body)
    }

    func testUploadStreamsTheWholeFile() async throws {
        let body = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let server = try LoopbackServer { peer in
            XCTAssertTrue(peer.readHead().contains("Content-Length: \(body.count)\r\n"))
            XCTAssertEqual(peer.read(body.count), body)
            peer.write(Data("HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        }
        let session = URLSession(configuration: .ephemeral, delegate: RefuseRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try body.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var post = request(server, scheme: "http")
        post.httpMethod = "POST"
        let (_, response) = try await session.upload(for: post, fromFile: file)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201)
        server.waitUntilFinished()
    }
}

/// Runs a scripted peer on a loopback port, one connection at a time.
private final class LoopbackServer: @unchecked Sendable {
    struct Peer {
        let descriptor: Int32

        func write(_ data: Data) {
            var rest = Array(data)[...]
            while !rest.isEmpty {
                let count = rest.withUnsafeBytes { Glibc.send(descriptor, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
                guard count > 0 else { return }
                rest = rest.dropFirst(count)
            }
        }

        func read(_ count: Int) -> Data {
            var bytes = [UInt8](repeating: 0, count: count)
            var filled = 0
            while filled < count {
                let received = bytes[filled...].withUnsafeMutableBytes { Glibc.recv(descriptor, $0.baseAddress, $0.count, 0) }
                guard received > 0 else { break }
                filled += received
            }
            return Data(bytes[..<filled])
        }

        func readHead() -> String {
            var head = Data()
            while !head.suffix(4).elementsEqual(Data("\r\n\r\n".utf8)) {
                let byte = read(1)
                guard !byte.isEmpty else { break }
                head.append(byte)
            }
            return String(decoding: head, as: UTF8.self)
        }

        func acceptWebSocket() {
            write(Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: fixture\r\n\r\n".utf8))
        }

        /// Reads a short masked frame, as sent by clients.
        func readFrame() -> (opcode: UInt8, payload: Data) {
            let head = read(2)
            guard head.count == 2 else { return (0, Data()) }
            var length = Int(head[1] & 127)
            if length == 126 { length = read(2).reduce(0) { $0 << 8 | Int($1) } }
            let mask = read(4)
            let masked = read(length)
            guard mask.count == 4 else { return (0, Data()) }
            return (head[0] & 15, Data(masked.enumerated().map { $1 ^ mask[$0 % 4] }))
        }
    }

    let port: UInt16
    private let listener: Int32
    private var stopped = false
    private let finished = DispatchSemaphore(value: 0)

    init(connections: Int = 1, script: @escaping @Sendable (Peer) -> Void) throws {
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, size) == 0 && listen(listener, 4) == 0 && getsockname(listener, $0, &size) == 0
            }
        }
        guard ready else { throw URLError(.cannotConnectToHost) }
        self.listener = listener
        port = UInt16(bigEndian: address.sin_port)
        let finished = finished
        Thread.detachNewThread {
            defer { finished.signal() }
            for _ in 0..<connections {
                let descriptor = accept(listener, nil, nil)
                guard descriptor >= 0 else { return }
                var limit = timeval(tv_sec: 5, tv_usec: 0)
                setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
                script(Peer(descriptor: descriptor))
                close(descriptor)
            }
        }
    }

    deinit { stop() }

    func stop() {
        guard !stopped else { return }
        stopped = true
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    func waitUntilFinished(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(finished.wait(timeout: .now() + 10), .success, "The server script did not finish", file: file, line: line)
    }

    static func frame(_ payload: Data, opcode: UInt8 = 1, final: Bool = true) -> Data {
        var head = Data([(final ? 0x80 : 0) | opcode])
        let count = payload.count
        switch count {
        case ..<126: head.append(UInt8(count))
        case ..<65536: head.append(contentsOf: [126, UInt8(count >> 8), UInt8(count & 255)])
        default:
            head.append(127)
            for shift in stride(from: 56, through: 0, by: -8) { head.append(UInt8(truncatingIfNeeded: count >> shift)) }
        }
        return head + payload
    }
}
#endif
