import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

/// Near-field whisper / low-volume adaptive gain normalizer for 16 kHz mono Int16 PCM speech buffers.
/// Boosts quiet close-talk speech (`-45 dBFS ..< -21 dBFS`) smoothly up toward `-18.5 dBFS` with soft-knee
/// peak limiting (`-1 dBFS`), while leaving normal/loud speech untouched and gating background room silence
/// so pure noise never triggers ASR silence hallucinations.
public enum WhisperGainNormalizer {
    public struct Metrics: Equatable, Sendable {
        public let noiseFloorDB: Double
        public let activeSpeechDB: Double
        public let appliedGainDB: Double
    }

    /// Normalizes `pcm` in-place when quiet speech with sufficient SNR is detected. Returns diagnostic metrics.
    @discardableResult
    public static func normalize(_ pcm: inout [Int16], sampleRate: Int = 16_000) -> Metrics {
        let frameSize = max(160, sampleRate / 50) // 20 ms frames (320 samples @ 16 kHz)
        guard pcm.count >= frameSize * 5 else {
            return Metrics(noiseFloorDB: -96, activeSpeechDB: -96, appliedGainDB: 0)
        }

        let frameCount = pcm.count / frameSize
        var frameDB = [Double]()
        frameDB.reserveCapacity(frameCount)

        for f in 0..<frameCount {
            let start = f * frameSize
            let end = start + frameSize
            var sumSq = 0.0
            for i in start..<end {
                let norm = Double(pcm[i]) / 32768.0
                sumSq += norm * norm
            }
            let rms = sqrt(sumSq / Double(frameSize))
            let db = 20.0 * log10(max(rms, 1e-5))
            frameDB.append(db)
        }

        let sortedDB = frameDB.sorted()
        let noiseFloorDB = sortedDB[min(sortedDB.count - 1, sortedDB.count * 15 / 100)]
        // Use 90th percentile so short utterances (e.g. 0.4s whisper inside a 2s clip) still register their true speech level
        let activeSpeechDB = sortedDB[min(sortedDB.count - 1, sortedDB.count * 90 / 100)]
        let snrDB = activeSpeechDB - noiseFloorDB
        let framesAboveFloor = frameDB.filter { $0 >= noiseFloorDB + 4.0 && $0 >= -63.0 }.count

        // Guardrails:
        // 1. Pure silence, isolated click, or low-SNR steady room hum (`activeSpeechDB < -62 dBFS`, `< 4` active frames, or `SNR < 4.5 dB`): 0 dB gain!
        // 2. Normal or loud speech (`activeSpeechDB >= -21.0 dBFS`): 0 dB gain (bit-exact passthrough)!
        guard activeSpeechDB >= -62.0,
              activeSpeechDB < -21.0,
              snrDB >= 4.5,
              framesAboveFloor >= 4 else {
            return Metrics(noiseFloorDB: noiseFloorDB, activeSpeechDB: activeSpeechDB, appliedGainDB: 0)
        }

        let targetDB = -18.5
        let appliedGainDB = min(22.0, max(1.5, targetDB - activeSpeechDB))
        let speechGain = pow(10.0, appliedGainDB / 20.0)
        let floorGain = 1.0 + (speechGain - 1.0) * 0.15 // Keep pure noise floor gentle
        let gateThresholdDB = noiseFloorDB + max(3.0, min(6.5, snrDB * 0.32))

        var currentGain = floorGain
        let attackCoeff = 0.35
        let releaseCoeff = 0.08

        for f in 0..<frameCount {
            let desiredGain = frameDB[f] >= gateThresholdDB ? speechGain : floorGain
            let coeff = desiredGain > currentGain ? attackCoeff : releaseCoeff
            currentGain += (desiredGain - currentGain) * coeff

            let start = f * frameSize
            let end = (f == frameCount - 1) ? pcm.count : (start + frameSize)
            for i in start..<end {
                let x = (Double(pcm[i]) / 32768.0) * currentGain
                let limited = softLimit(x)
                let scaled = Int( (limited * 32767.0).rounded() )
                pcm[i] = Int16(max(-32768, min(32767, scaled)))
            }
        }

        return Metrics(noiseFloorDB: noiseFloorDB, activeSpeechDB: activeSpeechDB, appliedGainDB: appliedGainDB)
    }

