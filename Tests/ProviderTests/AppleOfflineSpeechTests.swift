import AppleProvider
import DictationContracts
import Foundation
import XCTest

final class AppleOfflineSpeechTests: XCTestCase {
    private struct StubAppleBackend: AppleSpeechBackend {
        var asrText: String
        var asrTier: AppleSpeechTier
        var foundationText: String?
        var allowTranslate = false

        func supportsOffline(mode: DictationMode) -> Bool {
            switch mode {
            case .dictate, .verbatim: true
            case .translate: allowTranslate
            case .rewrite, .ask: false
            }
        }

        func transcribe(wav: Data, languageHint: String?, vocabulary: [String]) async throws -> (text: String, tier: AppleSpeechTier) {
            (asrText, asrTier)
        }

        func postProcess(transcript: String, request: ProviderRequest, terms: [String]) async throws -> (text: String, tier: ApplePostProcessTier)? {
            guard let foundationText else { return nil }
            return (foundationText, .foundationModel)
        }
    }

    private func sampleAudio() -> AudioRecording {
        AudioRecording(wav: Data([0x52, 0x49, 0x46, 0x46]), duration: 2.4, hasSpeech: true)
    }

    func testLocaleResolutionMapsBCP47TagsAndPrefersInstalledOnDeviceLanguage() {
        let supported: Set<String> = ["zh-CN", "zh-TW", "zh-HK", "yue-CN", "en-US", "en-GB", "ja-JP"]
        let installed: Set<String> = ["zh-CN", "en-US"]

        // HeyType BCP-47 speech tags map cleanly to Apple's Speech locale identifiers.
        XCTAssertEqual(
            AppleSpeechLocale.resolve(
                languageHint: "cmn-Hans-CN",
                preferredLanguages: ["en-US"],
                supported: supported,
                supportsOnDevice: { installed.contains($0) }
            ),
            .init(identifier: "zh-CN", onDeviceReady: true)
        )
        XCTAssertEqual(
            AppleSpeechLocale.resolve(
                languageHint: "yue-Hant-HK",
                preferredLanguages: ["zh-Hans-CN"],
                supported: supported,
                supportsOnDevice: { $0 == "yue-CN" }
            ),
            .init(identifier: "yue-CN", onDeviceReady: true)
        )

        // Explicit language whose offline model is not installed reports onDeviceReady: false (never wrong-language ASR).
        XCTAssertEqual(
            AppleSpeechLocale.resolve(
                languageHint: "ja-JP",
                preferredLanguages: ["zh-Hans-CN"],
                supported: supported,
                supportsOnDevice: { installed.contains($0) }
            ),
            .init(identifier: "ja-JP", onDeviceReady: false)
        )

        // Automatic detection skips uninstalled preferred languages and picks the first ready on-device language.
        XCTAssertEqual(
            AppleSpeechLocale.resolve(
                languageHint: nil,
                preferredLanguages: ["ja-JP", "zh-Hans-CN", "en-US"],
                supported: supported,
                supportsOnDevice: { installed.contains($0) }
            ),
            .init(identifier: "zh-CN", onDeviceReady: true)
        )
    }

    func testOfflinePolishStripsFillersNormalizesCamelCaseTermsAndPreservesShortReplies() {
        let dict = ["HeyType", "GitHub", "OpenAI", "Qwen3.8"]
        let raw = "嗯，呃，那个，我们下午在 git hub 上看一下 hey type 和 open ai 的离线方案，，。"
        let polished = AppleOfflinePolish.apply(raw, mode: .dictate, vocabulary: dict, writingVariant: nil)
        XCTAssertTrue(polished.changed)
        XCTAssertEqual(polished.text, "我们下午在 GitHub 上看一下 HeyType 和 OpenAI 的离线方案。")

        // Short single-word acknowledgements must never be stripped to empty.
        let brief = AppleOfflinePolish.apply("嗯。", mode: .dictate, vocabulary: dict, writingVariant: nil)
        XCTAssertEqual(brief.text, "嗯。")

        // Verbatim keeps spoken fillers while normalizing canonical dictionary casing.
        let verbatim = AppleOfflinePolish.apply("嗯，先打开 heytype", mode: .verbatim, vocabulary: dict, writingVariant: nil)
        XCTAssertEqual(verbatim.text, "嗯，先打开 HeyType")

        // Writing variant converts Simplified -> Traditional offline.
        let hant = AppleOfflinePolish.apply("语音识别测试", mode: .dictate, vocabulary: [], writingVariant: "zh-Hant-TW")
        XCTAssertNotEqual(hant.text, "语音识别测试")
    }

