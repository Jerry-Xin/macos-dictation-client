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

    private static let log = Logger(subsystem: "com.jerryxin.voicedraft", category: "dictionary")
    private let providers: [any CorrectionProvider]
    public init(providers: [any CorrectionProvider]) { self.providers = providers }

    public func identify(
        original: String, edited: String, settings: CorrectionSettings, anchor: UUID = UUID(),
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
        guard settings.isValid, let provider = providers.first(where: { $0.id == id }) else {
            return local(.invalidModel)
        }
        guard let edit = CorrectionEdit(original: original, edited: edited) else { return local(.boundedLocal) }
        guard let key = try? await loadKey(id), !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else {
            return local(.missingKey)
        }
        guard !Task.isCancelled else { return cancelled }
        for attempt in 1...2 {
            guard !Task.isCancelled else { return cancelled }
            let start = ProcessInfo.processInfo.systemUptime
            Self.log.notice("request anchor=\(anchor.uuidString, privacy: .public) provider=\(id.rawValue, privacy: .public) model=\(settings.model, privacy: .public) attempt=\(attempt, privacy: .public) timeout_s=\(settings.timeoutSeconds, privacy: .public)")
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
