import DictationContracts
import Foundation
import SessionCore
import XCTest

private struct FakeDetector: CorrectionProvider {
    let id: ProviderID = .google
    var fails = false

    func identify(_ edit: CorrectionEdit, model: String, apiKey: String, timeoutSeconds: Int) async throws -> String? {
        XCTAssertEqual(model, "gemini-3.6-flash")
        XCTAssertEqual(apiKey, "test-key")
        if fails { throw DictationError.rateLimited }
        return nil
    }
}

final class CorrectionLearnerTests: XCTestCase {
    func testCorrectionChoicesRejectCrossProviderAndArbitraryIDsBeforeReadingKey() async {
        XCTAssertEqual(CorrectionEngine.google.supportedModels, ["gemini-4-hydrogen", "gemini-3.8-flash", "gemini-3.6-flash", "gemini-3.5-flash-lite"])
        XCTAssertEqual(CorrectionEngine.openAI.supportedModels, ["gpt-6-luna"])
        XCTAssertTrue(CorrectionEngine.local.supportedModels.isEmpty)
        var settings = CorrectionSettings()
        for engine in [CorrectionEngine.google, .openAI] {
            settings.engine = engine
            for id in engine.supportedModels {
                settings.model = id
                XCTAssertTrue(settings.isValid)
                XCTAssertEqual(settings.model, id)
            }
            settings.model = "unlisted-costly-model"
            XCTAssertFalse(settings.isValid)
            let outcome = await CorrectionLearner(providers: [FakeDetector()]).identify(
                original: "Cloud", edited: "Claude", settings: settings
            ) { _ in XCTFail("Unlisted model tried to access credentials"); return nil }
            XCTAssertEqual(outcome.route, .invalidModel)
        }
    }

    func testMigrationAndIndependentModelSettings() throws {
        let legacy = Data(#"{"provider":"openai","vocabulary":["NEXO"]}"#.utf8)
        var prefs = try JSONDecoder().decode(DictationSettings.self, from: legacy)
        XCTAssertEqual(prefs.correction.engine, .local)
        prefs.followsProvider = true
        prefs.provider = .google
        XCTAssertEqual(prefs.correction.model, "gemini-4-hydrogen")
        prefs.correction.model = "gemini-3.5-flash-lite"
        prefs.provider = .openAI
        XCTAssertEqual(prefs.correction.model, "gpt-6-luna")
        prefs.correction.model = "gpt-6-luna"
        prefs = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(prefs))
        XCTAssertEqual(prefs.correction.model, "gpt-6-luna")
        XCTAssertEqual(prefs.provider, .openAI)
        prefs.provider = .google
        XCTAssertEqual(prefs.correction.model, "gemini-3.5-flash-lite")
        prefs.correction.model = prefs.correction.engine.defaultModel
        XCTAssertEqual(prefs.correction.model, "gemini-4-hydrogen")
        XCTAssertEqual(prefs.provider, .google)
        XCTAssertEqual(prefs.vocabulary, ["NEXO"])
    }

