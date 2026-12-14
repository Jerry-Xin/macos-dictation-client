import Foundation
import XCTest
import DictationContracts
@testable import AudioCapture

final class SpeechAudioTests: XCTestCase {
    private func voiced(gain: Double = 1) -> [Int16] {
        (0..<16_000).map { i in
            let phase = Double(i) * 0.0707
            return Int16(gain * 2200 * sin(phase) * (1 + 0.6 * sin(phase / 2)))
        }
    }

    private func noise() -> [Int16] {
        var seed: UInt32 = 231
        return (0..<32_000).map { _ in
            seed = 1_664_525 &* seed &+ 1_013_904_223
            return Int16(Int(seed >> 20) - 2048) / 4
        }
    }

    func testA01RejectsSilenceClicksSteadyNoiseAndDC() throws {
        let quiet = [Int16](repeating: 0, count: 32_000)
        var clicks = quiet
        for i in stride(from: 0, to: clicks.count, by: 2_000) { clicks[i] = .max }
        for pcm in [quiet, clicks, noise(), [Int16](repeating: 812, count: quiet.count)] {
            let sample = try SpeechAudio.inspect(SpeechAudio.wav(pcm: pcm))
            XCTAssertFalse(sample.hasSpeech)
            XCTAssertEqual(sample.duration, 2)
        }
    }

    func testA01StationaryMainsHumDoesNotTriggerVoice() throws {
        for hz in [50, 60, 100, 120, 180] {
            let hum = (0..<16_000).map { i in Int16(1000 * sin(2 * Double.pi * Double(i * hz) / 16_000)) }
            XCTAssertFalse(try SpeechAudio.inspect(SpeechAudio.wav(pcm: hum)).hasSpeech)
        }
    }

    func testA02DetectsQuietOrNoisySpeechAfterLongPauseWithoutTrimming() throws {
        let voice = voiced()
        let mixed = zip(voice, noise()).map { $0 + $1 }
        for pcm in [voiced(gain: 0.03), mixed, [Int16](repeating: 0, count: 48_000) + voice] {
            let wav = SpeechAudio.wav(pcm: pcm)
            let sample = try SpeechAudio.inspect(wav)
            XCTAssertTrue(sample.hasSpeech)
            XCTAssertEqual(sample.wav, wav)
            XCTAssertEqual(sample.duration, Double(pcm.count) / 16_000)
        }
    }

    func testA03PaddingQuantitiesAndOriginalBytes() throws {
        let original = SpeechAudio.wav(pcm: voiced())
        let padded = SpeechAudio.paddedForDictation(original)
        XCTAssertEqual(padded.count, original.count + 48_000)
        XCTAssertEqual(try SpeechAudio.inspect(padded).duration, 2.5)
        XCTAssertEqual(padded.dropFirst(44).prefix(16_000), Data(count: 16_000))
        XCTAssertEqual(padded.dropFirst(44 + 16_000).dropLast(32_000), original.dropFirst(44))
        XCTAssertEqual(padded.suffix(32_000), Data(count: 32_000))
        XCTAssertEqual(SpeechAudio.paddedForDictation(original), padded)
        XCTAssertEqual(original, SpeechAudio.wav(pcm: voiced()))
    }

    func testA03MalformedOrTruncatedWAVIsNotSilence() {
        let wav = SpeechAudio.wav(pcm: voiced())
        var cases = [Data(), Data([1]), Data(wav.prefix(44)), Data(wav.dropLast()), wav + Data([0, 0])]
        for offset in [0, 4, 8, 12, 16, 20, 22, 24, 28, 32, 34, 36, 40] {
            var altered = wav
            altered[offset] ^= 1
            cases.append(altered)
        }
        for bad in cases {
            do {
                _ = try SpeechAudio.inspect(bad)
                XCTFail("Malformed recording passed inspection")
            } catch {
                XCTAssertEqual(error as? DictationError, .invalidRequest)
            }
            XCTAssertEqual(SpeechAudio.paddedForDictation(bad), bad)
        }
    }

    @MainActor func testT02FiveMinuteBoundAndRequestSize() throws {
        XCTAssertEqual(MacAudioRecorder.maximumDuration, 300)
        XCTAssertTrue(MacAudioRecorder().processesOffMain)
        let pcm = voiced() + [Int16](repeating: 0, count: 4_800_000 - 16_000)
        let wav = SpeechAudio.wav(pcm: pcm)
        XCTAssertEqual(wav.count, 9_600_044)
        XCTAssertEqual(try SpeechAudio.inspect(wav).duration, 300)
        let padded = SpeechAudio.paddedForDictation(wav)
        XCTAssertEqual(padded.count, 9_648_044)
        XCTAssertTrue(padded.count < 10 * 1_024 * 1_024)
        XCTAssertEqual(SpeechAudio.paddedForDictation(padded), padded)
        XCTAssertTrue(SpeechAudio.wav(pcm: pcm + [0]).isEmpty)
    }

    func testT04ResamplesDeviceRatesAndCapsOvershoot() throws {
        for rate in [44_100, 48_000, 96_000] {
            let source = (0..<rate).map { Float(sin(2 * Double.pi * 180 * Double($0) / Double(rate)) * 0.5) }
            let pcm = try source.withUnsafeBufferPointer { try WAVEncoder.resample($0, from: Double(rate)) }
            XCTAssertEqual(pcm.count, 16_000)
            XCTAssertTrue(pcm.prefix(100).contains { abs(Int($0)) > 1000 })
            XCTAssertTrue(pcm.suffix(100).contains { abs(Int($0)) > 1000 })
        }
        let excess = [Float](repeating: 0, count: 301 * 16_000)
        let limited = try excess.withUnsafeBufferPointer { try WAVEncoder.resample($0, from: 16_000) }
        XCTAssertEqual(limited.count, 4_800_000)
    }
}
