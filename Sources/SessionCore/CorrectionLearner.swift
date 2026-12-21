import DictationContracts
import Foundation
import OSLog

public struct CorrectionLearner: Sendable {
    public enum Route: String, Sendable {
        case local, model, invalidModel, missingKey, boundedLocal, requestFailed, cancelled
    }

    public struct Result: Sendable {
        public let term: String?
        public let route: Route
    }

    /// HeyType Cloud learning (`heytype-learn`): used when the device route is the cloud and the
    /// engine is not "local only". Skips the provider-ID lookup and the model check.
    public struct Cloud: Sendable {
        public let provider: any CorrectionProvider
        public let token: @Sendable () async throws -> String
        public init(provider: any CorrectionProvider, token: @escaping @Sendable () async throws -> String) {
            self.provider = provider
            self.token = token
        }
    }

    private static let log = Logger(subsystem: "com.jerryxin.voicedraft", category: "dictionary")
    private let providers: [any CorrectionProvider]
    public init(providers: [any CorrectionProvider]) { self.providers = providers }

    public func identify(
        original: String, edited: String, settings: CorrectionSettings, anchor: UUID = UUID(),
        cloud: Cloud? = nil,
        loadKey: @MainActor @Sendable (ProviderID) throws -> String?
    ) async -> Result {
        func local(_ route: Route) -> Result {
            let local = DictionaryCorrection.evaluate(original: original, edited: edited)
            Self.log.notice("local anchor=\(anchor.uuidString, privacy: .public) route=\(route.rawValue, privacy: .public) decision=\(local.decision.rawValue, privacy: .public)")
            return Result(term: local.term, route: route)
        }
        let cancelled = Result(term: nil, route: .cancelled)
        guard !Task.isCancelled else { return cancelled }
        guard let id = settings.engine.provider else { return local(.local) }
        if original.lowercased() == edited.lowercased() { return local(.boundedLocal) }
        let provider: any CorrectionProvider
        let key: String
        let label: String
        if let cloud {
            let edits = CorrectionEdit.windows(original: original, edited: edited)
            guard !edits.isEmpty else { return local(.boundedLocal) }
            guard let token = try? await cloud.token(), !token.isEmpty else { return local(.missingKey) }
            return await requestAll(edits, provider: cloud.provider, key: token, label: "heytype", settings: settings,
                                    anchor: anchor, local: local)
        }
        guard settings.isValid, let found = providers.first(where: { $0.id == id }) else {
            return local(.invalidModel)
        }
        provider = found
        label = id.rawValue
        let edits = CorrectionEdit.windows(original: original, edited: edited)
        guard !edits.isEmpty else { return local(.boundedLocal) }
        guard let saved = try? await loadKey(id), !saved.isEmpty, !saved.contains(where: { $0.isWhitespace }) else {
            return local(.missingKey)
        }
        key = saved
        return await requestAll(edits, provider: provider, key: key, label: label, settings: settings, anchor: anchor, local: local)
    }

    private func requestAll(
        _ edits: [CorrectionEdit], provider: any CorrectionProvider, key: String, label: String,
        settings: CorrectionSettings, anchor: UUID, local: (Route) -> Result
    ) async -> Result {
        var lastOutcome = Result(term: nil, route: .model)
        for edit in edits {
            let outcome = await request(edit, provider: provider, key: key, label: label,
                                        settings: settings, anchor: anchor, local: local)
            if outcome.route != .model || outcome.term != nil {
                return outcome
            }
            lastOutcome = outcome
        }
        return lastOutcome
    }

    private func request(
        _ edit: CorrectionEdit, provider: any CorrectionProvider, key: String, label: String,
        settings: CorrectionSettings, anchor: UUID, local: (Route) -> Result
    ) async -> Result {
        let cancelled = Result(term: nil, route: .cancelled)
        guard !Task.isCancelled else { return cancelled }
        for attempt in 1...2 {
            guard !Task.isCancelled else { return cancelled }
            let start = ProcessInfo.processInfo.systemUptime
            Self.log.notice("request anchor=\(anchor.uuidString, privacy: .public) provider=\(label, privacy: .public) model=\(settings.model, privacy: .public) attempt=\(attempt, privacy: .public) timeout_s=\(settings.timeoutSeconds, privacy: .public)")
            do {
                let term = try await provider.identify(edit, model: settings.model, apiKey: key,
                                                       timeoutSeconds: settings.timeoutSeconds)
                // A valid negative answer must not turn into a local false positive.
                return Task.isCancelled ? cancelled : Result(term: term, route: .model)
            } catch is CancellationError {
                return cancelled
            } catch {
                guard !Task.isCancelled else { return cancelled }
                let failure = CorrectionRequestFailure(error)
                let delay = attempt == 1 ? failure.retryDelay : nil
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                Self.log.notice("request failed anchor=\(anchor.uuidString, privacy: .public) attempt=\(attempt, privacy: .public) error=\(failure.diagnostic, privacy: .public) duration_ms=\(elapsed, privacy: .public) retry=\(delay != nil, privacy: .public)")
                guard let delay else { return local(.requestFailed) }
                do { try await Task.sleep(for: delay) } catch { return cancelled }
            }
        }
        return cancelled
    }
}
