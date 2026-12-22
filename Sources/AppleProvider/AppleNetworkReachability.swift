import Darwin
import DictationContracts
import Foundation
import Network

/// Lightweight OS network path observer and transport-error classifier for automatic offline fallback.
/// Combines `NWPathMonitor` with a physical-interface address check (`getifaddrs`) so local VPN/TUN
/// proxies (e.g. Clash, Surge, Shadowrocket `utun*` with Fake-IP `198.18.0.0/15`) never mask Airplane Mode.
public final class AppleNetworkReachability: @unchecked Sendable {
    public static let shared = AppleNetworkReachability()

    private static let virtualOrLocalInterfacePrefixes: [String] = [
        "utun", "tun", "tap", "ipsec", "ppp", "gif", "stf", "wg",
        "awdl", "llw", "anpi", "lo", "pktap", "iptap", "XHC", "ap", "vmenet",
    ]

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

    /// True only when the OS reports a satisfied path AND at least one physical upstream interface
    /// (Wi-Fi / Cellular / Ethernet, excluding `utun*` VPN/TUN virtual adapters) holds a routable IP.
    public var isOnline: Bool {
        start()
        let pathSatisfied = lock.withLock { online }
        guard pathSatisfied else { return false }
        return Self.hasActivePhysicalInterface()
    }

    /// Inspects the kernel interface table (`getifaddrs`, ~10 µs, zero network I/O) to verify that at
    /// least one non-tunnel physical interface is `IFF_UP | IFF_RUNNING` with a routable IPv4/IPv6 address.
    public static func hasActivePhysicalInterface() -> Bool {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return true }
        defer { freeifaddrs(head) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            let entry = current.pointee
            cursor = entry.ifa_next
            guard let addr = entry.ifa_addr else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }

            let name = String(cString: entry.ifa_name)
            guard isPhysicalUpstreamInterface(name: name, flags: entry.ifa_flags) else { continue }

            if family == AF_INET {
                let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let octets = withUnsafeBytes(of: sin.sin_addr.s_addr) { Array($0) }
                if octets.count == 4, isRoutableIPv4(octets[0], octets[1], octets[2], octets[3]) {
                    return true
                }
            } else if family == AF_INET6 {
                let sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                let octets = withUnsafeBytes(of: sin6.sin6_addr) { Array($0) }
                if octets.count == 16, isRoutableIPv6(octets) {
                    return true
                }
            }
        }
        return false
    }

    public static func isPhysicalUpstreamInterface(name: String, flags: UInt32) -> Bool {
        let up = (flags & UInt32(IFF_UP)) != 0
        let running = (flags & UInt32(IFF_RUNNING)) != 0
        let loopback = (flags & UInt32(IFF_LOOPBACK)) != 0
        guard up, running, !loopback, !name.isEmpty else { return false }
        for prefix in virtualOrLocalInterfacePrefixes where name.hasPrefix(prefix) {
            return false
        }
        return true
    }

    /// Accepts LAN, WAN, Carrier CGNAT (`100.64.0.0/10`), and NAT64 CLAT (`192.0.0.0/29`);
    /// rejects unspecified (`0.0.0.0/8`), loopback (`127.0.0.0/8`), link-local APIPA (`169.254.0.0/16`),
    /// and proxy Fake-IP benchmark addresses (`198.18.0.0/15` used by Clash / Surge / Sing-box).
    public static func isRoutableIPv4(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Bool {
        _ = (b2, b3)
        if b0 == 0 || b0 == 127 { return false }
        if b0 == 169 && b1 == 254 { return false }
        if b0 == 198 && (b1 == 18 || b1 == 19) { return false }
        return true
    }

    /// Accepts global unicast (`2000::/3`, e.g. IPv6-only cellular) and routable IPv6;
    /// rejects unspecified (`::`), loopback (`::1`), and link-local (`fe80::/10`).
    public static func isRoutableIPv6(_ octets: [UInt8]) -> Bool {
        guard octets.count == 16 else { return false }
        let first15Zero = octets.prefix(15).allSatisfy { $0 == 0 }
        if first15Zero && (octets[15] == 0 || octets[15] == 1) { return false }
        if octets[0] == 0xfe && (octets[1] & 0xc0) == 0x80 { return false }
        return true
    }

    /// True only for genuine network/proxy unreachability or gateway timeouts — never for auth, quota,
    /// consent, validation, or internal application 500 errors (which must surface to the user).
    public static func isFallbackEligible(_ error: Error) -> Bool {
        if let dictationError = error as? DictationError {
            switch dictationError {
            case .networkUnavailable, .requestTimedOut:
                return true
            case .providerUnavailable(let status) where status == 502 || status == 503 || status == 504:
                return true
            default:
                return false
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                 .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed,
                 .internationalRoamingOff, .timedOut,
                 .secureConnectionFailed, .cannotLoadFromNetwork,
                 .resourceUnavailable, .zeroByteResource:
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == "kCFErrorDomainCFNetwork", (302...311).contains(nsError.code) {
            return true
        }
        return false
    }
}
