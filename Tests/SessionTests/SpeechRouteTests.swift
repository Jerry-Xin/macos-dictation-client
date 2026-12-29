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
            XCTAssertEqual(settings.googleModel, .hydrogen4)
            XCTAssertEqual(settings.provider, .openAI)
            settings.googleModel = .flash36
            settings.provider = .google
            let next = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(next.googleModel, .flash36)
            XCTAssertEqual(next.googleModel.thinkingLevel, "minimal")
            var explicitFlash38 = next
            explicitFlash38.googleModel = .flash38
            explicitFlash38.googleAskModel = .flash38
            explicitFlash38.googleTranslationModel = .flash38
            explicitFlash38.googleRewriteModel = .flash38
            explicitFlash38.googlePolishModel = .flash38
            let savedFlash38 = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(explicitFlash38))
            XCTAssertEqual(savedFlash38.googleModel, .flash38)
            XCTAssertEqual(savedFlash38.googleAskModel, .flash38)
            XCTAssertEqual(savedFlash38.googleTranslationModel, .flash38)
            XCTAssertEqual(savedFlash38.googleRewriteModel, .flash38)
            XCTAssertEqual(savedFlash38.googlePolishModel, .flash38)
        }
    }

    func testD05ModelSwitchAndAllOtherModesAtBoundaries() {
        let terms = (1...5001).map { "项目\($0)" }
        for n in [0, 23, 999, 1000, 1001, 4999, 5000, 5001] {
            let input = Array(terms.prefix(n))
            for engine in GoogleDictationModel.allCases {
                let route = SpeechRoute(provider: .google, mode: .dictate, googleModel: engine)
                let expectedLimit = engine == .transcribe ? 1000 : 5000
                XCTAssertEqual(route.terms(input), Array(input.suffix(expectedLimit)))
                XCTAssertEqual(route.modelID, engine.modelID)
            }
        }
        for mode in DictationMode.allCases {
            let route = SpeechRoute(provider: .google, mode: mode, googleModel: .flash38)
            let flash = mode != .verbatim
            XCTAssertEqual(route.terms(terms), Array(terms.suffix(flash ? 5000 : 1000)))
            XCTAssertEqual(route.thinkingLevel, flash ? "low" : nil)
            let qwen = SpeechRoute(provider: .qwen, mode: mode, googleModel: .flash38)
            XCTAssertEqual(qwen.terms(terms), Array(terms.suffix(mode == .verbatim ? 2000 : 5000)))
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
        XCTAssertEqual(settings.googleAskModel, .hydrogen4)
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
        for model in GoogleFlashModel.options(for: .ask) {
            let route = SpeechRoute(provider: .google, mode: .ask, googleModel: .transcribe, googleAskModel: model)
            XCTAssertEqual(route.modelID, model.modelID)
            XCTAssertEqual(route.thinkingLevel, "low")
            XCTAssertFalse(route.usesGoogleTranscribe)
            XCTAssertEqual(SpeechRoute(provider: .openAI, mode: .ask, googleModel: .flash36, googleAskModel: model).modelID, "gpt-audio-1.5")
        }
    }

    func testTranslationRetrySelectsCurrentModelAndPreservesOriginalTarget() throws {
        let old = Data(#"{"googleTranslationModel":"obsolete","googleAskModel":"gemini-3.6-flash","googleRewriteModel":"gemini-3.8-flash"}"#.utf8)
        var settings = try JSONDecoder().decode(DictationSettings.self, from: old)
        XCTAssertEqual(settings.googleTranslationModel, .hydrogen4)
        XCTAssertEqual(settings.googleRewriteModel, .hydrogen4)
        XCTAssertEqual(settings.googleAskModel, .flash36)
        settings.googleTranslationModel = .flash36
        settings.googleModel = .transcribe
        settings.vocabulary = (1...1234).map { "Term\($0)" }
        let restored = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored, settings)
        var entry = HistoryEntry(mode: .translate, provider: .google, appName: nil, text: "Hola", audioDuration: 1, hasAudio: true)
        entry.append(HistoryAttempt(provider: .google, mode: .translate, target: "Spanish",
                                   models: ["gemini-transcribe-1","gemini-3.5-flash-lite"], text: "Hola", status: .success))
        let request = try HistoryPipeline.retryRequest(for: entry, wav: retrySpeechFixture(), mode: .translate, settings: restored)
        XCTAssertEqual(request.targetLanguage, "Spanish")
        XCTAssertEqual(request.googleRewriteModel, .hydrogen4)
        request.trace.record(request.route(for: .google).modelID)
        let attempt = HistoryPipeline.attempt(request, provider: .google, text: "Hola", language: .english)
        XCTAssertEqual(attempt.models, ["gemini-3.6-flash"])
        XCTAssertEqual(attempt.thinkingLevel, "low")
        XCTAssertEqual(attempt.vocabularySent, 1234)
        XCTAssertEqual(attempt.vocabularyTotal, 1234)
        XCTAssertNil(attempt.vocabularyNote)
        XCTAssertEqual(entry.original?.models, ["gemini-transcribe-1","gemini-3.5-flash-lite"])
    }

    func testLegacyCorrectionDefaultMigratesAndUnlistedModelsResetPerProvider() throws {
        for old in ["gemini-3.5-flash-lite", "gemini-3.8-flash", "custom-google"] {
            let data = Data(#"{"engine":"openAI","googleModel":"\#(old)","openAIModel":"user-openai"}"#.utf8)
            var correction = try JSONDecoder().decode(CorrectionSettings.self, from: data)
            XCTAssertEqual(correction.model, "gpt-6-luna")
            correction.engine = .google
            XCTAssertEqual(correction.model, "gemini-4-hydrogen")
            correction.model = "gemini-3.8-flash"
            let restored = try JSONDecoder().decode(CorrectionSettings.self, from: JSONEncoder().encode(correction))
            XCTAssertEqual(restored.model, "gemini-3.8-flash")
        }
        let rev2Explicit = Data(#"{"engine":"google","googleModel":"gemini-3.5-flash-lite","modelDefaultsRevision":2}"#.utf8)
        let kept = try JSONDecoder().decode(CorrectionSettings.self, from: rev2Explicit)
        XCTAssertEqual(kept.model, "gemini-3.5-flash-lite")
    }

    func testFlashChoicesUseCleanLabelsAndRestrictInstructionModes() throws {
        let options = GoogleFlashModel.allCases
        XCTAssertEqual(options.map(\.title), ["Gemini 4 Hydrogen", "Gemini 3.8 Flash", "Gemini 3.6 Flash", "Gemini 3.5 Flash-Lite"])
        XCTAssertEqual(GoogleFlashModel.options(for: .translate), options)
        XCTAssertEqual(GoogleFlashModel.options(for: .verbatim), [])
        for mode in [DictationMode.ask, .rewrite, .dictate] {
            XCTAssertEqual(GoogleFlashModel.options(for: mode), [.hydrogen4, .flash38, .flash36])
        }
        XCTAssertEqual(GoogleDictationModel.allCases.map(\.modelID), ["gemini-4-hydrogen", "gemini-3.8-flash", "gemini-3.6-flash", "gemini-transcribe-1"])
        XCTAssertEqual(GoogleDictationModel.hydrogen4.thinkingLevel, "low")
        let route = SpeechRoute(provider: .google, mode: .translate, googleModel: .flash36, googleTranslationModel: .flash35Lite)
        XCTAssertEqual(route.displayName, "Gemini 3.5 Flash-Lite")
        XCTAssertEqual(route.thinkingLevel, "low")
        let invalid = Data(#"{"googleAskModel":"gemini-3.5-flash-lite","googleRewriteModel":"gemini-3.5-flash-lite"}"#.utf8)
        let settings = try JSONDecoder().decode(DictationSettings.self, from: invalid)
        XCTAssertEqual(settings.googleAskModel, .hydrogen4)
        XCTAssertEqual(settings.googleRewriteModel, .hydrogen4)
        XCTAssertEqual(settings.googlePolishModel, .hydrogen4)
    }

    func testPolishSelectionAndIndependentLiteTranslationSurviveRetry() throws {
        var settings = DictationSettings()
        settings.googlePolishModel = .flash36
        settings.googleTranslationModel = .flash35Lite
        settings.googleModel = .transcribe
        settings.style = "formal"
        settings.followsProvider = true
        settings.correction.model = "gemini-3.5-flash-lite"
        let saved = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(saved, settings)
        let entry = HistoryEntry(mode: .dictate, provider: .google, appName: nil, text: "Demo", audioDuration: 1, hasAudio: true)
        let req = try HistoryPipeline.retryRequest(for: entry, wav: retrySpeechFixture(), mode: .dictate, settings: saved)
        XCTAssertEqual(req.googlePolishModel, .flash36)
        XCTAssertEqual(req.googleTranslationModel, .flash35Lite)
        XCTAssertEqual(req.route(for: .google).modelID, "gemini-transcribe-1")
        XCTAssertEqual(req.route(for: .openAI).modelID, "gpt-audio-1.5")
    }

    func testT05OverBudgetKeepsLatestTermsAndExplainsReduction() {
        let input = (0..<5000).map { String(repeating: "<", count: 80) + "\($0)" }
        for provider in ProviderID.allCases {
            let route = SpeechRoute(provider: provider, mode: .dictate, googleModel: .flash38)
            let selection = route.selection(input)
            XCTAssertEqual(selection.reason, "budget")
            XCTAssertTrue(selection.words.count <= DictionaryVocabulary.providerLimit(provider))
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

extension SpeechRouteTests {
    func testQwenURLValidationAndPersistence() throws {
        var settings = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"provider":"google"}"#.utf8))
        XCTAssertNil(settings.qwenEndpoint)
        let url = "https://llm-demo.cn-beijing.maas.aliyuncs.com"
        for bad in [QwenEndpoint.template, "", url + ".evil", url + "?key=value", url + "/other",
                    url + "@example.org", url + ":444", url + "#suffix", "https://sk-secret.cn-beijing.maas.aliyuncs.com",
                    "http://llm-demo.cn-beijing.maas.aliyuncs.com", "https://user@ws-demo.us-east-1.maas.aliyuncs.com"] {
            XCTAssertNil(QwenEndpoint(bad))
        }
        for path in ["", "/", "/compatible-mode/v1", "/api/v1/", QwenEndpoint.chatPath, QwenEndpoint.asrPath] {
            XCTAssertEqual(QwenEndpoint(url + path)?.baseURL, url)
        }
        settings.followsProvider = true
        settings.provider = .qwen
        settings.qwenBaseURL = url
        let saved = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(saved.qwenEndpoint?.baseURL, url)
        XCTAssertEqual(saved.correction.engine.provider, .qwen)
        XCTAssertEqual(saved.correction.model, "qwen3.8-flash")
    }

    func testQwenHotwordLimits() {
        let route = SpeechRoute(provider: .qwen, mode: .verbatim, googleModel: .flash38)
        let terms = (0...2000).map { "Term\($0)" }
        XCTAssertEqual(route.terms(terms), Array(terms.suffix(2000)))
        XCTAssertEqual(route.terms(["a b c d e f g h", "a b", String(repeating: "汉", count: 16)]), ["a b"])
    }
}
