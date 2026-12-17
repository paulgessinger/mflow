#if os(Linux)
import CCurl
import Foundation
import FoundationNetworking
import Glibc
import Synchronization

/// The part of `URLSessionWebSocketTask` that live updates need, on top of libcurl.
///
/// Foundation's own task is unusable on Linux (checked with Swift 6.3.3). It delivers each
/// network read as a whole message, so longer events arrive in pieces, and it crashes when
/// a multibyte character falls on such a boundary.
final class CurlWebSocket: Sendable {
    private let worker: Worker

    init(request: URLRequest, maximumMessageSize: Int) {
        worker = Worker(request: request, maximumMessageSize: maximumMessageSize)
    }

    deinit { worker.close(.goingAway) }

    func resume() { worker.start() }

    /// Supports one caller at a time, like the live connection that owns it.
    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { worker.receive($0) }
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try await withCheckedThrowingContinuation { worker.send(message, $0) }
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        worker.close(closeCode)
    }
}

/// Owns the curl handle, which only its thread may touch. Other threads exchange messages
/// through the locked state and wake the thread with an event descriptor.
private final class Worker: Sendable {
    private typealias Message = URLSessionWebSocketTask.Message
    private struct Outgoing {
        let bytes: Data
        let flags: UInt32
        let sent: CheckedContinuation<Void, any Error>
    }
    private struct State {
        var started = false
        var incoming: [Message] = []
        var receivers: [CheckedContinuation<Message, any Error>] = []
        var outgoing: [Outgoing] = []
        var closing: URLSessionWebSocketTask.CloseCode?
        var failure: (any Error)?
    }

    private let request: URLRequest
    private let maximumMessageSize: Int
    private let state = Mutex(State())
    private let wakeup = mflow_event_descriptor()
    private static let initialized = curl_global_init(Int(CURL_GLOBAL_DEFAULT)) == CURLE_OK

    init(request: URLRequest, maximumMessageSize: Int) {
        self.request = request
        self.maximumMessageSize = maximumMessageSize
    }

    deinit { if wakeup >= 0 { Glibc.close(wakeup) } }

    func start() {
        let first = state.withLock { state in
            defer { state.started = true }
            return !state.started && state.failure == nil
        }
        guard first else { return }
        let thread = Thread { [self] in finish(run()) }
        thread.name = "MFlow live updates"
        thread.start()
    }

    func receive(_ receiver: CheckedContinuation<URLSessionWebSocketTask.Message, any Error>) {
        let ready: Result<Message, any Error>? = state.withLock {
            if !$0.incoming.isEmpty { return .success($0.incoming.removeFirst()) }
            if let failure = $0.failure { return .failure(failure) }
            $0.receivers.append(receiver)
            return nil
        }
        if let ready { receiver.resume(with: ready) }
    }

    func send(_ message: URLSessionWebSocketTask.Message, _ sent: CheckedContinuation<Void, any Error>) {
        let item = switch message {
        case .string(let text): Outgoing(bytes: Data(text.utf8), flags: UInt32(CURLWS_TEXT), sent: sent)
        case .data(let data): Outgoing(bytes: data, flags: UInt32(CURLWS_BINARY), sent: sent)
        @unknown default: Outgoing(bytes: Data(), flags: UInt32(CURLWS_BINARY), sent: sent)
        }
        let failure = state.withLock {
            if $0.failure == nil { $0.outgoing.append(item) }
            return $0.failure
        }
        if let failure { sent.resume(throwing: failure) } else { wake() }
    }

    /// Callers stop waiting at once. The thread says goodbye to the server on its way out.
    func close(_ code: URLSessionWebSocketTask.CloseCode) {
        state.withLock { if $0.closing == nil { $0.closing = code } }
        finish(URLError(.cancelled))
        wake()
    }

    private func wake() {
        var one: UInt64 = 1
        _ = write(wakeup, &one, MemoryLayout<UInt64>.size)
    }

    private func deliver(_ message: Message) {
        let receiver: CheckedContinuation<Message, any Error>? = state.withLock {
            guard $0.failure == nil else { return nil }
            if !$0.receivers.isEmpty { return $0.receivers.removeFirst() }
            $0.incoming.append(message)
            return nil
        }
        receiver?.resume(returning: message)
    }

