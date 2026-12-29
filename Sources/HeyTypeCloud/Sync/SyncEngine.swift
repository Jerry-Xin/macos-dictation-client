import Foundation

public enum SyncTrigger: String, Sendable {
    case launch, foreground, change, timer, signIn, manual
}

public struct SyncStatus: Sendable, Equatable {
    public var features = CloudFeatures()
    /// Features the server reported as switched off (`403 forbidden` + `details.feature`).
    public var disabledByServer: Set<String> = []
    public var dictionary: DictionarySyncReport?
    public var history: HistorySyncReport?
    public var snippets: SnippetsSyncReport?
    public var lastError: String?
    public var lastRun: Date?

    public init() {}

    public func available(_ feature: CloudFeature) -> Bool {
        features.isEnabled(feature) && !disabledByServer.contains(feature.rawValue)
    }
}

/// Schedules dictionary, history and snippets sync: launch, foreground, debounced after changes, timer.
/// Feature switches come from `/v1/config` and from `403 forbidden` responses; local data is never
/// deleted when a feature is switched off, and sync resumes when it comes back.
public actor SyncEngine {
    public typealias Settings = @Sendable () -> (dictionary: Bool, history: Bool)
    public typealias FullSettings = @Sendable () -> (dictionary: Bool, history: Bool, snippets: Bool)

    private let client: CloudClient
    private let dictionary: DictionarySync?
    private let history: HistorySync?
    private let snippets: SnippetsSync?
    /// Whether the user enabled each kind on this device/account.
    private let wanted: FullSettings
    private var pending: Task<Void, Never>?
    private var active: Task<SyncStatus, Never>?
    private var running = false
    private var again = false
    public private(set) var status = SyncStatus()
    private var observers: [UUID: @Sendable (SyncStatus) -> Void] = [:]

    public init(client: CloudClient, dictionary: DictionarySync?, history: HistorySync?, wanted: @escaping Settings) {
        self.client = client
        self.dictionary = dictionary
        self.history = history
        self.snippets = nil
        self.wanted = {
            let w = wanted()
            return (w.dictionary, w.history, false)
        }
    }

    public init(
        client: CloudClient,
        dictionary: DictionarySync?,
        history: HistorySync?,
        snippets: SnippetsSync?,
        wanted: @escaping FullSettings
    ) {
        self.client = client
        self.dictionary = dictionary
        self.history = history
        self.snippets = snippets
        self.wanted = wanted
    }

    @discardableResult
    public func observe(_ handler: @escaping @Sendable (SyncStatus) -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        return id
    }

    /// Runs after `delay` seconds; further triggers within the delay are merged (debounce).
    /// Scheduling a new trigger never cancels an already-running `syncNow` pass mid-request.
    public func schedule(_ trigger: SyncTrigger, after delay: TimeInterval = 5) {
        pending?.cancel()
        if delay <= 0 {
            pending = nil
            launchSync(trigger)
            return
        }
        pending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.fireScheduled(trigger)
        }
    }

    private func fireScheduled(_ trigger: SyncTrigger) {
        pending = nil
        launchSync(trigger)
    }

    private func launchSync(_ trigger: SyncTrigger) {
        if running {
            again = true
            return
        }
        active = Task { [weak self] in
            guard let self else { return SyncStatus() }
            return await self.syncNow(trigger)
        }
    }

    public func cancel() {
        pending?.cancel()
        pending = nil
        active?.cancel()
        active = nil
    }

    /// Fetches `/v1/config` and runs the enabled sync kinds once.
    @discardableResult
    public func syncNow(_ trigger: SyncTrigger = .manual) async -> SyncStatus {
        if running { again = true; return status }
        running = true
        defer { running = false }
        repeat {
            again = false
            await runOnce(trigger)
        } while again
        return status
    }

    private func runOnce(_ trigger: SyncTrigger) async {
        guard !client.transport.gate.isBlocked, await client.account.isSignedIn else { return }
        var next = status
        next.lastError = nil
        next.dictionary = nil
        next.history = nil
        next.snippets = nil
        do {
            let config = try await client.config()
            next.features = config.features
            // A switch turned back on by the administrator clears the server-reported block.
            for feature in [CloudFeature.dictionarySync, .historySync, .snippetsSync, .clipboardRelay, .pairing]
                where config.features.isEnabled(feature) {
                next.disabledByServer.remove(feature.rawValue)
            }
            if let me = try? await client.me() { await client.account.apply(me) }
        } catch {
            next.lastError = describe(error)
            publish(next)
            return
        }
        let want = wanted()
        if want.dictionary, let dictionary, next.available(.dictionarySync) {
            do { next.dictionary = try await dictionary.run() } catch { record(error, .dictionarySync, &next) }
        }
        let historyOn = await client.account.account?.historySync == true
        if want.history, historyOn, let history, next.available(.historySync) {
            do { next.history = try await history.run() } catch { record(error, .historySync, &next) }
        }
        if want.snippets, let snippets, next.available(.snippetsSync) {
            do { next.snippets = try await snippets.run() } catch { record(error, .snippetsSync, &next) }
        }
        next.lastRun = Date()
        publish(next)
    }

    private func record(_ error: Error, _ feature: CloudFeature, _ status: inout SyncStatus) {
        if let api = (error as? CloudClientError)?.apiError, let disabled = api.disabledFeature {
            status.disabledByServer.insert(disabled.rawValue)
        } else if let api = (error as? CloudClientError)?.apiError, api.status == 403, api.code == "forbidden" {
            status.disabledByServer.insert(feature.rawValue)
        }
        status.lastError = describe(error)
    }

    private func describe(_ error: Error) -> String {
        if let error = error as? CloudClientError { return error.code ?? String(describing: error) }
        return String(describing: type(of: error))
    }

    private func publish(_ next: SyncStatus) {
        status = next
        for handler in observers.values { handler(next) }
    }
}
