import DictationContracts
import Foundation

/// `GET /v1/audio/realtime`. The server transcribes, polishes and stores the result under the entry ID, so a
/// batch request with the same `Idempotency-Key` after a lost connection is not billed twice.
public struct CloudRealtimeProvider: RealtimeSpeechProvider {
    private let client: CloudClient
    private let connector: RealtimeConnector
    private let isEnabled: @Sendable () -> Bool
    private let cloudVocabulary: @Sendable () -> Bool
    private let onOutcome: @Sendable (CloudChatOutcome) -> Void
    private let timeouts: RealtimeTimeouts

    /// - Parameter isEnabled: `CloudFeatures.realtimeWs` of the last `/v1/config`.
    public init(client: CloudClient, connector: RealtimeConnector? = nil, timeouts: RealtimeTimeouts = RealtimeTimeouts(),
                isEnabled: @escaping @Sendable () -> Bool, cloudVocabulary: @escaping @Sendable () -> Bool = { false },
                onOutcome: @escaping @Sendable (CloudChatOutcome) -> Void = { _ in }) {
        self.client = client
        self.connector = connector ?? URLSessionRealtimeSocket.connector(gate: client.transport.gate)
        self.timeouts = timeouts
        self.isEnabled = isEnabled
        self.cloudVocabulary = cloudVocabulary
        self.onOutcome = onOutcome
    }

    public func supports(_ request: RealtimeRequest) -> Bool { isEnabled() }

    /// `credential` is the access token resolved for this session.
    public func open(_ request: RealtimeRequest, credential: String) async throws -> any RealtimeSpeechSession {
        let entryID = request.request.entryID
        let trace = request.request.trace, mode = request.request.mode
        let codec = CloudRealtimeCodec(start: Self.start(request.request, cloudVocabulary: cloudVocabulary())) { [onOutcome] result, text in
            if mode == .rewrite { trace.recordCloudRewrite(result, text: text) }
            onOutcome(CloudChatOutcome(entryID: entryID, provider: result?.provider, models: result?.models ?? [],
                                       quota: result?.quota, words: result?.words))
        }
        let client = client, connector = connector
        let connection = RealtimeConnection(codec: codec, trace: trace, timeouts: timeouts, gate: client.transport.gate) {
            func connect(_ token: String) async throws -> any RealtimeSocket {
                try await connector(Self.endpoint(client.transport, token: token))
            }
            do {
                return try await connect(credential)
            } catch RealtimeSocketError.handshake(status: 401) {
                // Same rule as HTTP: refresh once. A second 401 or a rejected refresh ends the session.
                let fresh: String
                do {
                    fresh = try await client.account.validAccessToken(after: credential)
                } catch CloudClientError.signInRequired {
                    throw RealtimeFailure.fatal(.signInRequired)
                } catch CloudClientError.api(let api) where api.code == "account_disabled" {
                    throw RealtimeFailure.fatal(.accountDisabled)
                }
                do {
                    return try await connect(fresh)
                } catch RealtimeSocketError.handshake(status: 401) {
                    await client.account.end(.expired)
                    throw RealtimeFailure.fatal(.signInRequired)
                }
            }
        }
        await connection.start()
        return connection
    }

    static func endpoint(_ transport: CloudTransport, token: String) -> RealtimeEndpoint {
        var url = URLComponents(url: transport.url("/v1/audio/realtime"), resolvingAgainstBaseURL: false)!
        url.scheme = url.scheme == "http" ? "ws" : "wss"
        return RealtimeEndpoint(url: url.url!, headers: ["Authorization": "Bearer \(token)",
                                                         "X-HeyType-Client": transport.clientHeader])
    }

    /// `session.start`, with the same field rules as the batch request.
    static func start(_ request: ProviderRequest, cloudVocabulary: Bool) -> CloudSessionStart {
        let selection = request.selectedText.flatMap { $0.isEmpty ? nil : $0 }
        let terms = Array(request.vocabulary.suffix(DictionaryVocabulary.capacity))
        let styled = request.mode == .dictate || request.mode == .translate
        return CloudSessionStart(
            entryId: request.entryID?.uuidString.lowercased(), mode: request.mode.rawValue,
            languageHint: request.languageHint, dialectOutput: request.options.dialectOutput.rawValue,
            writingVariant: request.writingVariant,
            targetLanguage: request.mode == .translate ? request.targetLanguage : nil,
            style: styled ? request.style : nil,
            textPreset: request.mode == .dictate || request.mode == .rewrite ? request.options.textPreset?.rawValue : nil,
            rewriteSchema: request.mode == .rewrite ? CloudSpeechProvider.rewriteSchema : nil,
            selectedText: request.mode == .rewrite || request.mode == .ask ? selection : nil,
            context: HeyTypeContext(request.options.context),
            vocabulary: cloudVocabulary ? .cloud : (terms.isEmpty ? .none : .inline(terms)))
    }
}