    private func finish(_ error: any Error) {
        let (receivers, outgoing) = state.withLock { state in
            guard state.failure == nil else { return ([CheckedContinuation<Message, any Error>](), [Outgoing]()) }
            state.failure = error
            defer { state.receivers = []; state.outgoing = [] }
            return (state.receivers, state.outgoing)
        }
        for receiver in receivers { receiver.resume(throwing: error) }
        for item in outgoing { item.sent.resume(throwing: error) }
    }

    // MARK: - Connection thread

    private var closing: URLSessionWebSocketTask.CloseCode? { state.withLock { $0.closing } }

    /// Connects, then relays messages until either side ends the connection.
    private func run() -> any Error {
        guard Self.initialized, wakeup >= 0, let url = request.url, let curl = curl_easy_init() else {
            return URLError(.unknown)
        }
        defer { curl_easy_cleanup(curl) }
        var headers: UnsafeMutablePointer<curl_slist>?
        defer { curl_slist_free_all(headers) }
        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            guard let next = curl_slist_append(headers, "\(name): \(value)") else { return URLError(.unknown) }
            headers = next
        }

        // Redirects stay off, so the session token never leaves the configured server.
        let milliseconds = Int(max(1, request.timeoutInterval) * 1000)
        let options = [
            mflow_curl_set_string(curl, CURLOPT_URL, url.absoluteString),
            mflow_curl_set_string(curl, CURLOPT_PROTOCOLS_STR, url.scheme == "ws" ? "ws" : "wss"),
            mflow_curl_set_headers(curl, headers),
            mflow_curl_set_long(curl, CURLOPT_FOLLOWLOCATION, 0),
            mflow_curl_set_long(curl, CURLOPT_NOSIGNAL, 1),
            mflow_curl_set_long(curl, CURLOPT_TIMEOUT_MS, milliseconds),
            // Notice a connection that died while the computer slept or changed networks.
            mflow_curl_set_long(curl, CURLOPT_TCP_KEEPALIVE, 1),
            mflow_curl_set_long(curl, CURLOPT_TCP_KEEPIDLE, 60),
            mflow_curl_set_long(curl, CURLOPT_TCP_KEEPINTVL, 15),
            // Perform the WebSocket handshake, then hand the connection over.
            mflow_curl_set_long(curl, CURLOPT_CONNECT_ONLY, 2),
            mflow_curl_set_progress(curl, { context, _, _, _, _ in
                Unmanaged<Worker>.fromOpaque(context!).takeUnretainedValue().closing == nil ? 0 : 1
            }, Unmanaged.passUnretained(self).toOpaque()),
        ]
        if let failed = options.first(where: { $0 != CURLE_OK }) { return Self.error(failed) }
        let connected = curl_easy_perform(curl)
        guard connected == CURLE_OK else { return Self.error(connected) }
        var descriptor: curl_socket_t = -1
        guard mflow_curl_socket(curl, &descriptor) == CURLE_OK, descriptor >= 0 else { return URLError(.networkConnectionLost) }

