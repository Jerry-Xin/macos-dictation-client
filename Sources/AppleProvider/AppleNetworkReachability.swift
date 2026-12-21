import DictationContracts
import Foundation
import Network

/// Lightweight OS network path observer and transport-error classifier for automatic offline fallback.
/// Uses kernel socket events (`NWPathMonitor`) with zero active polling or network probes.
public final class AppleNetworkReachability: @unchecked Sendable {
    public static let shared = AppleNetworkReachability()

    private let lock = NSLock()
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.jerryxin.heytype.net-reachability", qos: .utility)
    private var started = false
    private var online = true

    public init() {}

    /// Starts observing path updates once. Safe to call repeatedly from any thread.
    public func start() {
        lock.withLock {
            guard !started else { return }
            started = true
            online = monitor.currentPath.status != .unsatisfied
            monitor.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                self.lock.withLock { self.online = (path.status == .satisfied) }
            }
            monitor.start(queue: queue)
        }
    }

    public var isOnline: Bool {
        start()
        return lock.withLock { online }
    }

    /// True only for genuine network unreachability / transport timeouts — never for auth, quota,
    /// consent, or server HTTP status errors (which must surface to the user instead of being masked).
    public static func isFallbackEligible(_ error: Error) -> Bool {
        if let dictationError = error as? DictationError {
            switch dictationError {
            case .networkUnavailable, .requestTimedOut:
                return true
            default:
                return false
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                 .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed,
                 .internationalRoamingOff, .timedOut:
                return true
            default:
                return false
            }
        }
        return false
    }
}
