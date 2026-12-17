import DictationContracts
import Foundation
@testable import HeyTypeCloud
import XCTest

/// CIT-30 … CIT-34: administrator changes in `heytype-admin` reach the client through `heytype-api`
/// within 5 seconds. These tests change global runtime settings and always restore them.
final class AdminControlIntegrationTests: XCTestCase {
    var admin: AdminClient!

    override func setUp() async throws {
        _ = try IT.requireServer()
        admin = try await AdminClient.signIn()
        try await MockProvider.reset()
    }

    private func device(_ tag: String, consents: [ConsentKind] = [.privacy, .cloudAudio]) async throws -> (TestDevice, String) {
        let email = IT.uniqueEmail(tag)
        try await admin.invite([email])
        let d = try TestDevice()
        try await d.signInAndConsent(email, consents)
        return (d, email)
    }

    /// CIT-30 Switching dictionary sync off stops it (local data kept, shown as unavailable); switching
    /// it back on resumes automatically.
    func testFeatureSwitchStopsAndResumesDictionarySync() async throws {
        let (d, _) = try await device("feature")
        _ = d.dictionary.add("Terraform", source: .manual)
        let engine = SyncEngine(client: d.client, dictionary: try await d.dictionarySync(), history: nil,
                                wanted: { (true, false) })
        let initial = await engine.syncNow(.launch)
        XCTAssertEqual(initial.dictionary?.pushed, 1)

        let restore = try await admin.setRuntime("features") { $0["dictionary_sync"] = false }
        do {
            // Direct push: 403 forbidden with details.feature.
            let off = try await eventually {
                do {
                    _ = try await d.client.push("dictionary", [DictionaryOperation.add(ref: UUID(), term: "Ansible", source: .manual, at: Date())],
                                                result: DictionaryPushResult.self)
                    return false
                } catch let CloudClientError.api(error) {
                    return error.disabledFeature == .dictionarySync
                }
            }
            XCTAssertTrue(off, "403 forbidden + details.feature within 5 s")
            _ = d.dictionary.add("Pulumi", source: .manual)
            let status = await engine.syncNow(.foreground)
            XCTAssertFalse(status.available(.dictionarySync))
            XCTAssertNil(status.dictionary.flatMap { $0.pushed > 0 ? $0 : nil }, "nothing is pushed while off")
            XCTAssertNotNil(d.dictionary.entry(term: "Terraform"), "local data is kept")
        } catch {
            try await restore()
            throw error
        }
        try await restore()
        let resumed = try await eventually {
            let status = await engine.syncNow(.foreground)
            return status.available(.dictionarySync) && status.dictionary?.pushed == 1
        }
        XCTAssertTrue(resumed, "sync resumes when the feature is back")
    }

    /// CIT-31 Publishing a new privacy text requires consent again within 5 s; the new text and version
    /// come from the server.
    func testNewPrivacyVersionRequiresConsentAgain() async throws {
        let (d, _) = try await device("privacy")
        let marker = "M\(UUID().uuidString.prefix(6))"
        let version = try await admin.publishLegal("privacy", marker: marker)
        let asked = try await eventually {
            do { _ = try await d.client.config(); return false } catch let CloudClientError.api(error) {
                return error.code == "consent_required" && error.details?.version == version
            }
        }
        XCTAssertTrue(asked, "consent_required for the new version within 5 s")
        let text = try await d.client.legal(.privacy)
        XCTAssertEqual(text.version, version)
        XCTAssertTrue(text.contentMarkdown.contains(marker))
        try await d.client.grantConsent(.privacy, version: text.version)
        let config = try await d.client.config()
        XCTAssertEqual(config.consentVersion(.privacy), version)
    }

    /// CIT-32 Switching the routing profile to `standard` (Qwen) needs no client change.
    func testRoutingSwitchIsInvisibleToClient() async throws {
        let (d, _) = try await device("routing")
        let restore = try await admin.setRuntime("routing") { $0["active_profile"] = "standard" }
        do {
            let switched = try await eventually {
                let outcomes = OutcomeLog()
                _ = try await d.speech(onOutcome: { outcomes.append($0) })
                    .process(ProviderRequest(audio: testAudio(), mode: .dictate), apiKey: try await d.token())
                return outcomes.items.last?.provider == "qwen"
            }
            XCTAssertTrue(switched, "requests go to Qwen within 5 s")
        } catch {
            try await restore()
            throw error
        }
        try await restore()
    }

    /// CIT-33 Site-wide daily and monthly limits pause the cloud with the right period.
    func testSiteLimitPausesCloud() async throws {
        let (d, _) = try await device("sitelimit")
        let provider = d.speech()
        _ = try await provider.process(ProviderRequest(audio: testAudio(), mode: .dictate), apiKey: try await d.token())
        for (key, period) in [("global_daily_tokens", CloudPausePeriod.day), ("global_monthly_tokens", .month)] {
            let restore = try await admin.setRuntime("usage_limits") { $0[key] = 1 }
            do {
                var seen: DictationError?
                _ = try await eventually {
                    do {
                        _ = try await provider.process(ProviderRequest(audio: testAudio(), mode: .dictate), apiKey: try await d.token())
                        return false
                    } catch let error as DictationError {
                        seen = error
                        if case .cloudUnavailable(let p, _) = error { return p == period }
                        return false
                    }
                }
                guard case .cloudUnavailable(let got, let resumesAt) = seen else { XCTFail("\(key): got \(String(describing: seen))"); try await restore(); continue }
                XCTAssertEqual(got, period, key)
                XCTAssertNotNil(resumesAt)
            } catch {
                try await restore()
                throw error
            }
            try await restore()
        }
    }

    /// CIT-34 Switching history sync off on the server stops history sync and keeps local records.
    func testHistoryFeatureSwitch() async throws {
        let (d, _) = try await device("histfeature")
        try await d.consent(.historySync)
        let history = try await d.historySync()
        try await history.enable()
        await d.history.addLocal(sampleEntry("本机记录", device: d.identity.id))
        let engine = SyncEngine(client: d.client, dictionary: nil, history: history, wanted: { (false, true) })
        let first = await engine.syncNow(.launch)
        XCTAssertEqual(first.history?.uploaded, 1)

        let restore = try await admin.setRuntime("features") { $0["history_sync"] = false }
        do {
            let off = try await eventually {
                await engine.syncNow(.foreground).available(.historySync) == false
            }
            XCTAssertTrue(off)
            let awaited1 = try await d.history.localEntries().count
            XCTAssertEqual(awaited1, 1, "local records untouched")
        } catch {
            try await restore()
            throw error
        }
        try await restore()
        let back = try await eventually { await engine.syncNow(.foreground).available(.historySync) }
        XCTAssertTrue(back)
    }
}