    @inline(__always)
    fileprivate static func softLimit(_ x: Double) -> Double {
        let knee = 0.78
        let ceiling = 0.92
        let ax = abs(x)
        if ax <= knee { return x }
        let compressed = knee + (ceiling - knee) * tanh((ax - knee) / (ceiling - knee))
        return x >= 0 ? compressed : -compressed
    }
}

/// Stateful causal sliding-window whisper gain processor for live 16 kHz mono Int16 PCM streams (P0-3).
/// Evaluates a 400 ms active speech envelope (20 × 20 ms subframes) against a slowly adapting room noise
/// floor, boosts quiet speech up to `+22.0 dB` with 40 ms attack / 250 ms release smoothing and `0.78..0.92`
/// `tanh` soft peak limiting, and reports whisper enhancement state for HUD feedback.
public struct StreamingWhisperGain: Sendable {
    public struct ChunkOutput: Equatable, Sendable {
        public let samples: [Int16]
        public let appliedGainDB: Double
        public let activeSpeechDB: Double
        public let noiseFloorDB: Double
        public let isWhispering: Bool
    }

    private struct Subframe: Sendable {
        let db: Double
        let zcr: Double
    }

    private let sampleRate: Int
    private let subframeSamples: Int
    private let windowSubframes: Int
    private let floorHistoryLimit: Int
    private let attackCoeff: Double
    private let releaseCoeff: Double

    private var remainder: [Int16] = []
    private var activeWindow: [Subframe] = []
    private var floorHistory: [Double]
    private var currentGain: Double = 1.0
    private var lastAppliedGainDB: Double = 0.0
    private var lastActiveSpeechDB: Double = -96.0
    private var lastNoiseFloorDB: Double = -62.0
    private var whisperHoldSubframes: Int = 0
    public private(set) var isWhispering: Bool = false
    public private(set) var hasDetectedWhisper: Bool = false

    public init(sampleRate: Int = 16_000) {
        let sr = max(8_000, sampleRate)
        self.sampleRate = sr
        self.subframeSamples = max(160, sr / 50) // 20 ms (320 samples @ 16 kHz)
        self.windowSubframes = 20                // 400 ms active envelope window
        self.floorHistoryLimit = 150             // 3.0 s rolling noise floor history
        let dt = Double(self.subframeSamples) / Double(sr)
        // 40 ms attack, 250 ms release
        self.attackCoeff = 1.0 - exp(-dt / 0.040)
        self.releaseCoeff = 1.0 - exp(-dt / 0.250)
        // Seed initial room floor conservatively so whisper starting on the first frame boosts within second 1.
        self.floorHistory = Array(repeating: -62.0, count: 6)
    }

    /// Processes a chunk of 16 kHz mono Int16 PCM samples in-order and returns the gain-adjusted samples.
    /// Output sample count equals input sample count on every call (no framing delay).
    public mutating func process(_ input: [Int16]) -> ChunkOutput {
        guard !input.isEmpty else {
            return ChunkOutput(
                samples: [],
                appliedGainDB: lastAppliedGainDB,
                activeSpeechDB: lastActiveSpeechDB,
                noiseFloorDB: lastNoiseFloorDB,
                isWhispering: isWhispering
            )
        }

        var output = input
        var cursor = 0
        while cursor < output.count {
            let end = min(output.count, cursor + subframeSamples)
            let count = end - cursor
            var sumSq = 0.0
            var crossings = 0
            var prev = cursor > 0 ? output[cursor - 1] : (remainder.last ?? output[cursor])
            for i in cursor..<end {
                let s = output[i]
                let norm = Double(s) / 32768.0
                sumSq += norm * norm
                if (s >= 0 && prev < 0) || (s < 0 && prev >= 0) {
                    crossings += 1
                }
                prev = s
            }
            let rms = sqrt(sumSq / Double(count))
            let db = 20.0 * log10(max(rms, 1e-5))
            let zcr = Double(crossings) / Double(count)

            let startGain = currentGain
            updateEnvelope(subframe: Subframe(db: db, zcr: zcr), fullSubframe: count == subframeSamples)
            let endGain = currentGain

            if startGain != 1.0 || endGain != 1.0 {
                let invCount = 1.0 / Double(max(1, count))
                for i in cursor..<end {
                    let t = Double(i - cursor + 1) * invCount
                    let g = startGain + (endGain - startGain) * t
                    let x = (Double(output[i]) / 32768.0) * g
                    let limited = WhisperGainNormalizer.softLimit(x)
                    let scaled = Int((limited * 32767.0).rounded())
                    output[i] = Int16(max(-32768, min(32767, scaled)))
                }
            }
            cursor = end
        }
        remainder = [input[input.count - 1]]

        return ChunkOutput(
            samples: output,
            appliedGainDB: lastAppliedGainDB,
            activeSpeechDB: lastActiveSpeechDB,
            noiseFloorDB: lastNoiseFloorDB,
            isWhispering: isWhispering
        )
    }