/// Absent values are left out of the message.
struct CloudSessionStart: Encodable, Sendable {
    var type = "session.start"
    let entryId: String?
    let mode: String
    let languageHint: String?
    let dialectOutput: String
    let writingVariant: String?
    let targetLanguage: String?
    let style: String?
    let textPreset: String?
    let rewriteSchema: String?
    let selectedText: String?
    let context: HeyTypeContext?
    let vocabulary: VocabularySource
}

struct CloudRealtimeCodec: RealtimeCodec {
    let models: [String] = []
    let finishesItself = true
    private let start: CloudSessionStart
    private let onFinal: @Sendable (HeyTypeResult?, String) -> Void
    private var lastSeq: Int64 = 0
    private var committed = ""
    private var output = ""

    init(start: CloudSessionStart, onFinal: @escaping @Sendable (HeyTypeResult?, String) -> Void) {
        self.start = start
        self.onFinal = onFinal
    }

    func opening() -> [RealtimeFrame] {
        guard let data = try? CloudJSON.encoder().encode(start) else { return [] }
        return [.text(String(decoding: data, as: UTF8.self))]
    }
    func audio(_ pcm16k: Data) -> [RealtimeFrame] { [.binary(pcm16k)] }
    func endOfAudio() -> [RealtimeFrame] { [.json(["type": "audio.stop"])] }
    func cancellation() -> [RealtimeFrame] { [.json(["type": "session.cancel"])] }

    private struct Message: Decodable {
        let type: String?
        let seq: Int64?
        let committedText: String?
        let unstableTail: String?
        let delta: String?
        let rawTranscript: String?
        let finalText: String?
        let heytype: HeyTypeResult?
        let code: String?
        let fallback: String?
        let details: CloudErrorDetails?
    }

    mutating func receive(_ frame: RealtimeFrame) -> [RealtimeEvent] {
        guard case .text(let json) = frame,
              let message = try? CloudJSON.decoder().decode(Message.self, from: Data(json.utf8)) else { return [] }
        switch message.type {
        case "session.ready": return [.ready]
        case "transcript.partial":
            guard isNew(message.seq) else { return [] }
            committed = message.committedText ?? committed
            return [.update(StreamingTranscript(committed: committed, tail: message.unstableTail ?? ""))]
        case "transcript.polishing_delta":
            guard isNew(message.seq), let delta = message.delta, !delta.isEmpty else { return [] }
            output += delta
            return [.update(StreamingTranscript(committed: output, kind: .output))]
        case "transcript.final":
            let text = (message.finalText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return [.failure(.fatal(.noTranscript))] }
            onFinal(message.heytype, text)
            let models = message.heytype?.models ?? message.heytype?.calls?.map(\.model) ?? []
            return [.result(RealtimeResult(rawTranscript: message.rawTranscript ?? text, finalText: text,
                                           models: models))]
        case "error":
            let code = message.code ?? "unknown"
            // Anything but an explicit "none" keeps the recording usable.
            guard message.fallback == "none" else { return [.failure(.batch(code))] }
            return [.failure(.fatal(Self.error(code, details: message.details)))]
        default: return []
        }
    }

    private mutating func isNew(_ seq: Int64?) -> Bool {
        guard let seq, seq > lastSeq else { return false }
        lastSeq = seq
        return true
    }

    private static func error(_ code: String, details: CloudErrorDetails?) -> DictationError {
        switch code {
        case "unauthorized", "invalid_token": .signInRequired
        case "invalid_request": .invalidRequest
        case "rate_limited": .rateLimited
        default: CloudErrorMapping.dictationError(CloudAPIError(status: 503, code: code, details: details))
        }
    }
}
