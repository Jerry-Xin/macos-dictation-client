import DictationContracts
import SessionCore
import Foundation
import XCTest

func retrySpeechFixture() -> Data {
    let samples = (0..<16_000).map { i -> Int16 in
        let phase = 0.0707 * Double(i)
        return Int16(2200 * sin(phase) * (1 + 0.6 * sin(phase / 2)))
    }
    return SpeechAudio.wav(pcm: samples)
}

final class SpeechRouteTests: XCTestCase {
    func testM01OldAndNewSettingsPreserveProviderAndExplicitModel() throws {
        for data in [#"{"provider":"openai"}"#, #"{"provider":"openai","googleModel":"future"}"#] {
            var settings = try JSONDecoder().decode(DictationSettings.self, from: Data(data.utf8))
            XCTAssertEqual(settings.googleModel, .flash38)
            XCTAssertEqual(settings.provider, .openAI)
            settings.googleModel = .flash36
            settings.provider = .google
            let next = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(next.googleModel, .flash36)
            XCTAssertEqual(next.googleModel.thinkingLevel, "minimal")
        }
    }

    func testD05ModelSwitchAndAllOtherModesAtBoundaries() {
        let terms = (1...5001).map { "项目\($0)" }
        for n in [0, 23, 999, 1000, 1001, 4999, 5000, 5001] {
            let input = Array(terms.prefix(n))
            for engine in GoogleDictationModel.allCases {
                let route = SpeechRoute(provider: .google, mode: .dictate, googleModel: engine)
                XCTAssertEqual(route.terms(input), Array(input.suffix(engine == .transcribe ? 1000 : 5000)))
                XCTAssertEqual(route.modelID, engine.modelID)
            }
        }
        for mode in DictationMode.allCases {
            let route = SpeechRoute(provider: .google, mode: mode, googleModel: .flash38)
            let flash = mode == .dictate || mode == .ask
            XCTAssertEqual(route.terms(terms), Array(terms.suffix(flash ? 5000 : 1000)))
            XCTAssertEqual(route.thinkingLevel, flash ? "low" : nil)
            let oa = SpeechRoute(provider: .openAI, mode: mode, googleModel: .transcribe)
            XCTAssertEqual(oa.terms(terms), Array(terms.suffix(mode == .verbatim ? 998 : 5000)))
            if mode == .verbatim {
                let req = ProviderRequest(audio: .init(wav: Data(), duration: 0, hasSpeech: false),
                                          mode: mode, vocabulary: terms, languageHint: "zh")
                XCTAssertEqual(req.terms(for: .openAI), Array(terms.suffix(997)))
            }
        }
    }

    func testAskModelIsIndependentOnUpgradeAndRetry() throws {
        var settings = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"googleAskModel":"obsolete"}"#.utf8))
        XCTAssertEqual(settings.googleAskModel, .flash38)
        settings.googleModel = .transcribe
        settings.googleAskModel = .flash36
        let restored = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored, settings)
        let entry = HistoryEntry(mode: .ask, provider: .google, appName: nil, text: "answer", audioDuration: 1, hasAudio: true)
        let req = try HistoryPipeline.retryRequest(for: entry, wav: retrySpeechFixture(), mode: .ask, settings: restored)
        XCTAssertEqual(req.googleAskModel, .flash36)
        req.trace.record(req.googleAskModel.modelID)
        let a = HistoryPipeline.attempt(req, provider: .google, text: "answer", language: .english)
        XCTAssertEqual(a.models, ["gemini-3.6-flash"])
        XCTAssertEqual(a.thinkingLevel, "low")
        for model in GoogleAskModel.allCases {
            let route = SpeechRoute(provider: .google, mode: .ask, googleModel: .transcribe, googleAskModel: model)
            XCTAssertEqual(route.modelID, model.modelID)
            XCTAssertEqual(route.thinkingLevel, "low")
            XCTAssertFalse(route.usesGoogleTranscribe)
            XCTAssertEqual(SpeechRoute(provider: .openAI, mode: .ask, googleModel: .flash36, googleAskModel: model).modelID, "gpt-audio-1.5")
        }
    }

    func testT05OverBudgetKeepsLatestTermsAndExplainsReduction() {
        let input = (0..<5000).map { String(repeating: "长", count: 80) + "\($0)" }
        for provider in ProviderID.allCases {
            let route = SpeechRoute(provider: provider, mode: .dictate, googleModel: .flash38)
            let selection = route.selection(input)
            XCTAssertEqual(selection.reason, "budget")
            XCTAssertTrue(selection.words.count < 5000)
            XCTAssertEqual(selection.words, Array(input.suffix(selection.words.count)))
            XCTAssertEqual(selection.words.last, input.last)
        }
    }

    func testR02RetryUsesLatestModelAndRecordsCountsWithoutChangingOriginal() throws {
        let entry = HistoryEntry(mode: .dictate, provider: .openAI, appName: nil, text: "first", audioDuration: 2, hasAudio: true)
        var settings = DictationSettings()
        settings.googleModel = .flash36
        settings.vocabulary = (1...1200).map { "词\($0)" }
        let req = try HistoryPipeline.retryRequest(for: entry, wav: retrySpeechFixture(), mode: .verbatim, settings: settings)
        XCTAssertEqual(req.googleModel, .flash36)
        XCTAssertEqual(req.audio.duration, 1)
        XCTAssertEqual(req.terms(for: .google).first, "词201")
        req.trace.record("gemini-transcribe-1")
        let attempt = HistoryPipeline.attempt(req, provider: .google, text: "new", language: .english)
        XCTAssertEqual(attempt.vocabularySent, 1000)
        XCTAssertEqual(attempt.vocabularyTotal, 1200)
        XCTAssertEqual(attempt.vocabularyNote, "capacity")
        XCTAssertEqual(entry.text, "first")
        XCTAssertEqual(try JSONDecoder().decode(HistoryAttempt.self, from: JSONEncoder().encode(attempt)), attempt)
    }
}
