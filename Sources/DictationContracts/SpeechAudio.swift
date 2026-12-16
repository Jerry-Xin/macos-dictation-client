import Accelerate
import Foundation

/// The recorder and the encrypted history store both produce this exact
/// 44-byte-header, mono, 16-bit little-endian PCM format. No audio import here.
public enum SpeechAudio {
    public static let maximumDuration: TimeInterval = 300
    public static let sampleRate = 16_000
    public static let maximumSamples = Int(maximumDuration) * sampleRate
    private static let headerBytes = 44
    private static let bytesPerSample = MemoryLayout<Int16>.size

    public static func inspect(_ wav: Data) throws -> AudioRecording {
        guard valid(wav) else { throw DictationError.invalidRequest }
        let count = (wav.count - headerBytes) / bytesPerSample
        return AudioRecording(wav: wav, duration: Double(count) / Double(sampleRate),
                              hasSpeech: wav.withUnsafeBytes(containsVoice))
    }

    public static func wav(pcm: [Int16], sampleRate: Int = SpeechAudio.sampleRate) -> Data {
        guard [12_000, Self.sampleRate].contains(sampleRate), !pcm.isEmpty, pcm.count <= maximumSamples else { return Data() }
        var result = header(pcmBytes: pcm.count * bytesPerSample, sampleRate: sampleRate)
        result.reserveCapacity(headerBytes + pcm.count * bytesPerSample)
        // Supported Apple Silicon machines are little-endian.
        pcm.withUnsafeBytes { result.append(contentsOf: $0) }
        return result
    }

    /// Only call on the original recording at the point of dispatch.
    /// The timeline and bytes in history remain those of the input.
    public static func paddedForDictation(_ wav: Data) -> Data {
        let before = sampleRate / 2 * bytesPerSample
        let after = sampleRate * bytesPerSample
        guard valid(wav), wav.count + before + after <= 10 * 1024 * 1024 else { return wav }
        let bytes = wav.count - headerBytes + before + after
        var result = header(pcmBytes: bytes)
        result.reserveCapacity(headerBytes + bytes)
        result.append(Data(count: before))
        result.append(wav.dropFirst(headerBytes))
        result.append(Data(count: after))
        return result
    }

    private static func valid(_ wav: Data) -> Bool {
        let payload = wav.count - headerBytes
        return payload > 0 && payload <= maximumSamples * bytesPerSample &&
            payload.isMultiple(of: bytesPerSample) && wav.prefix(headerBytes) == header(pcmBytes: payload)
    }

    private static func header(pcmBytes: Int, sampleRate: Int = SpeechAudio.sampleRate) -> Data {
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) }
        }
        append(UInt32(36 + pcmBytes))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // Linear PCM
        append(UInt16(1)) // Mono
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * bytesPerSample))
        append(UInt16(bytesPerSample))
        append(UInt16(bytesPerSample * 8))
        data.append(contentsOf: "data".utf8)
        append(UInt32(pcmBytes))
        return data
    }

    /// 40 ms frames. Average groups of four PCM samples for a 4 kHz
    /// analysis signal, remove DC and look for voiced periodicity. Require
    /// three voiced frames within 400 ms, so isolated clicks cannot add up
    /// over a long recording. Analysis never chops or normalizes user audio.
    private static func containsVoice(_ input: UnsafeRawBufferPointer) -> Bool {
        let frameSamples = 160
        let frameBytes = frameSamples * 4 * bytesPerSample
        var window = [Float](repeating: 0, count: frameSamples)
        var recent: UInt16 = 0
        var varying: UInt16 = 0
        var previousEnergy: Float = 0
        for start in stride(from: headerBytes, through: input.count - frameBytes, by: frameBytes) {
            recent = (recent << 1) & 0x3ff
            varying = (varying << 1) & 0x3ff
            var mean: Float = 0
            for i in 0..<frameSamples {
                let offset = start + 8 * i
                var sum: Int32 = 0
                for j in 0..<4 {
                    sum += Int32(input.loadUnaligned(fromByteOffset: offset + j * 2, as: Int16.self))
                }
                window[i] = Float(sum) * 0.25
                mean += window[i]
            }
            mean /= Float(frameSamples)
            var energy: Float = 0
            var peak: Float = 0
            for i in 0..<frameSamples {
                window[i] -= mean
                energy += window[i] * window[i]
                peak = max(peak, abs(window[i]))
            }
            // Low floor for quiet speech. Requiring a peak in the normalized
            // autocorrelation rejects persistent broadband noise above it.
            guard energy >= 24 * 24 * Float(frameSamples) else { continue }
            if window.withUnsafeBufferPointer({ isVoiced($0, energy: energy) }) {
                // A steady single-frequency hum can be strongly periodic as
                // well. Look for changing energy or a higher crest factor
                // than a sinusoid in at least one of the voiced frames.
                if peak * peak * Float(frameSamples) > energy * 2.8 ||
                    (recent != 0 && max(previousEnergy, energy) > 1.6 * min(previousEnergy, energy)) {
                    varying |= 1
                }
                previousEnergy = energy
                recent |= 1
                if recent.nonzeroBitCount >= 3 && varying != 0 { return true }
            }
        }
        return false
    }

    private static func isVoiced(_ frame: UnsafeBufferPointer<Float>, energy: Float) -> Bool {
        guard let first = frame.baseAddress else { return false }
        // 4 kHz / [9 ... 57] samples covers approximately 70 ... 444 Hz.
        // Normalize against full-frame energy to suppress correlations from
        // short impulses at the edges and avoid dividing by zero.
        for lag in 9...57 {
            var corr: Float = 0
            vDSP_dotpr(first, 1, first + lag, 1, &corr, vDSP_Length(frame.count - lag))
            if corr > energy * 0.40 { return true }
        }
        return false
    }
}