    /// Processes a raw PCM16LE `Data` chunk and returns gain-adjusted `Data`.
    public mutating func process(_ pcm16le: Data) -> Data {
        guard pcm16le.count >= 2 else { return pcm16le }
        let samples = RealtimeAudio.samples(pcm16le)
        let out = process(samples)
        return RealtimeAudio.data(out.samples)
    }

    /// Visual level curve mapping `[0, 1]` linear meter amplitude with automatic square-root sensitivity boost during whisper.
    public static func visualLevel(_ linearLevel: Double, isWhispering: Bool) -> Double {
        let clamped = min(1.0, max(0.0, linearLevel))
        return isWhispering ? sqrt(clamped) : clamped
    }

    private mutating func updateEnvelope(subframe: Subframe, fullSubframe: Bool) {
        activeWindow.append(subframe)
        if activeWindow.count > windowSubframes {
            activeWindow.removeFirst(activeWindow.count - windowSubframes)
        }

        // Only fold quiet or steady background frames into the noise-floor distribution so continuous close-talk
        // whisper doesn't drag the floor up to the speech level, while steady room hum still adapts within ~1.5 s.
        if fullSubframe && (subframe.db < -44.0 || subframe.zcr < 0.025) {
            floorHistory.append(subframe.db)
            if floorHistory.count > floorHistoryLimit {
                floorHistory.removeFirst(floorHistory.count - floorHistoryLimit)
            }
        }

        let sortedFloor = floorHistory.sorted()
        let noiseFloorDB = sortedFloor[min(sortedFloor.count - 1, sortedFloor.count * 15 / 100)]
        let sortedWindowDB = activeWindow.map(\.db).sorted()
        let activeSpeechDB = sortedWindowDB[min(sortedWindowDB.count - 1, sortedWindowDB.count * 90 / 100)]
        let snrDB = activeSpeechDB - noiseFloorDB
        let activeFrames = activeWindow.filter { $0.db >= noiseFloorDB + 4.0 && $0.db >= -62.0 }

        lastNoiseFloorDB = noiseFloorDB
        lastActiveSpeechDB = activeSpeechDB

        let targetDB = -18.5
        let desiredGain: Double
        if activeSpeechDB >= -62.0, activeSpeechDB < -21.0, snrDB >= 4.5, activeFrames.count >= 4 {
            let gainDB = min(22.0, max(1.5, targetDB - activeSpeechDB))
            let speechGain = pow(10.0, gainDB / 20.0)
            let floorGain = 1.0 + (speechGain - 1.0) * 0.15
            let gateThresholdDB = noiseFloorDB + max(3.0, min(6.5, snrDB * 0.32))
            desiredGain = subframe.db >= gateThresholdDB ? speechGain : floorGain
            lastAppliedGainDB = gainDB
        } else {
            desiredGain = 1.0
            lastAppliedGainDB = 0.0
        }

        let coeff = desiredGain > currentGain ? attackCoeff : releaseCoeff
        currentGain += (desiredGain - currentGain) * coeff
        if abs(currentGain - 1.0) < 1e-4 && desiredGain == 1.0 {
            currentGain = 1.0
        }

        // Whisper HUD detection: sustained 400 ms active speech in -58..-26 dBFS with valid SNR (and breathy ZCR or quiet speech).
        let avgZCR = activeFrames.isEmpty ? 0.0 : activeFrames.map(\.zcr).reduce(0.0, +) / Double(activeFrames.count)
        let meetsWhisperProfile = activeWindow.count >= 10
            && activeFrames.count >= 6
            && activeSpeechDB >= -58.0
            && activeSpeechDB <= -26.0
            && snrDB >= 4.5
            && (avgZCR >= 0.025 || activeSpeechDB <= -30.0)

        if meetsWhisperProfile {
            whisperHoldSubframes = 30 // 600 ms hold hysteresis to prevent badge flicker between syllables
            isWhispering = true
            hasDetectedWhisper = true
        } else if whisperHoldSubframes > 0 {
            whisperHoldSubframes -= 1
            if whisperHoldSubframes == 0 {
                isWhispering = false
            }
        } else {
            isWhispering = false
        }
    }
}
