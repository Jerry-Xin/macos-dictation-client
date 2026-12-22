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
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(DictationError.providerUnavailable(status: 502)))
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(DictationError.providerUnavailable(status: 503)))
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(DictationError.providerUnavailable(status: 504)))
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(URLError(.notConnectedToInternet)))
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(URLError(.cannotConnectToHost)))
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(URLError(.secureConnectionFailed)))
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(URLError(.cannotLoadFromNetwork)))
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(NSError(domain: "kCFErrorDomainCFNetwork", code: 310)))
        XCTAssertTrue(AppleNetworkReachability.isFallbackEligible(NSError(domain: "kCFErrorDomainCFNetwork", code: 306)))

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

    func testPhysicalUpstreamClassifierExcludesClashTunFakeIPAndLinkLocalInterfaces() {
        let upRunning = UInt32(IFF_UP | IFF_RUNNING)
        let downFlags = UInt32(IFF_UP)
        let loopbackFlags = UInt32(IFF_UP | IFF_RUNNING | IFF_LOOPBACK)

        // Real Wi-Fi / Ethernet / Cellular physical interfaces pass when UP + RUNNING.
        XCTAssertTrue(AppleNetworkReachability.isPhysicalUpstreamInterface(name: "en0", flags: upRunning))
        XCTAssertTrue(AppleNetworkReachability.isPhysicalUpstreamInterface(name: "en5", flags: upRunning))
        XCTAssertTrue(AppleNetworkReachability.isPhysicalUpstreamInterface(name: "pdp_ip0", flags: upRunning))
        XCTAssertFalse(AppleNetworkReachability.isPhysicalUpstreamInterface(name: "en0", flags: downFlags))
        XCTAssertFalse(AppleNetworkReachability.isPhysicalUpstreamInterface(name: "lo0", flags: loopbackFlags))

        // Clash / Surge / Shadowrocket / WireGuard virtual tunnels and local P2P interfaces never count as physical upstream.
        for virtual in ["utun0", "utun4", "utun1024", "tun0", "tap0", "ipsec0", "ppp0", "wg0", "awdl0", "llw0", "anpi0", "ap1"] {
            XCTAssertFalse(AppleNetworkReachability.isPhysicalUpstreamInterface(name: virtual, flags: upRunning), virtual)
        }

        // IPv4: LAN, Carrier CGNAT, NAT64 CLAT, and public IPs pass; Fake-IP 198.18.0.0/15, APIPA 169.254.0.0/16, and loopback fail.
        XCTAssertTrue(AppleNetworkReachability.isRoutableIPv4(192, 168, 1, 23))
        XCTAssertTrue(AppleNetworkReachability.isRoutableIPv4(10, 0, 0, 8))
        XCTAssertTrue(AppleNetworkReachability.isRoutableIPv4(100, 64, 12, 5))
        XCTAssertTrue(AppleNetworkReachability.isRoutableIPv4(192, 0, 0, 2))
        XCTAssertFalse(AppleNetworkReachability.isRoutableIPv4(198, 18, 0, 1))
        XCTAssertFalse(AppleNetworkReachability.isRoutableIPv4(198, 19, 255, 254))
        XCTAssertFalse(AppleNetworkReachability.isRoutableIPv4(169, 254, 10, 20))
        XCTAssertFalse(AppleNetworkReachability.isRoutableIPv4(127, 0, 0, 1))
        XCTAssertFalse(AppleNetworkReachability.isRoutableIPv4(0, 0, 0, 0))

        // IPv6: Global unicast (e.g. carrier IPv6-only 2409::) passes; ::, ::1, and link-local fe80::/10 fail.
        XCTAssertTrue(AppleNetworkReachability.isRoutableIPv6([0x24, 0x09, 0x89, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]))
        XCTAssertFalse(AppleNetworkReachability.isRoutableIPv6([UInt8](repeating: 0, count: 16)))
        XCTAssertFalse(AppleNetworkReachability.isRoutableIPv6([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]))
        XCTAssertFalse(AppleNetworkReachability.isRoutableIPv6([0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0x0c, 0x03, 0, 0, 0, 0, 0, 1]))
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

    func testOfflinePolishNormalizesHyphenatedAndSpokenDotDictionaryTerms() {
        let dict = ["cc-sandbox", "mininglamp-oss", "claude.md", "codex.mlamp.cn", "qwen 3.8 flash"]
        let raw = "看一下 cc sandbox 和 mininglamp oss 里 claude 点 md 以及 codex 点 mlamp 点 cn 的配置"
        let polished = AppleOfflinePolish.apply(raw, mode: .dictate, vocabulary: dict, writingVariant: nil)
        XCTAssertTrue(polished.changed)
        XCTAssertEqual(
            polished.text,
            "看一下 cc-sandbox 和 mininglamp-oss 里 claude.md 以及 codex.mlamp.cn 的配置"
        )

        let englishRaw = "Open claude dot md in cc sandbox."
        let englishPolished = AppleOfflinePolish.apply(englishRaw, mode: .dictate, vocabulary: dict, writingVariant: nil)
        XCTAssertEqual(englishPolished.text, "Open claude.md in cc-sandbox.")
    }

    func testContextualTemplatesAndSpokenPhraseExpansionMatchLocaleRules() {
        guard #available(macOS 15.0, iOS 18.0, *) else { return }
        let terms = ["孔誉乾", "cc-sandbox", "codex.mlamp.cn", "qwen 3.8 flash"]

        let zhPhrases = AppleCustomLanguageModelCache.expandedPhrases(for: terms, localeIdentifier: "zh-CN")
        XCTAssertTrue(zhPhrases.contains("孔誉乾"))
        XCTAssertTrue(zhPhrases.contains("cc-sandbox"))
        XCTAssertTrue(zhPhrases.contains("cc sandbox"))
        XCTAssertTrue(zhPhrases.contains("codex点mlamp点cn"))
        // Decimal numbers like 3.8 must not be converted into "3点8" domain expansions.
        XCTAssertFalse(zhPhrases.contains(where: { $0.contains("3点8") }))

        let enPhrases = AppleCustomLanguageModelCache.expandedPhrases(for: terms, localeIdentifier: "en-US")
        XCTAssertTrue(enPhrases.contains("codex dot mlamp dot cn"))

        let zhTemplates = AppleCustomLanguageModelCache.contextualTemplates(for: "zh-CN")
        XCTAssertTrue(zhTemplates.contains("看一下<term>"))
        XCTAssertTrue(zhTemplates.contains("<term>的"))

        let enTemplates = AppleCustomLanguageModelCache.contextualTemplates(for: "en-US")
        XCTAssertTrue(enTemplates.contains("use <term>"))
        XCTAssertTrue(enTemplates.contains("<term> is"))
    }

    func testOnDemandCustomLMWaitsOnFirstCallCoalescesAndSupportsUnloading() async throws {
        guard #available(macOS 15.0, iOS 18.0, *) else { return }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("heytype-lm-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        actor BuildCounter {
            var count = 0
            var delayNanos: UInt64 = 40_000_000
            func recordAndDelay() async -> Int {
                count += 1
                let current = count
                let wait = delayNanos
                try? await Task.sleep(nanoseconds: wait)
                return current
            }
            func setDelay(_ nanos: UInt64) { delayNanos = nanos }
            func value() -> Int { count }
        }

        let counter = BuildCounter()
        let cache = AppleCustomLanguageModelCache(rootDirectory: root) { _, terms, dir, _ in
            _ = await counter.recordAndDelay()
            let payload = Data(repeating: 0x41, count: 2048 + terms.count)
            try payload.write(to: dir.appendingPathComponent("lm.bin"))
            try Data("vocab".utf8).write(to: dir.appendingPathComponent("vocab.bin"))
        }

        // Before first offline call: 0 bytes on disk.
        XCTAssertEqual(cache.cachedBytes(), 0)

        // Two concurrent first-time offline requests coalesce into 1 compile and both receive the ready LM.
        async let c1 = cache.configuration(
            locale: Locale(identifier: "zh-CN"),
            vocabulary: ["孔誉乾", "HeyType"],
            clientIdentifier: "test.client",
            maxWait: 1.0
        )
        async let c2 = cache.configuration(
            locale: Locale(identifier: "zh-CN"),
            vocabulary: ["孔誉乾", "HeyType"],
            clientIdentifier: "test.client",
            maxWait: 1.0
        )
        let (r1, r2) = await (c1, c2)
        XCTAssertNotNil(r1)
        XCTAssertNotNil(r2)
        let buildCount1 = await counter.value()
        XCTAssertEqual(buildCount1, 1)
        XCTAssertGreaterThan(cache.cachedBytes(), 2000)

        // If compilation exceeds maxWait on a slow device, returns nil promptly without hanging,
        // finishes in background, and subsequent call hits disk immediately.
        await counter.setDelay(250_000_000) // 250 ms
        let timedOut = await cache.configuration(
            locale: Locale(identifier: "en-US"),
            vocabulary: ["HeyType", "Antigravity"],
            clientIdentifier: "test.client",
            maxWait: 0.03
        )
        XCTAssertNil(timedOut)
        try await Task.sleep(nanoseconds: 350_000_000)
        let cachedAfter = await cache.configuration(
            locale: Locale(identifier: "en-US"),
            vocabulary: ["HeyType", "Antigravity"],
            clientIdentifier: "test.client",
            maxWait: 0
        )
        XCTAssertNotNil(cachedAfter)

        // Unloading purges all disk files back to 0 bytes and allows clean re-build later.
        await cache.purgeAll()
        XCTAssertEqual(cache.cachedBytes(), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        await counter.setDelay(10_000_000)
        let rebuilt = await cache.configuration(
            locale: Locale(identifier: "zh-CN"),
            vocabulary: ["孔誉乾", "HeyType"],
            clientIdentifier: "test.client",
            maxWait: 1.0
        )
        XCTAssertNotNil(rebuilt)
        XCTAssertGreaterThan(cache.cachedBytes(), 2000)
    }
}
