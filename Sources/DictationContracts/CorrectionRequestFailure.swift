import Foundation

/// Only codes reach logs. Never surface a URL, header, key or server response.
public enum CorrectionRequestFailure: Error, Sendable {
    case transport(Int)
    case http(Int, DictationError, retryAfter: String?)
    case invalidResponse

    public init(_ error: Error) {
        if let failure = error as? Self { self = failure; return }
        if let url = error as? URLError { self = .transport(url.errorCode); return }
        switch error as? DictationError {
        case .requestTimedOut: self = .transport(NSURLErrorTimedOut)
        case .providerUnavailable(let code): self = .http(code, .providerUnavailable(status: code), retryAfter: nil)
        case .rateLimited: self = .http(429, .rateLimited, retryAfter: nil)
        default: self = .invalidResponse
        }
    }

    public var diagnostic: String {
        switch self {
        case .transport(let code): return "network_\(code)"
        case .http(let code, let kind, _):
            let label: String
            switch kind {
            case .invalidCredential: label = "credential"
            case .quotaExceeded: label = "quota"
            case .rateLimited: label = "rate_limit"
            case .invalidRequest: label = "invalid_request"
            default: label = "provider"
            }
            return "http_\(code)_\(label)"
        case .invalidResponse: return "invalid_response"
        }
    }

    public var retryDelay: Duration? {
        switch self {
        case .transport(let code):
            guard [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost,
                   NSURLErrorDNSLookupFailed, NSURLErrorCannotFindHost].contains(code) else { return nil }
        case .http(let code, let kind, let after):
            guard kind != .quotaExceeded, kind != .invalidCredential, kind != .invalidRequest,
                  [408, 429, 500, 502, 503, 504].contains(code) else { return nil }
            if let after {
                // Skip a retry rather than retry earlier than the server permits.
                guard let seconds = Int(after), (0...5).contains(seconds) else { return nil }
                return .seconds(max(1, seconds))
            }
            if code == 429 { return .seconds(1) }
        case .invalidResponse: return nil
        }
        return .milliseconds(400)
    }
}
