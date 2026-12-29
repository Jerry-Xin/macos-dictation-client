import DictationContracts
import Foundation

/// The app's `HTTPTransport` for BYOK text requests.
public enum URLSessionHTTPTransport {
    public static func make(session: URLSession? = nil, gate: NetworkGate = .shared) -> HTTPTransport {
        let session = session ?? URLSession(configuration: .ephemeral, delegate: RefuseRedirects(), delegateQueue: nil)
        return { call, onChunk in
            try gate.check()
            var request = URLRequest(url: call.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: call.timeout)
            request.httpMethod = "POST"
            request.httpBody = call.body
            for (name, value) in call.headers { request.setValue(value, forHTTPHeaderField: name) }
            do {
                if let onChunk {
                    let (bytes, response) = try await session.bytes(for: request)
                    defer { bytes.task.cancel() }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    var body = Data(), sent = 0
                    for try await byte in bytes {
                        body.append(byte)
                        guard body.count <= 4 * 1_024 * 1_024 else { throw DictationError.invalidResponse }
                        if byte == 10, (200..<300).contains(status) {
                            try gate.check()
                            onChunk(body[sent...])
                            sent = body.count
                        }
                    }
                    if sent < body.count, (200..<300).contains(status) { onChunk(body[sent...]) }
                    return HTTPReply(status: status, body: body)
                }
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) { onChunk?(data) }
                return HTTPReply(status: status, body: data)
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                throw error.code == .timedOut ? DictationError.requestTimedOut : DictationError.networkUnavailable
            }
        }
    }

    private final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
