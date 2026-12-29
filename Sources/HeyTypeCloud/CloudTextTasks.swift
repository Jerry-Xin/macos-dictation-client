import DictationContracts
import Foundation

/// Rewrite, ask and translate without audio (`heytype.input_modality = "text"`). They need the `privacy`
/// consent only. Hidden by the clients while `features.text_tasks` is off.
public struct CloudTextTaskProvider: TextTaskProvider {
    private let client: CloudClient
    private let features: @Sendable () -> CloudFeatures
    private let cloudVocabulary: @Sendable () -> Bool
    private let onOutcome: @Sendable (CloudChatOutcome) -> Void
    private let timeout: TimeInterval

    public init(client: CloudClient, timeout: TimeInterval = 60, features: @escaping @Sendable () -> CloudFeatures,
                cloudVocabulary: @escaping @Sendable () -> Bool = { false },
                onOutcome: @escaping @Sendable (CloudChatOutcome) -> Void = { _ in }) {
        self.client = client
        self.timeout = timeout
        self.features = features
        self.cloudVocabulary = cloudVocabulary
        self.onOutcome = onOutcome
    }

    static func body(_ task: TextTaskRequest, cloudVocabulary: Bool, stream: Bool) -> ChatRequest {
        var parts: [ContentPart] = [.text(task.text)]
        switch task.mode {
        case .rewrite: if let instruction = task.instruction { parts.append(.text(instruction)) }
        case .ask: if let selection = task.selectedText { parts.append(.text(selection)) }
        default: break
        }
        let terms = Array(task.vocabulary.suffix(DictionaryVocabulary.capacity))
        let vocabulary: VocabularySource = cloudVocabulary ? .cloud : (terms.isEmpty ? .none : .inline(terms))
        var ext = HeyTypeExtension(entryId: task.entryID?.uuidString.lowercased(), writingVariant: task.writingVariant,
                                   targetLanguage: task.mode == .translate ? task.targetLanguage : nil,
                                   style: task.mode == .ask ? nil : task.style,
                                   vocabulary: vocabulary)
        ext.apply(task.options, mode: task.mode)
        ext.inputModality = "text"
        return ChatRequest(model: CloudSpeechProvider.model(for: task.mode),
                           messages: [ChatMessage(content: .parts(parts))], stream: stream, heytype: ext)
    }

    public func run(_ task: TextTaskRequest, credential: String, onText: @escaping @Sendable (String) -> Void) async throws -> String {
        let features = features()
        guard features.textTasks else { throw DictationError.unsupportedMode }
        let body = Self.body(task, cloudVocabulary: cloudVocabulary(), stream: features.stream)
        let key = UUID().uuidString.lowercased()
        do {
            let text: String, result: HeyTypeResult?
            if features.stream {
                let reader = ChatStreamReader(onText: onText)
                try await client.stream("POST", "/v1/chat/completions", body: try client.json(body),
                                        headers: ["Idempotency-Key": key, "Accept": "text/event-stream"],
                                        timeout: timeout, token: credential) { try reader.append($0) }
                (text, result) = try reader.finish()
            } else {
                let response = try await client.chat(body, idempotencyKey: key, token: credential, timeout: timeout)
                (text, result) = (response.text ?? "", response.heytype)
            }
            let final = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !final.isEmpty else { throw DictationError.noTranscript }
            let models = result?.calls?.map(\.model) ?? result?.models ?? []
            for model in models { task.trace.record(model) }
            onOutcome(CloudChatOutcome(entryID: task.entryID, provider: result?.provider, models: models,
                                       quota: result?.quota, words: result?.words))
            return final
        } catch {
            throw CloudErrorMapping.dictationError(error)
        }
    }
}

/// Collects a `stream: true` chat response.
final class ChatStreamReader: @unchecked Sendable {
    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            let delta: Delta?
            let finishReason: String?
        }
        let choices: [Choice]?
        let heytype: HeyTypeResult?
    }

    private let lock = NSLock()
    private let onText: @Sendable (String) -> Void
    private var parser = ServerSentEventParser()
    private var text = ""
    private var stopped = false
    private var done = false
    private var result: HeyTypeResult?

    init(onText: @escaping @Sendable (String) -> Void) { self.onText = onText }

    func append(_ data: Data) throws {
        let latest: String? = try lock.withLock {
            var grew = false
            for event in parser.append(data) where !done {
                if event.data == "[DONE]" { done = true; continue }
                if event.event == "error" {
                    let error = try? CloudJSON.decoder().decode(CloudErrorEnvelope.self, from: Data(event.data.utf8)).error
                    throw CloudClientError.api(CloudAPIError(status: error?.details?.status ?? 502, code: error?.code ?? "stream_error",
                                                             type: error?.type, message: error?.message, details: error?.details))
                }
                guard let chunk = try? CloudJSON.decoder().decode(Chunk.self, from: Data(event.data.utf8)) else {
                    throw CloudClientError.invalidResponse
                }
                if let part = chunk.choices?.first?.delta?.content, !part.isEmpty { text += part; grew = true }
                if chunk.choices?.first?.finishReason == "stop" { stopped = true }
                if let value = chunk.heytype { result = value }
            }
            return grew ? text : nil
        }
        if let latest { onText(latest) }
    }

    /// A stream that ends without `finish_reason: "stop"` was cut off; its text must not be used.
    func finish() throws -> (String, HeyTypeResult?) {
        try lock.withLock {
            guard stopped else { throw CloudClientError.network }
            return (text, result)
        }
    }
}