        var reader = FrameReader(limit: maximumMessageSize)
        while true {
            if let code = closing {
                goodbye(code, curl)
                return URLError(.cancelled)
            }
            while let item = state.withLock({ $0.outgoing.isEmpty ? nil : $0.outgoing.removeFirst() }) {
                let result = transmit(item.bytes, flags: item.flags, curl, descriptor)
                guard result == CURLE_OK else {
                    let error = Self.error(result)
                    item.sent.resume(throwing: error)
                    return error
                }
                item.sent.resume()
            }
            // Drain curl completely first: it may hold decrypted bytes the socket no longer reports.
            switch reader.next(curl) {
            case .message(let message): deliver(message)
            case .ignored: continue
            case .closed(let code):
                goodbye(code, curl)
                return URLError(.networkConnectionLost)
            case .failed(let error): return error
            case .idle:
                var waits = [pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0),
                             pollfd(fd: wakeup, events: Int16(POLLIN), revents: 0)]
                if poll(&waits, 2, -1) < 0, errno != EINTR { return URLError(.networkConnectionLost) }
                if waits[1].revents != 0 {
                    var count: UInt64 = 0
                    _ = read(wakeup, &count, MemoryLayout<UInt64>.size)
                }
            }
        }
    }

    private func transmit(_ bytes: Data, flags: UInt32, _ curl: UnsafeMutableRawPointer, _ descriptor: Int32) -> CURLcode {
        let deadline = ContinuousClock.now + .seconds(25)
        var rest = bytes
        while true {
            var sent = 0
            let result = rest.withUnsafeBytes { curl_ws_send(curl, $0.baseAddress, $0.count, &sent, 0, flags) }
            rest = rest.dropFirst(sent)
            if result == CURLE_OK, rest.isEmpty { return CURLE_OK }
            guard result == CURLE_OK || result == CURLE_AGAIN else { return result }
            guard ContinuousClock.now < deadline else { return CURLE_OPERATION_TIMEDOUT }
            var wait = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            poll(&wait, 1, 1000)
        }
    }

    private func goodbye(_ code: URLSessionWebSocketTask.CloseCode, _ curl: UnsafeMutableRawPointer) {
        let value = UInt16(code.rawValue)
        var payload = [UInt8(value >> 8), UInt8(value & 0xFF)]
        var sent = 0
        _ = curl_ws_send(curl, &payload, payload.count, &sent, 0, UInt32(CURLWS_CLOSE))
    }

    /// The store reports being offline for these codes, as it does for URLSession's.
    private static func error(_ code: CURLcode) -> URLError {
        switch code {
        case CURLE_COULDNT_RESOLVE_HOST, CURLE_COULDNT_RESOLVE_PROXY: URLError(.cannotFindHost)
        case CURLE_COULDNT_CONNECT: URLError(.cannotConnectToHost)
        case CURLE_OPERATION_TIMEDOUT: URLError(.timedOut)
        case CURLE_ABORTED_BY_CALLBACK: URLError(.cancelled)
        case CURLE_HTTP_RETURNED_ERROR, CURLE_WEIRD_SERVER_REPLY: URLError(.badServerResponse)
        case CURLE_PEER_FAILED_VERIFICATION: URLError(.serverCertificateUntrusted)
        case CURLE_SSL_CONNECT_ERROR: URLError(.secureConnectionFailed)
        case CURLE_UNSUPPORTED_PROTOCOL, CURLE_URL_MALFORMAT: URLError(.unsupportedURL)
        default: URLError(.networkConnectionLost)
        }
    }
}

/// Joins the chunks curl returns into whole messages.
private struct FrameReader {
    enum Event {
        case message(URLSessionWebSocketTask.Message)
        case closed(URLSessionWebSocketTask.CloseCode)
        case failed(URLError)
        case ignored, idle
    }

    let limit: Int
    private var message = Data()
    private var control = Data()
    private var chunk = [UInt8](repeating: 0, count: 64 * 1024)

    init(limit: Int) { self.limit = limit }

    mutating func next(_ curl: UnsafeMutableRawPointer) -> Event {
        var count = 0
        var info: UnsafePointer<curl_ws_frame>?
        let result = curl_ws_recv(curl, &chunk, chunk.count, &count, &info)
        if result == CURLE_AGAIN { return .idle }
        guard result == CURLE_OK, let frame = info?.pointee else { return .failed(URLError(.networkConnectionLost)) }
        let flags = frame.flags

        // Control frames may arrive between the fragments of a message. curl answers pings itself.
        if flags & (CURLWS_PING | CURLWS_PONG) != 0 { return .ignored }
        if flags & CURLWS_CLOSE != 0 {
            control.append(contentsOf: chunk[..<count])
            guard frame.bytesleft == 0 else { return .ignored }
            let code = control.count >= 2 ? Int(control[0]) << 8 | Int(control[1]) : 1000
            return .closed(URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure)
        }

        guard message.count + count + Int(frame.bytesleft) <= limit else { return .failed(URLError(.dataLengthExceedsMaximum)) }
        message.append(contentsOf: chunk[..<count])
        guard frame.bytesleft == 0, flags & CURLWS_CONT == 0 else { return .ignored }
        defer { message = Data() }
        return .message(flags & CURLWS_TEXT != 0 ? .string(String(decoding: message, as: UTF8.self)) : .data(message))
    }
}
#endif