    func testTieredAppleProviderRecordsExactOSGenerationModelsAndRejectsUnsupportedModes() async throws {
        // Tier 1 (macOS 14 / iOS 17): SFSpeechRecognizer + local polish.
        let tier1 = AppleSpeechProvider(backend: StubAppleBackend(asrText: "呃，测试一下 hey type。", asrTier: .sfSpeechOnDevice))
        let req1 = ProviderRequest(audio: sampleAudio(), mode: .dictate, vocabulary: ["HeyType"])
        let out1 = try await tier1.process(req1, apiKey: AppleSpeechCredential.sentinel)
        XCTAssertEqual(out1, "测试一下 HeyType。")
        XCTAssertEqual(req1.trace.models, ["apple-speech-ondevice", "apple-local-polish"])
        XCTAssertEqual(req1.trace.transcript, "呃，测试一下 hey type。")

        // Tier 2 (macOS 15+ / iOS 18+): SFSpeechRecognizer with Custom LM.
        let tier2 = AppleSpeechProvider(backend: StubAppleBackend(asrText: "明天上午十点开会。", asrTier: .sfSpeechOnDeviceLM))
        let req2 = ProviderRequest(audio: sampleAudio(), mode: .dictate, vocabulary: ["HeyType"])
        let out2 = try await tier2.process(req2, apiKey: AppleSpeechCredential.sentinel)
        XCTAssertEqual(out2, "明天上午十点开会。")
        XCTAssertEqual(req2.trace.models, ["apple-speech-ondevice-lm"])

        // Tier 3 (macOS 26+ / iOS 26+): SpeechTranscriber + FoundationModels smart polish and offline translation.
        let tier3 = AppleSpeechProvider(backend: StubAppleBackend(
            asrText: "um let us ship hey type tomorrow",
            asrTier: .speechTranscriber,
            foundationText: "Let's ship HeyType tomorrow.",
            allowTranslate: true
        ))
        let req3 = ProviderRequest(audio: sampleAudio(), mode: .dictate, vocabulary: ["HeyType"])
        let out3 = try await tier3.process(req3, apiKey: AppleSpeechCredential.sentinel)
        XCTAssertEqual(out3, "Let's ship HeyType tomorrow.")
        XCTAssertEqual(req3.trace.models, ["apple-speech-transcriber", "apple-foundation-model"])
        XCTAssertEqual(req3.trace.transcript, "um let us ship hey type tomorrow")

        let translateReq = ProviderRequest(audio: sampleAudio(), mode: .translate, targetLanguage: "English")
        let translated = try await tier3.process(translateReq, apiKey: AppleSpeechCredential.sentinel)
        XCTAssertEqual(translated, "Let's ship HeyType tomorrow.")

        // Unsupported offline modes surface offlineUnsupportedMode cleanly.
        for unsupported in [DictationMode.rewrite, .ask, .translate] {
            let req = ProviderRequest(audio: sampleAudio(), mode: unsupported, selectedText: "原文")
            do {
                _ = try await tier1.process(req, apiKey: AppleSpeechCredential.sentinel)
                XCTFail("Expected offlineUnsupportedMode for \(unsupported)")
            } catch let error as DictationError {
                XCTAssertEqual(error, .offlineUnsupportedMode)
            }
        }
    }

    func testNetworkFallbackEligibilityNeverMasksAuthQuotaOrConsentErrors() {
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(DictationError.networkUnavailable))
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(DictationError.requestTimedOut))
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(URLError(.notConnectedToInternet)))
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(URLError(.cannotConnectToHost)))

        for nonFallback: DictationError in [
            .signInRequired,
            .invalidCredential,
            .quotaExceeded,
            .cloudQuotaExceeded(resetsAt: nil),
            .consentRequired(kind: "cloud_audio"),
            .accountDisabled,
            .upgradeRequired,
            .providerUnavailable(status: 500),
        ] {
            XCTAssertFalse(AppleNetworkReachability.isFallbackEligible(nonFallback), "\(nonFallback) must not trigger offline fallback")
        }
    }

    func testCustomLanguageModelTermSelectionAndFingerprint() {
        guard #available(macOS 15.0, iOS 18.0, *) else { return }
        let terms = (1...160).map { "Term\($0)" }
        let selected = AppleCustomLanguageModelCache.selectedTerms(from: terms)
        XCTAssertEqual(selected.count, DictionaryVocabulary.appleOfflineInjectedLimit)
        XCTAssertEqual(selected.first, "Term33")
        XCTAssertEqual(selected.last, "Term160")

        let f1 = AppleCustomLanguageModelCache.fingerprint(localeIdentifier: "zh-CN", terms: ["HeyType", "Qwen"])
        let f2 = AppleCustomLanguageModelCache.fingerprint(localeIdentifier: "zh-CN", terms: ["HeyType", "Qwen"])
        let f3 = AppleCustomLanguageModelCache.fingerprint(localeIdentifier: "zh-CN", terms: ["HeyType", "Gemini"])
        XCTAssertEqual(f1, f2)
        XCTAssertNotEqual(f1, f3)
    }
}