    func testFollowingSwitchesTheKeyAndModelWhileLocalModeStaysLocal() throws {
        var prefs = DictationSettings()
        prefs.followsProvider = true
        XCTAssertEqual(prefs.correction.engine.provider, .google)
        XCTAssertEqual(prefs.correction.model, "gemini-4-hydrogen")
        prefs.provider = .openAI
        XCTAssertEqual(prefs.correction.engine.provider, .openAI)
        XCTAssertEqual(prefs.correction.model, "gpt-6-luna")
        prefs.followsProvider = false
        prefs.provider = .google
        XCTAssertNil(prefs.correction.engine.provider)
        XCTAssertEqual(prefs.correction.model, "")
        prefs.followsProvider = true
        XCTAssertEqual(prefs.correction.model, "gemini-4-hydrogen")
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(prefs)) as? [String: Any])
        saved["provider"] = "openai"
        let restored = try JSONDecoder().decode(DictationSettings.self, from: JSONSerialization.data(withJSONObject:saved))
        XCTAssertEqual(restored.correction.engine.provider, .openAI)
    }

    func testModelInputRejectsKeysAndInvalidIDs() {
        var settings = CorrectionSettings()
        settings.engine = .google
        for model in ["", "unlisted-large-model", "gpt-6-luna", "../unsafe", "new model", "https://example.com", String(repeating:"x", count:129)] {
            settings.model = model
            XCTAssertFalse(settings.isValid)
        }
        for model in ["sk-example", "AIzaExample", "Bearer example"] {
            settings.model = model
            XCTAssertEqual(settings.model, "")
        }
        settings.model = " gemini-4-hydrogen "
        XCTAssertTrue(settings.isValid)
        settings.model = " gemini-3.8-flash "
        XCTAssertTrue(settings.isValid)
    }

    func testOnlySendsBoundedEditAndSkipsLikelyCredentials() throws {
        let prefix = "unrelated" + String(repeating: "a", count: 1000)
        let edit = try XCTUnwrap(CorrectionEdit(original: prefix + " a Cloud", edited: prefix + " a Claude"))
        XCTAssertFalse(try edit.json().contains("unrelated"))
        XCTAssertTrue(edit.edited.count <= 512)
        XCTAssertNil(CorrectionEdit(original: String(repeating: "a", count:513), edited: "b"))
        XCTAssertNil(CorrectionEdit(original: "api_key=sample Cloud", edited: "api_key=sample Claude"))
        XCTAssertNil(CorrectionEdit(original: "Hello.", edited: "Hello!"))
        XCTAssertNil(CorrectionEdit(original: "Same", edited: "Same"))
        XCTAssertNotNil(CorrectionEdit(original: "Claud", edited: "Claude"))
    }

    func testModelTermMustBeCompleteAndPresentInActualEdit() throws {
        let edit = try XCTUnwrap(CorrectionEdit(original: "试用 Cloud Code。", edited: "试用 Claude Code。"))
        XCTAssertEqual(try edit.validatedTerm(from: #"{"old":"Cloud Code","new":"Claude Code"}"#), "Claude")
        XCTAssertNil(try edit.validatedTerm(from: #"{"old":"Cloud","new":"Clau"}"#))
        XCTAssertNil(try edit.validatedTerm(from: #"{"old":"Cloud","new":"Code"}"#))
        XCTAssertNil(try edit.validatedTerm(from: #"{"old":"Cloud","new":"Other"}"#))
        XCTAssertNil(try edit.validatedTerm(from: #"{"old":"","new":""}"#))
        do {
            _ = try edit.validatedTerm(from: #"{"new":"Claude"}"#)
            XCTFail("Malformed response accepted")
        } catch let error as DictationError { XCTAssertEqual(error, .invalidResponse) }
    }

    func testWholeNameAndCapitalizationArePreserved() throws {
        let name = try XCTUnwrap(CorrectionEdit(original:"她叫周梦琳。",edited:"她叫周梦林。"))
        XCTAssertEqual(try name.validatedTerm(from: #"{"old":"周梦琳","new":"周梦林"}"#), "周梦林")
        XCTAssertNil(try name.validatedTerm(from: #"{"old":"琳","new":"林"}"#))
        let acronym = try XCTUnwrap(CorrectionEdit(original:"Nexo",edited:"NEXO"))
        XCTAssertEqual(try acronym.validatedTerm(from: #"{"old":"Nexo","new":"NEXO"}"#), "NEXO")
    }

    func testLocalRetryAfterTwoDictationsNeverNeedsAKey() async {
        let result = await CorrectionLearner(providers: []).identify(
            original:"我有一个朋友，他的名字叫洛溪林。落西临。", edited:"我有一个朋友，他的名字叫骆熙琳。",
            settings: CorrectionSettings()
        ) { _ in XCTFail("Local mode queried a credential"); return nil }
        XCTAssertEqual(result.term, "骆熙琳")
        XCTAssertEqual(result.route, .local)
    }

    func testMissingKeyAndProviderFailureFallBackButNegativeAnswerDoesNot() async {
        var settings = CorrectionSettings()
        settings.engine = .google
        settings.model = "gemini-3.6-flash"
        let engine = CorrectionLearner(providers: [FakeDetector()])
        let missing = await engine.identify(original:"Cloud", edited:"Claude", settings:settings) { _ in nil }
        XCTAssertEqual(missing.route, .missingKey)
        XCTAssertEqual(missing.term, "Claude")
        let noTerm = await engine.identify(original:"Cloud", edited:"Claude", settings:settings) { id in
            XCTAssertEqual(id, .google)
            return "test-key"
        }
        XCTAssertEqual(noTerm.route, .model)
        XCTAssertNil(noTerm.term)
        let failed = await CorrectionLearner(providers: [FakeDetector(fails:true)]).identify(
            original:"Cloud", edited:"Claude", settings:settings
        ) { _ in "test-key" }
        XCTAssertEqual(failed.route, .requestFailed)
        XCTAssertEqual(failed.term, "Claude")
        settings.model = ""
        let invalid = await engine.identify(original:"Cloud", edited:"Claude", settings:settings) { _ in
            XCTFail("Invalid model queried a key")
            return nil
        }
        XCTAssertEqual(invalid.route, .invalidModel)
    }

    func testOversizedEditDoesNotContactCloud() async {
        var settings = CorrectionSettings()
        settings.engine = .google
        let result = await CorrectionLearner(providers: [FakeDetector()]).identify(
            original: String(repeating: "a", count: 513), edited: "Short", settings: settings
        ) { _ in XCTFail("Oversized edit queried a credential"); return nil }
        XCTAssertEqual(result.route, .boundedLocal)
    }

    func testCaseOnlyEditsStayDeterministicEvenWithCloudEnabled() async {
        var prefs = DictationSettings()
        prefs.followsProvider = true
        for id in ProviderID.allCases {
            prefs.provider = id
            let result = await CorrectionLearner(providers: []).identify(
                original: "代号是 Nexo。", edited: "代号是 NEXO。", settings: prefs.correction
            ) { _ in XCTFail("Case-only correction requested a key"); return nil }
            XCTAssertEqual(result.route, .boundedLocal)
            XCTAssertEqual(result.term, "NEXO")
        }
    }

    func testCaseChangeUpdatesInPlaceAndUndoRestoresThePriorSpelling() throws {
        var terms = ["Octo"]
        let change = try XCTUnwrap(VocabularyChange.apply("OCTO", to: &terms))
        XCTAssertEqual(terms, ["OCTO"])
        XCTAssertNil(VocabularyChange.apply("OCTO", to: &terms))
        let added = try XCTUnwrap(VocabularyChange.apply("Claude", to: &terms))
        change.undo(in: &terms)
        XCTAssertEqual(terms, ["Octo", "Claude"])
        added.undo(in: &terms)
        XCTAssertEqual(terms, ["Octo"])
    }

    func testHT13AutomaticLearningAndUndoPast64Terms() throws {
        var words = (0..<64).map { "word" + String($0) }
        let before = words
        let learned = try XCTUnwrap(VocabularyChange.apply("More", to: &words))
        XCTAssertEqual(words, before + ["More"])
        XCTAssertNil(VocabularyChange.apply("More", to: &words))
        let capitalized = try XCTUnwrap(VocabularyChange.apply("WORD1", to: &words))
        XCTAssertEqual(words[1], "WORD1")
        capitalized.undo(in: &words)
        learned.undo(in: &words)
        XCTAssertEqual(words, before)
    }

    func testCancellationSkipsCredentialAndResult() async {
        var config = CorrectionSettings()
        config.engine = .google
        let result = await Task { [config] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await CorrectionLearner(providers: [FakeDetector()]).identify(
                original:"Cloud", edited:"Claude", settings:config
            ) { _ in XCTFail("Cancelled job queried credentials"); return nil }
        }.value
        XCTAssertNil(result.term)
        XCTAssertEqual(result.route, .cancelled)
    }
}

extension CorrectionLearnerTests {
    func testTimeoutDefaultsPersistAndRejectBadValuesWithoutResettingProvider() throws {
        for payload in [#"{"engine":"google"}"#, #"{"engine":"google","timeoutSeconds":999}"#,
                        #"{"engine":"google","timeoutSeconds":"bad"}"#] {
            let value = try JSONDecoder().decode(CorrectionSettings.self, from: Data(payload.utf8))
            XCTAssertEqual(value.timeoutSeconds, 15)
            XCTAssertEqual(value.engine, .google)
        }
        var settings = DictationSettings()
        settings.followsProvider = true
        for seconds in CorrectionSettings.timeoutOptions {
            settings.correction.timeoutSeconds = seconds
            settings.provider = .openAI
            let copy = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(copy.correction.timeoutSeconds, seconds)
        }
        settings.correction.timeoutSeconds = -1
        XCTAssertEqual(settings.correction.timeoutSeconds, 15)
    }

    func testRetryDiagnosticsExposeOnlyCodesAndRespectServerDelay() {
        let secret = NSError(domain: "private-words", code: 987, userInfo: [NSLocalizedDescriptionKey: "secret"])
        XCTAssertEqual(CorrectionRequestFailure(secret).diagnostic, "invalid_response")
        XCTAssertEqual(CorrectionRequestFailure(URLError(.timedOut)).diagnostic, "network_-1001")
        XCTAssertNil(CorrectionRequestFailure.http(429, .quotaExceeded, retryAfter: nil).retryDelay)
        XCTAssertNil(CorrectionRequestFailure.http(429, .rateLimited, retryAfter: "60").retryDelay)
        XCTAssertEqual(CorrectionRequestFailure.http(429, .rateLimited, retryAfter: "2").retryDelay, .seconds(2))
        XCTAssertEqual(CorrectionRequestFailure.http(503, .providerUnavailable(status: 503), retryAfter: "private").diagnostic, "http_503_provider")
        XCTAssertNil(CorrectionRequestFailure(URLError(.cancelled)).retryDelay)
    }

    func testLongDictationWithMentionAddedSentenceAndWordingEditsStillExtractsBoundedHunks() throws {
        let intro = "今天早上我们开会详细梳理了一下下周客户端与服务端联调的整体排期计划，大家需要先把基础监控和告警策略全部配置到位，" +
            String(repeating: "中间保持不变的常规讨论背景说明内容，确保各项检查清单逐条落实到位。", count: 10)
        let outro = String(repeating: "后续我们还会继续跟进线上灰度期间的各项稳定性指标与延迟表现。", count: 8) +
            "最后请大家在周五下班前按时提交本周项目周报。"
        let original = intro + "另外请大家帮我看一下 minilab-oss 仓库的权限和 heytype api 模块配置。" + outro
        let edited = "@Polly " + intro + "另外请大家帮我核对一下 mininglamp-oss 仓库的权限和 heytype_api 模块配置。" +
            outro + "顺便下午三点拉个会同步一下最新进展。"
        XCTAssertGreaterThan(original.count, 650)
        XCTAssertGreaterThan(edited.count, 680)

        let windows = CorrectionEdit.windows(original: original, edited: edited)
        XCTAssertEqual(windows.count, 1)
        let edit = try XCTUnwrap(windows.first)
        XCTAssertLessThanOrEqual(edit.original.count, 512)
        XCTAssertLessThanOrEqual(edit.edited.count, 512)
        XCTAssertFalse(edit.edited.contains("@Polly"))
        XCTAssertFalse(edit.edited.contains("顺便下午三点拉个会"))
        XCTAssertTrue(edit.original.contains("minilab-oss"))
        XCTAssertTrue(edit.edited.contains("mininglamp-oss"))
        XCTAssertEqual(try edit.validatedTerm(from: #"{"old":"minilab-oss","new":"mininglamp-oss"}"#), "mininglamp-oss")
        XCTAssertEqual(try edit.validatedTerm(from: #"{"old":"heytype api","new":"heytype_api"}"#), "heytype_api")
    }

    func testMentionNameCorrectionTechnicalIdentifiersMultiOccurrenceAndNoiseFiltering() throws {
        // Direct @mention name correction ("Polly" -> "@Pauly") works whether model omits or keeps leading "@".
        let mentionEdit = try XCTUnwrap(CorrectionEdit(original: "呃，Polly 看一下这个需求。", edited: "@Pauly 看一下这个需求。"))
        XCTAssertEqual(try mentionEdit.validatedTerm(from: #"{"old":"Polly","new":"Pauly"}"#), "Pauly")
        XCTAssertEqual(try mentionEdit.validatedTerm(from: #"{"old":"Polly","new":"@Pauly"}"#), "Pauly")

        // CJK prefix directly before @mention ("请@Pauly") also passes whole-word check, whereas email domain/local-part is rejected.
        let cjkMention = try XCTUnwrap(CorrectionEdit(original: "请@Polly 确认一下。", edited: "请@Pauly 确认一下。"))
        XCTAssertEqual(try cjkMention.validatedTerm(from: #"{"old":"@Polly","new":"@Pauly"}"#), "Pauly")
        let emailEdit = try XCTUnwrap(CorrectionEdit(original: "发给 tom@gamil.com 邮箱", edited: "发给 tom@gmail.com 邮箱"))
        XCTAssertNil(try emailEdit.validatedTerm(from: #"{"old":"gamil","new":"gmail"}"#))

        // Multi-occurrence containsWhole succeeds when an earlier substring is glued inside another identifier.
        let multiMatch = try XCTUnwrap(CorrectionEdit(original: "see OctoService and Octa", edited: "see OctoService and Octo"))
        XCTAssertEqual(try multiMatch.validatedTerm(from: #"{"old":"Octa","new":"Octo"}"#), "Octo")

        // Pure standalone @mention addition or pure appended sentence skips cloud learning completely.
        XCTAssertNil(CorrectionEdit(original: "今天把发布计划同步一下。", edited: "@Polly 今天把发布计划同步一下。"))
        XCTAssertNil(CorrectionEdit(original: "今天把发布计划同步一下。", edited: "今天把发布计划同步一下。顺便下午三点拉个会同步一下。"))
    }

    func testMultiWindowFallbackFindsTermInSecondWindowWhenScatteredEditsOverflowSingleWindow() async throws {
        struct SecondWindowDetector: CorrectionProvider {
            let id: ProviderID = .google
            func identify(_ edit: CorrectionEdit, model: String, apiKey: String, timeoutSeconds: Int) async throws -> String? {
                if edit.edited.contains("mininglamp-oss") {
                    return try edit.validatedTerm(from: #"{"old":"minilab-oss","new":"mininglamp-oss"}"#)
                }
                return try edit.validatedTerm(from: #"{"old":"","new":""}"#)
            }
        }
        var origParts: [String] = []
        var editParts: [String] = []
        for idx in 1...14 {
            let pad = "第\(idx)段保持完全不变的上下文说明文字用于分隔不同位置的编辑内容。"
            origParts.append(pad + "这里先临时看一下初步方案细节和执行排期安排说明。")
            editParts.append(pad + "这里先仔细核对一下最终落地实施方案细节和详细排期说明。")
        }
        origParts.append("最后一段固定背景说明文字保持不变。请检查 minilab-oss 仓库配置。")
        editParts.append("最后一段固定背景说明文字保持不变。请检查 mininglamp-oss 仓库配置。")
        let original = origParts.joined()
        let edited = editParts.joined()
        let windows = CorrectionEdit.windows(original: original, edited: edited)
        XCTAssertEqual(windows.count, 2)
        for w in windows {
            XCTAssertLessThanOrEqual(w.original.count, 512)
            XCTAssertLessThanOrEqual(w.edited.count, 512)
        }
        var settings = CorrectionSettings()
        settings.engine = .google
        let result = await CorrectionLearner(providers: [SecondWindowDetector()]).identify(
            original: original, edited: edited, settings: settings
        ) { _ in "test-key" }
        XCTAssertEqual(result.route, .model)
        XCTAssertEqual(result.term, "mininglamp-oss")
    }

    func testMultiTermReplyValidatesEachPairDeduplicatesAndCaps() throws {
        let edit = try XCTUnwrap(CorrectionEdit(
            original: "请 Polly 看一下 minilab-oss 仓库和林宇辰的账号，还有 cloud code 的配置。",
            edited: "请 Pauly 看一下 mininglamp-oss 仓库和林雨辰的账号，还有 Claude Code 的配置。"))
        let reply = #"{"corrections":[{"old":"minilab-oss","new":"mininglamp-oss"},{"old":"林宇辰","new":"林雨辰"},{"old":"Polly","new":"@Pauly"},{"old":"cloud code","new":"Claude Code"},{"old":"林宇辰","new":"林雨辰"},{"old":"看一下","new":"Invented"},{"old":"","new":""}]}"#
        XCTAssertEqual(try edit.validatedTerms(from: reply), ["mininglamp-oss", "林雨辰", "Pauly", "Claude Code"])
        XCTAssertEqual(try edit.validatedTerm(from: reply), "mininglamp-oss")
        // Legacy single-pair replies (older servers) still work.
        XCTAssertEqual(try edit.validatedTerms(from: #"{"old":"林宇辰","new":"林雨辰"}"#), ["林雨辰"])
        XCTAssertEqual(try edit.validatedTerms(from: #"{"corrections":[]}"#), [])
        XCTAssertEqual(try edit.validatedTerms(from: #"{"old":"","new":""}"#), [])
        for bad in [#"{"corrections":"x"}"#, #"{"corrections":[{"old":"a"}]}"#, #"{"corrections":[],"old":"a"}"#, "not json"] {
            XCTAssertThrowsError(try edit.validatedTerms(from: bad), bad)
        }
        // At most `maxTerms` terms are kept.
        let words = (1...7).map { "Alpha\($0)x" }
        let many = try XCTUnwrap(CorrectionEdit(original: words.map { $0.lowercased() }.joined(separator: " "),
                                                edited: words.joined(separator: " ")))
        let items = words.map { #"{"old":"\#($0.lowercased())","new":"\#($0)"}"# }.joined(separator: ",")
        XCTAssertEqual(try many.validatedTerms(from: #"{"corrections":["# + items + "]}").count, CorrectionEdit.maxTerms)
        XCTAssertEqual(CorrectionEdit.schema["required"] as? [String], ["corrections"])
    }

    func testEveryWindowIsAskedAndTermsAreMergedWithoutDuplicates() async throws {
        actor Recorder { var count = 0; func hit() { count += 1 } }
        struct MultiDetector: CorrectionProvider {
            let id: ProviderID = .google
            let recorder: Recorder
            func identify(_ edit: CorrectionEdit, model: String, apiKey: String, timeoutSeconds: Int) async throws -> String? {
                try await identifyTerms(edit, model: model, apiKey: apiKey, timeoutSeconds: timeoutSeconds).first
            }
            func identifyTerms(_ edit: CorrectionEdit, model: String, apiKey: String, timeoutSeconds: Int) async throws -> [String] {
                await recorder.hit()
                var pairs: [String] = []
                if edit.edited.contains("林雨辰") { pairs.append(#"{"old":"林宇辰","new":"林雨辰"}"#) }
                if edit.edited.contains("mininglamp-oss") { pairs.append(#"{"old":"minilab-oss","new":"mininglamp-oss"}"#) }
                return try edit.validatedTerms(from: #"{"corrections":["# + pairs.joined(separator: ",") + "]}")
            }
        }
        var origParts: [String] = ["开头请林宇辰确认一下。"]
        var editParts: [String] = ["开头请林雨辰确认一下。"]
        for idx in 1...14 {
            let pad = "第\(idx)段保持完全不变的上下文说明文字用于分隔不同位置的编辑内容。"
            origParts.append(pad + "这里先临时看一下初步方案细节和执行排期安排说明。")
            editParts.append(pad + "这里先仔细核对一下最终落地实施方案细节和详细排期说明。")
        }
        origParts.append("最后一段固定背景说明文字保持不变。请林宇辰检查 minilab-oss 仓库配置。")
        editParts.append("最后一段固定背景说明文字保持不变。请林雨辰检查 mininglamp-oss 仓库配置。")
        let windows = CorrectionEdit.windows(original: origParts.joined(), edited: editParts.joined())
        XCTAssertEqual(windows.count, 2)
        var settings = CorrectionSettings()
        settings.engine = .google
        let recorder = Recorder()
        let result = await CorrectionLearner(providers: [MultiDetector(recorder: recorder)]).identify(
            original: origParts.joined(), edited: editParts.joined(), settings: settings
        ) { _ in "test-key" }
        let asked = await recorder.count
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(result.route, .model)
        XCTAssertEqual(result.terms, ["林雨辰", "mininglamp-oss"])
    }
}
