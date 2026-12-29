import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

// MARK: - Session contracts

/// The whole live text at one moment, never a fragment. Screen text = `committed + tail`.
public struct StreamingTranscript: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// What the user is saying.
        case speech
        /// What the model writes: an answer or a translation.
        case output
    }

    /// Only grows within one `kind`.
    public var committed: String
    /// Replaced as a whole by each update.
    public var tail: String
    public var kind: Kind

    public init(committed: String = "", tail: String = "", kind: Kind = .speech) {
        self.committed = committed
        self.tail = tail
        self.kind = kind
    }

    public var text: String { committed + tail }
    public var isEmpty: Bool { committed.isEmpty && tail.isEmpty }

    /// Whether this text belongs in the target field. Spoken questions, edit instructions and the source
    /// language of a translation are shown in the capsule or keyboard bar only.
    public func belongsInField(for mode: DictationMode) -> Bool {
        switch mode {
        case .dictate, .verbatim: true
        case .ask, .translate: kind == .output
        case .rewrite: false
        }
    }
}

/// `request.audio` is empty; everything else has the meaning it has for a batch request, including
/// `request.trace` and `request.entryID`.
public struct RealtimeRequest: Sendable {
    public let request: ProviderRequest
    /// `false` skips the second model for dictation and delivers the first draft.
    public let polish: Bool

    public init(_ request: ProviderRequest, polish: Bool = true) {
        self.request = request
        self.polish = polish
    }
}

public struct RealtimeResult: Equatable, Sendable {
    public let rawTranscript: String
    public let finalText: String
    /// Models used, in order. Also recorded in `request.trace`.
    public let models: [String]

    public init(rawTranscript: String, finalText: String, models: [String]) {
        self.rawTranscript = rawTranscript
        self.finalText = finalText
        self.models = models
    }
}

/// How a realtime session ends without a result.
public enum RealtimeFailure: Error, Equatable, Sendable {
    /// Send the complete local recording through the batch request with the same entry ID. The code is for logs.
    case batch(String)
    /// Show this error. A batch request would fail in the same way.
    case fatal(DictationError)
}

public protocol RealtimeSpeechProvider: Sendable {
    /// `false` means "use the batch request" (no realtime model, unsupported region, feature switched off).
    func supports(_ request: RealtimeRequest) -> Bool
    /// Returns at once. The connection is made in the background while the session buffers audio.
    func open(_ request: RealtimeRequest, credential: String) async throws -> any RealtimeSpeechSession
}

public extension RealtimeSpeechProvider {
    func supports(_ request: RealtimeRequest) -> Bool { true }
}

public protocol RealtimeSpeechSession: Sendable {
    /// 16 kHz mono PCM16LE. Never waits for the network. Throws `RealtimeFailure` once the session is lost.
    func send(_ pcm16k: Data) async throws
    /// Ends the audio and waits for the result. Throws `RealtimeFailure`, `DictationError.noTranscript`
    /// or `CancellationError`.
    func finish() async throws -> RealtimeResult
    func cancel() async
    /// Latest state only: a slow reader skips intermediate versions. Finishes when the session ends.
    var updates: AsyncStream<StreamingTranscript> { get }
}

// MARK: - Minimal edits

/// Delete `deleteCount` visible characters before the cursor, then insert.
public struct TextEdit: Equatable, Sendable {
    public let deleteCount: Int
    public let insert: String

    public init(deleteCount: Int, insert: String) {
        self.deleteCount = deleteCount
        self.insert = insert
    }

    public var isEmpty: Bool { deleteCount == 0 && insert.isEmpty }

    public func applied(to text: String) -> String { String(text.dropLast(deleteCount)) + insert }
}

public enum StreamingDiff {
    /// The part both texts start with. Compared by `Character`, so emoji sequences, surrogate pairs and
    /// combining marks are never split. Canonically equal but differently encoded characters count as changed.
    public static func commonPrefix(_ old: String, _ new: String) -> String {
        var a = old.startIndex, b = new.startIndex
        while a < old.endIndex, b < new.endIndex {
            let nextA = old.index(after: a), nextB = new.index(after: b)
            guard old[a..<nextA].utf8.elementsEqual(new[b..<nextB].utf8) else { break }
            a = nextA
            b = nextB
        }
        return String(old[..<a])
    }

    /// The smallest suffix edit that turns `old` into `new`.
    public static func edit(from old: String, to new: String) -> TextEdit {
        let shared = commonPrefix(old, new).count
        return TextEdit(deleteCount: old.count - shared, insert: String(new.dropFirst(shared)))
    }
}

/// Decides what may be written into the field while the user speaks. No I/O: the caller performs each edit
/// it gets, or drops the whole session.
public struct StreamingTextPlan: Equatable, Sendable {
    public static let maximumBacktrack = 24
    private static let continuationAnchorLength = 4
    private static let maximumContinuationTailDrop = 6
    private static let maximumAnchorShift = 16

    /// What this session has written into the field so far.
    public private(set) var written = ""
    /// A line break was reached: the rest is written once at the end.
    public private(set) var isPaused = false

    public init() {}

    /// `nil` = nothing to do now. Never contains a line break and never deletes more than `maximumBacktrack` characters.
    /// When an upstream model retroactively inserts punctuation or revises a homophone deeper than `maximumBacktrack`
    /// while the user keeps speaking, anchors on the recent tail of `written` so newly spoken words keep streaming
    /// live and defers the deep prefix repair to `finish(_:)`.
    public mutating func update(_ text: String) -> TextEdit? {
        var visible = text
        if let newline = text.firstIndex(where: \.isNewline) {
            visible = String(text[..<newline])
            isPaused = true
        } else {
            isPaused = false
        }
        let edit = StreamingDiff.edit(from: written, to: visible)
        guard !edit.isEmpty else { return nil }
        if edit.deleteCount <= Self.maximumBacktrack {
            // The next character may still join the last one (combining marks, emoji sequences).
            written = visible
            return edit
        }
        if let tailEdit = Self.continuationTailEdit(from: written, to: visible) {
            written = tailEdit.applied(to: written)
            return tailEdit
        }
        return nil
    }

