import AVFAudio
import DictationContracts
import Foundation

enum InlineAudio {
    /// Keep the entire five-minute recording below the 10 MB Base64 limit.
    /// Only resample the outgoing copy. A 12 kHz mono WAV uses 9.6 MB after encoding.
    static func wav(_ source: Data) throws -> Data {
        guard source.count > 7_490_000 else { return source }
        let frames = AVAudioFrameCount((source.count - 44) / 2)
        guard let original = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 12_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: original, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: original, frameCapacity: frames),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: frames * 3 / 4 + 1024),
              let inputSamples = input.int16ChannelData?[0], let outputSamples = output.int16ChannelData?[0]
        else { throw DictationError.invalidRequest }
        input.frameLength = frames
        source.withUnsafeBytes { raw in
            UnsafeMutableRawPointer(inputSamples).copyMemory(from: raw.baseAddress!.advanced(by: 44), byteCount: Int(frames) * 2)
        }
        var supplied = false
        let status = converter.convert(to: output, error: nil) { _, state in
            if supplied { state.pointee = .endOfStream; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, abs(Int(output.frameLength) - Int(frames) * 3 / 4) < 64 else {
            throw DictationError.invalidRequest
        }
        let pcm = Array(UnsafeBufferPointer(start: outputSamples, count: Int(output.frameLength)))
        return SpeechAudio.wav(pcm: pcm, sampleRate: 12_000)
    }
}
