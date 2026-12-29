import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

/// Thrown instead of sending anything while the offline lock (`DictationSettings.pureOfflineMode`) is on.
public struct NetworkBlockedError: LocalizedError, Equatable, Sendable {
    public init() {}
    public var errorDescription: String? { description(in: .chinese) }
    public func description(in language: InterfaceLanguage) -> String {
        language.text("纯离线模式已开启，未发送任何网络请求。", "Offline-only mode is on. Nothing was sent.")
    }
}

/// The single switch every network exit checks right before it sends. It has no networking of its own, so
/// it is safe to link into the keyboard. The app sets `isBlocked` from the settings at launch and on change.
public final class NetworkGate: @unchecked Sendable {
    public static let shared = NetworkGate()

    private let lock = NSLock()
    private var blocked: Bool
    private var refused = 0
    private var observers: [UUID: @Sendable () -> Void] = [:]

    public init(blocked: Bool = false) { self.blocked = blocked }

    public var isBlocked: Bool {
        get { lock.withLock { blocked } }
        set {
            let closing: [@Sendable () -> Void] = lock.withLock {
                let handlers = newValue && !blocked ? Array(observers.values) : []
                blocked = newValue
                return handlers
            }
            closing.forEach { $0() }
        }
    }

    /// Requests refused so far (for tests and diagnostics).
    public var refusedCount: Int { lock.withLock { refused } }

    public func check() throws {
        let stop = lock.withLock { () -> Bool in
            if blocked { refused += 1 }
            return blocked
        }
        if stop { throw NetworkBlockedError() }
    }

    /// Long-lived connections and downloads register here so that turning the lock on also ends them.
    @discardableResult
    public func onBlock(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return id
    }

    public func removeObserver(_ id: UUID) { lock.withLock { observers[id] = nil } }

    /// Runs a transfer that is cancelled when the lock is turned on.
    public func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try check()
        let task = Task { try await operation() }
        let id = onBlock { task.cancel() }
        defer { removeObserver(id) }
        // The lock may have been turned on between the check and the registration.
        if isBlocked { task.cancel() }
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            if isBlocked, !Task.isCancelled { throw NetworkBlockedError() }
            throw error
        }
    }
}
