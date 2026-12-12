import DictationContracts
import Foundation

public struct CorrectionLearner: Sendable {
    public enum Route: String, Sendable {
        case local, model, invalidModel, missingKey, boundedLocal, requestFailed, cancelled
    }

    public struct Result: Sendable {
        public let term: String?
        public let route: Route
    }

    private let providers: [any CorrectionProvider]
    public init(providers: [any CorrectionProvider]) { self.providers = providers }

    public func identify(
        original: String, edited: String, settings: CorrectionSettings,
        loadKey: @MainActor @Sendable (ProviderID) throws -> String?
    ) async -> Result {
        func local(_ route: Route) -> Result {
            Result(term: DictionaryCorrection.learnedTerm(original: original, edited: edited), route: route)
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
        do {
            let term = try await provider.identify(edit, model: settings.model, apiKey: key)
            // A valid negative answer must not turn into a local false positive.
            return Task.isCancelled ? cancelled : Result(term: term, route: .model)
        } catch is CancellationError {
            return cancelled
        } catch {
            return Task.isCancelled ? cancelled : local(.requestFailed)
        }
    }
}