    private static func continuationTailEdit(from old: String, to new: String) -> TextEdit? {
        let oldChars = Array(old)
        let newChars = Array(new)
        let anchorLen = continuationAnchorLength
        guard oldChars.count >= anchorLen, newChars.count >= anchorLen else { return nil }

        let maxDrop = min(maximumContinuationTailDrop, oldChars.count - anchorLen)
        for tailDrop in 0...maxDrop {
            let anchorEnd = oldChars.count - tailDrop
            let anchorStart = anchorEnd - anchorLen
            let anchor = oldChars[anchorStart..<anchorEnd]

            let minStart = max(0, anchorStart - maximumAnchorShift)
            let maxStart = min(newChars.count - anchorLen, anchorStart + maximumAnchorShift)
            guard minStart <= maxStart else { continue }

            var candidate = maxStart
            while candidate >= minStart {
                if newChars[candidate..<(candidate + anchorLen)].elementsEqual(anchor) {
                    let insertSlice = newChars[(candidate + anchorLen)...]
                    guard insertSlice.count > tailDrop else { break }
                    return TextEdit(deleteCount: tailDrop, insert: String(insertSlice))
                }
                candidate -= 1
            }
        }
        return nil
    }

    /// The correction after the user stops, without a limit on its length.
    public mutating func finish(_ final: String) -> TextEdit {
        let edit = StreamingDiff.edit(from: written, to: final)
        written = final
        return edit
    }

    /// The edit that removes everything this session wrote.
    public mutating func removeAll() -> TextEdit {
        let edit = TextEdit(deleteCount: written.count, insert: "")
        written = ""
        return edit
    }
}

// MARK: - Audio framing

public enum RealtimeAudio {
    public static let bytesPerSecond = SpeechAudio.sampleRate * 2
    /// 100 ms.
    public static let frameBytes = bytesPerSecond / 10
    /// Audio kept while connecting: 5 s.
    public static let maximumBacklogBytes = bytesPerSecond * 5
    public static let maximumFrameBytes = 32_768

    public static func data(_ samples: [Int16]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            data.append(UInt8(truncatingIfNeeded: sample))
            data.append(UInt8(truncatingIfNeeded: sample >> 8))
        }
        return data
    }

    public static func samples(_ data: Data) -> [Int16] {
        var result = [Int16]()
        result.reserveCapacity(data.count / 2)
        var low: UInt8?
        for byte in data {
            if let first = low {
                result.append(Int16(bitPattern: UInt16(first) | UInt16(byte) << 8))
                low = nil
            } else {
                low = byte
            }
        }
        return result
    }
}

/// Collects converted samples of any length into 100 ms frames.
public struct PCMFramer: Sendable {
    private var pending: [Int16] = []
    private let frameSamples = RealtimeAudio.frameBytes / 2

    public init() {}

    public mutating func append(_ samples: [Int16]) -> [[Int16]] {
        pending += samples
        var frames: [[Int16]] = []
        var start = 0
        while pending.count - start >= frameSamples {
            frames.append(Array(pending[start..<start + frameSamples]))
            start += frameSamples
        }
        pending.removeFirst(start)
        return frames
    }

    /// The last, shorter frame.
    public mutating func flush() -> [Int16]? {
        defer { pending = [] }
        return pending.isEmpty ? nil : pending
    }
}

/// Stateful linear 16 kHz to 24 kHz conversion (OpenAI realtime accepts 24 kHz only).
/// Converting in pieces gives exactly the same samples as converting in one go.
public struct PCMUpsampler24k: Sendable {
    private var last: Int16 = 0
    private var consumed = 0
    private var produced = 0

    public init() {}

    public mutating func convert(_ input: [Int16]) -> [Int16] {
        guard !input.isEmpty else { return [] }
        var output = [Int16]()
        output.reserveCapacity(input.count * 3 / 2 + 1)
        func sample(_ index: Int) -> Int { Int(index < consumed ? last : input[index - consumed]) }
        while true {
            // Output n lies at input position n * 2 / 3.
            let index = produced * 2 / 3, third = produced * 2 % 3
            guard index + (third > 0 ? 1 : 0) < consumed + input.count else { break }
            let a = sample(index)
            let value = third == 0 ? Double(a) : Double(a) + Double(sample(index + 1) - a) * Double(third) / 3
            output.append(Int16(value.rounded()))
            produced += 1
        }
        last = input[input.count - 1]
        consumed += input.count
        return output
    }
}

/// Finds a pause of at least 800 ms after speech, for protocols without server-side segmentation.
public struct PauseDetector: Sendable {
    private let pauseSamples: Int
    private let threshold: Double
    private var quiet = 0
    private var heardSpeech = false

    public init(pause: TimeInterval = 0.8, thresholdDB: Double = -45) {
        pauseSamples = Int(pause * Double(SpeechAudio.sampleRate))
        threshold = pow(10, thresholdDB / 20) * 32_768
    }

    /// `true` once per pause.
    public mutating func isPause(after samples: [Int16]) -> Bool {
        guard !samples.isEmpty else { return false }
        let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
        if energy.squareRoot() >= threshold {
            quiet = 0
            heardSpeech = true
            return false
        }
        quiet += samples.count
        guard heardSpeech, quiet >= pauseSamples else { return false }
        heardSpeech = false
        return true
    }
}
