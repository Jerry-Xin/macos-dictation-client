import DictationContracts
import Foundation

/// The only WebSocket implementation, used by HeyType Cloud and by the BYOK realtime providers.
public final class URLSessionRealtimeSocket: NSObject, RealtimeSocket, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var opening: CheckedContinuation<Void, Error>?
    private var outcome: Result<Void, Error>?
    private var session: URLSession!
    private var task: URLSessionWebSocketTask!

    /// Default connector of the app.
    public static func connector(gate: NetworkGate = .shared, timeout: TimeInterval = 10) -> RealtimeConnector {
        { endpoint in
            try gate.check()
            let socket = URLSessionRealtimeSocket(endpoint, timeout: timeout)
            try await socket.open()
            return socket
        }
    }

    private init(_ endpoint: RealtimeEndpoint, timeout: TimeInterval) {
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        var request = URLRequest(url: endpoint.url, timeoutInterval: timeout)
        for (name, value) in endpoint.headers { request.setValue(value, forHTTPHeaderField: name) }
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 4 * 1_024 * 1_024
    }

    private func open() async throws {
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Void, Error>) in
                    let done = lock.withLock { () -> Result<Void, Error>? in
                        if outcome == nil { opening = waiting }
                        return outcome
                    }
                    if let done { return waiting.resume(with: done) }
                    task.resume()
                }
            } onCancel: { self.settle(.failure(CancellationError())) }
        } catch {
            await close()
            throw error
        }
    }

    private func settle(_ result: Result<Void, Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard outcome == nil else { return nil }
            outcome = result
            defer { opening = nil }
            return opening
        }
        waiting?.resume(with: result)
    }

    public func send(_ frame: RealtimeFrame) async throws {
        do {
            switch frame {
            case .text(let value): try await task.send(.string(value))
            case .binary(let value): try await task.send(.data(value))
            }
        } catch { throw mapped(error) }
    }

    public func receive() async throws -> RealtimeFrame {
        do {
            switch try await task.receive() {
            case .string(let value): return .text(value)
            case .data(let value): return .binary(value)
            @unknown default: throw RealtimeSocketError.network
            }
        } catch { throw mapped(error) }
    }

    public func ping() async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                guard once.claim() else { return }
                if let error { waiting.resume(throwing: self.mapped(error)) } else { waiting.resume() }
            }
        }
    }

    public func close() async {
        task.cancel(with: .normalClosure, reason: nil)
        session.finishTasksAndInvalidate()
    }

    private func mapped(_ error: Error) -> Error {
        if error is CancellationError || error is RealtimeSocketError { return error }
        let code = task.closeCode.rawValue
        return code == 0 ? RealtimeSocketError.network : RealtimeSocketError.closed(code: code)
    }

    // MARK: Delegate

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        settle(.success(()))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let status = (task.response as? HTTPURLResponse)?.statusCode
        settle(.failure(status.map { $0 == 101 ? .network : .handshake(status: $0) } ?? RealtimeSocketError.network))
    }

    /// The credential is in a header, so it must never follow a redirect.
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        func claim() -> Bool { lock.withLock { defer { used = true }; return !used } }
    }
}
