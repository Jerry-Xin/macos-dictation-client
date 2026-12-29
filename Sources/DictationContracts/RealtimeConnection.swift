import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).
// Protocol logic only. The WebSocket itself is `URLSessionRealtimeSocket` in HeyTypeCloud, so nothing in
// this module (which the keyboard extension links) can open a connection.

// MARK: - Transport

public enum RealtimeFrame: Equatable, Sendable {
    case text(String)
    case binary(Data)

    public static func json(_ object: [String: Any]) -> RealtimeFrame {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return .text(String(decoding: data, as: UTF8.self))
    }

    /// Some services send their JSON in binary frames.
    public var object: [String: Any]? {
        let data: Data
        switch self {
        case .text(let value): data = Data(value.utf8)
        case .binary(let value): data = value
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

public struct RealtimeEndpoint: Equatable, Sendable {
    public var url: URL
    public var headers: [String: String]
    public init(url: URL, headers: [String: String]) {
        self.url = url
        self.headers = headers
    }
}

public enum RealtimeSocketError: Error, Equatable, Sendable {
    /// The server answered the upgrade with an HTTP status instead.
    case handshake(status: Int)
    case closed(code: Int)
    case network
}

public protocol RealtimeSocket: Sendable {
    func send(_ frame: RealtimeFrame) async throws
    func receive() async throws -> RealtimeFrame
    func ping() async throws
    func close() async
}

/// Opens a socket and returns after a successful upgrade.
public typealias RealtimeConnector = @Sendable (RealtimeEndpoint) async throws -> any RealtimeSocket

// MARK: - Codec

public enum RealtimeEvent: Equatable, Sendable {
    /// Audio may be sent now.
    case ready
    case update(StreamingTranscript)
    /// The recognizer has returned everything after the end of the audio.
    case transcriptComplete
    /// The service finished all steps itself (HeyType Cloud, or a model that writes the result directly).
    case result(RealtimeResult)
    case failure(RealtimeFailure)
}

/// One provider's messages. A pure state machine: frames in, frames and events out.
public protocol RealtimeCodec: Sendable {
    var models: [String] { get }
    /// For services without a reliable end marker: how long without new text counts as the end.
    var drainWindow: TimeInterval? { get }
    /// `true`: the service runs every step and sends `.result`.
    var finishesItself: Bool { get }
    /// After `endOfAudio`: nothing is outstanding. Covers audio that ended exactly at a finished segment.
    var isTranscriptComplete: Bool { get }
    mutating func opening() -> [RealtimeFrame]
    mutating func audio(_ pcm16k: Data) -> [RealtimeFrame]
    mutating func endOfAudio() -> [RealtimeFrame]
    /// Sent before closing a cancelled session.
    mutating func cancellation() -> [RealtimeFrame]
    /// Unknown messages and fields are ignored.
    mutating func receive(_ frame: RealtimeFrame) -> [RealtimeEvent]
}

public extension RealtimeCodec {
    var drainWindow: TimeInterval? { nil }
    var finishesItself: Bool { false }
    var isTranscriptComplete: Bool { false }
    mutating func cancellation() -> [RealtimeFrame] { [] }
}

public struct RealtimeTimeouts: Sendable {
    /// Until the service accepts audio.
    public var ready: TimeInterval = 5
    /// For the complete first draft after the end of the audio (or after the last new text).
    public var transcript: TimeInterval = 8
    /// The same for a result made by the service, and the limit for a required second step.
    public var result: TimeInterval = 20
    /// For the second model. Afterwards the first draft is delivered, so no words are lost.
    public var polish: TimeInterval = 3
    public var ping: TimeInterval = 10

    public init() {}
}

/// Turns the first draft into the final text. Streams partial output for answers and translations.
public struct RealtimeSecondStep: Sendable {
    public typealias Output = @Sendable (String) -> Void
    public let model: String
    /// `true`: the first draft is not a usable result (a question, or the source language of a translation).
    public let isRequired: Bool
    public let run: @Sendable (_ transcript: String, _ onOutput: @escaping Output) async throws -> String

    public init(model: String, isRequired: Bool, run: @escaping @Sendable (String, @escaping Output) async throws -> String) {
        self.model = model
        self.isRequired = isRequired
        self.run = run
    }
}

// MARK: - Session

/// Runs a codec on a socket: buffers audio until the service is ready, keeps the connection alive, reports
/// text, and combines the first draft with the second step.
public actor RealtimeConnection<Codec: RealtimeCodec>: RealtimeSpeechSession {
    public nonisolated let updates: AsyncStream<StreamingTranscript>
    private let continuation: AsyncStream<StreamingTranscript>.Continuation
    private let connect: @Sendable () async throws -> any RealtimeSocket
    private let step: RealtimeSecondStep?
    private let trace: RequestTrace?
    private let timeouts: RealtimeTimeouts
    private let gate: NetworkGate

    private var codec: Codec
    private var socket: (any RealtimeSocket)?
    private var outbox: [RealtimeFrame] = []
    private var backlog: [Data] = []
    private var backlogBytes = 0
    private var trailingByte: UInt8?
    private var isReady = false
    private var isSending = false
    private var audioEnded = false
    private var transcript = StreamingTranscript()
    private var lastActivity = ProcessInfo.processInfo.systemUptime
    private var transcriptComplete = false
    private var result: RealtimeResult?
    private var failure: Error?
    private var tasks: [Task<Void, Never>] = []
    private var gateObserver: UUID?

    public init(codec: Codec, step: RealtimeSecondStep? = nil, trace: RequestTrace? = nil,
                timeouts: RealtimeTimeouts = RealtimeTimeouts(), gate: NetworkGate = .shared,
                connect: @escaping @Sendable () async throws -> any RealtimeSocket) {
        self.codec = codec
        self.step = step
        self.trace = trace
        self.timeouts = timeouts
        self.gate = gate
        self.connect = connect
        var stream: AsyncStream<StreamingTranscript>.Continuation!
        updates = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { stream = $0 }
        continuation = stream
    }

    /// Starts connecting in the background.
    public func start() {
        guard tasks.isEmpty, failure == nil else { return }
        gateObserver = gate.onBlock { [weak self] in
            Task { await self?.fail(NetworkBlockedError()) }
        }
        tasks.append(Task { await self.run() })
        tasks.append(Task {
            try? await Task.sleep(nanoseconds: Self.nanoseconds(self.timeouts.ready))
            if !Task.isCancelled { self.failIfNotReady() }
        })
    }

    public func send(_ pcm16k: Data) async throws {
        if let failure { throw failure }
        guard !audioEnded, !pcm16k.isEmpty else { return }
        var combined = Data()
        if let saved = trailingByte {
            combined.reserveCapacity(pcm16k.count + 1)
            combined.append(saved)
            combined.append(pcm16k)
            trailingByte = nil
        } else {
            combined = pcm16k
        }
        if combined.count % 2 != 0 {
            trailingByte = combined.removeLast()
        }
        guard !combined.isEmpty else { return }
        for piece in Self.pieces(combined) {
            if isReady {
                outbox += codec.audio(piece)
            } else {
                backlog.append(piece)
                backlogBytes += piece.count
                if backlogBytes > RealtimeAudio.maximumBacklogBytes {
                    fail(RealtimeFailure.batch("backlog_full"))
                    throw failure ?? RealtimeFailure.batch("backlog_full")
                }
            }
        }
        flush()
    }

    public func finish() async throws -> RealtimeResult {
        try await withTaskCancellationHandler {
            let outcome: Result<RealtimeResult, Error>
            do { outcome = .success(try await complete()) } catch { outcome = .failure(error) }
            await shutDown()
            return try outcome.get()
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    public func cancel() async {
        guard failure == nil, result == nil else { return await shutDown() }
        let goodbye = codec.cancellation()
        failure = CancellationError()
        if let socket { for frame in goodbye { try? await socket.send(frame) } }
        await shutDown()
    }

    // MARK: Connection

    private func run() async {
        do {
            try gate.check()
            let socket = try await connect()
            guard failure == nil else { return await socket.close() }
            self.socket = socket
            outbox = codec.opening() + outbox
            flush()
            tasks.append(Task { await self.keepAlive(socket) })
            while failure == nil, result == nil {
                let frame = try await socket.receive()
                handle(codec.receive(frame))
            }
        } catch {
            fail(Self.lostConnection(error))
        }
    }

    private static func lostConnection(_ error: Error) -> Error {
        switch error {
        case is NetworkBlockedError, is RealtimeFailure: error
        case RealtimeSocketError.handshake(let status): RealtimeFailure.batch("http_\(status)")
        case RealtimeSocketError.closed(let code): RealtimeFailure.batch("closed_\(code)")
        default: RealtimeFailure.batch("network")
        }
    }

    private func handle(_ events: [RealtimeEvent]) {
        for event in events {
            guard failure == nil, result == nil else { return }
            switch event {
            case .ready:
                guard !isReady else { continue }
                isReady = true
                for piece in backlog { outbox += codec.audio(piece) }
                backlog = []
                backlogBytes = 0
                if audioEnded { outbox += codec.endOfAudio() }
                flush()
            case .update(let value):
                lastActivity = ProcessInfo.processInfo.systemUptime
                publish(value)
            case .transcriptComplete:
                transcriptComplete = true
            case .result(let value):
                result = value
            case .failure(let reason):
                fail(reason)
            }
        }
    }

    private func publish(_ value: StreamingTranscript) {
        guard value != transcript else { return }
        transcript = value
        continuation.yield(value)
    }

    /// One frame at a time and in order, without making `send` wait for the network.
    private func flush() {
        guard !isSending, let socket, !outbox.isEmpty else { return }
        isSending = true
        tasks.append(Task {
            while self.failure == nil, !self.outbox.isEmpty {
                let frame = self.outbox.removeFirst()
                do {
                    try self.gate.check()
                    try await socket.send(frame)
                } catch {
                    self.fail(Self.lostConnection(error))
                }
            }
            self.isSending = false
        })
    }

    private func keepAlive(_ socket: any RealtimeSocket) async {
        while failure == nil {
            try? await Task.sleep(nanoseconds: Self.nanoseconds(timeouts.ping))
            guard !Task.isCancelled, failure == nil else { return }
            do { try await socket.ping() } catch { return fail(Self.lostConnection(error)) }
        }
    }

    private func failIfNotReady() {
        if !isReady { fail(RealtimeFailure.batch("ready_timeout")) }
    }

    private func fail(_ error: Error) {
        guard failure == nil, result == nil else { return }
        failure = error
        outbox = []
        backlog = []
        trailingByte = nil
        // Readers learn at once that no more text will come; `finish` reports the reason.
        continuation.finish()
    }

    private func shutDown() async {
        if let gateObserver { gate.removeObserver(gateObserver) }
        gateObserver = nil
        continuation.finish()
        for task in tasks { task.cancel() }
        tasks = []
        let closing = socket
        socket = nil
        await closing?.close()
    }

    // MARK: Completion

    private func complete() async throws -> RealtimeResult {
        if let failure { throw failure }
        if !audioEnded {
            audioEnded = true
            lastActivity = ProcessInfo.processInfo.systemUptime
            if isReady {
                outbox += codec.endOfAudio()
                flush()
            }
        }
        let started = ProcessInfo.processInfo.systemUptime
        while result == nil, !transcriptComplete, !(isReady && codec.isTranscriptComplete) {
            if let failure { throw failure }
            // Any new text restarts the clock, so a long answer is not cut off.
            let quiet = ProcessInfo.processInfo.systemUptime - max(started, lastActivity)
            if isReady, outbox.isEmpty, !isSending, let window = codec.drainWindow, quiet >= window { break }
            if quiet >= (codec.finishesItself ? timeouts.result : timeouts.transcript) {
                throw RealtimeFailure.batch("result_timeout")
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if let failure { throw failure }
        if let result {
            for (index, model) in result.models.enumerated() {
                trace?.record(model, transcript: index > 0 ? result.rawTranscript : nil)
            }
            return result
        }

        let raw = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        for model in codec.models { trace?.record(model) }
        guard !raw.isEmpty else { throw DictationError.noTranscript }
        guard let step else { return RealtimeResult(rawTranscript: raw, finalText: raw, models: codec.models) }
        do {
            let final = try await runStep(step, raw)
            trace?.record(step.model, transcript: raw)
            return RealtimeResult(rawTranscript: raw, finalText: final, models: codec.models + [step.model])
        } catch {
            if let failure { throw failure }
            if step.isRequired { throw error is DictationError ? error : RealtimeFailure.batch("second_step") }
            return RealtimeResult(rawTranscript: raw, finalText: raw, models: codec.models)
        }
    }

    private func runStep(_ step: RealtimeSecondStep, _ raw: String) async throws -> String {
        try gate.check()
        let limit = step.isRequired ? timeouts.result : timeouts.polish
        let work = Task { try await step.run(raw) { text in Task { await self.stepOutput(text) } } }
        let timer = Task {
            try? await Task.sleep(nanoseconds: Self.nanoseconds(limit))
            work.cancel()
        }
        defer { timer.cancel() }
        tasks.append(Task { await self.cancelOnFailure(work) })
        let text = try await work.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw DictationError.noTranscript }
        return text
    }

    private func cancelOnFailure(_ work: Task<String, Error>) async {
        while failure == nil, !Task.isCancelled { try? await Task.sleep(nanoseconds: 50_000_000) }
        work.cancel()
    }

    /// `text` is the whole output so far. Callbacks may arrive out of order, so shorter text is old text.
    private func stepOutput(_ text: String) {
        guard failure == nil, transcript.kind == .speech || text.count > transcript.text.count else { return }
        publish(StreamingTranscript(committed: text, kind: .output))
    }

    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 { UInt64(max(0, seconds) * 1_000_000_000) }

    private static func pieces(_ data: Data) -> [Data] {
        guard data.count > RealtimeAudio.maximumFrameBytes else { return [data] }
        return stride(from: 0, to: data.count, by: RealtimeAudio.maximumFrameBytes).map { offset in
            let start = data.startIndex + offset
            return Data(data[start..<min(start + RealtimeAudio.maximumFrameBytes, data.endIndex)])
        }
    }
}
