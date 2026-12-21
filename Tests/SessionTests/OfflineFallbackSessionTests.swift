import AppleProvider
import DictationContracts
import Foundation
@testable import AppUI
@testable import HeyTypeCloud
@testable import SessionCore
import XCTest

@MainActor
final class OfflineFallbackSessionTests: XCTestCase {
    private final class StubRecorder: AudioRecorder {
        var clip = AudioRecording(wav: Data([1, 2, 3, 4]), duration: 1.8, hasSpeech: true)
        func start() throws {}
        func stop() throws -> AudioRecording { clip }
        func cancel() {}
    }

    private final class StubTarget: TextTargeting {
        var delivered: [String] = []
        func capture(includeSelection: Bool) -> FocusAnchor? {
            FocusAnchor(appName: "Notes", bundleIdentifier: "com.apple.Notes", isEditable: true, selectedText: includeSelection ? "原选区" : nil)
        }
        func deliver(_ text: String, to anchor: FocusAnchor, replaceSelection: Bool) async -> DeliveryResult {
            delivered.append(text)
            return .inserted
        }
        func discard(_ anchor: FocusAnchor) {}
    }

    private struct FailingRemoteProvider: SpeechProvider {
        let id: ProviderID
        let failure: DictationError
        func process(_ request: ProviderRequest, apiKey: String) async throws -> String {
            throw failure
        }
    }

    private struct StubOfflineBackend: AppleSpeechBackend {
        let reply: String
        let tier: AppleSpeechTier
        func supportsOffline(mode: DictationMode) -> Bool { mode == .dictate || mode == .verbatim }
        func transcribe(wav: Data, languageHint: String?, vocabulary: [String]) async throws -> (text: String, tier: AppleSpeechTier) {
            (reply, tier)
        }
        func postProcess(transcript: String, request: ProviderRequest, terms: [String]) async throws -> (text: String, tier: ApplePostProcessTier)? {
            nil
        }
    }

    private func waitUntil(_ predicate: @escaping @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for session completion")
    }

    func testExplicitOfflineRouteNeedsNoKeyOrAccountAndRecordsOfflineRoute() async {
        let recorder = StubRecorder()
        let target = StubTarget()
        let apple = AppleSpeechProvider(backend: StubOfflineBackend(reply: "嗯，飞机上写文档 hey type。", tier: .sfSpeechOnDeviceLM))
        let offline = OfflineSessionService(
            provider: apple,
            isOnline: { true },
            canProcessOffline: { apple.canProcessOffline(mode: $0) },
            isFallbackEligible: AppleNetworkReachability.isFallbackEligible
        )
        var events: [HistoryEvent] = []
        let coordinator = SessionCoordinator(
            recorder: recorder,
            target: target,
            providers: [],
            offline: offline,
            keyForProvider: { _ in nil }
        )
        coordinator.onArchive = { events.append($0) }

        var settings = DictationSettings()
        settings.serviceRoute = .offline
        settings.vocabulary = ["HeyType"]

        coordinator.toggle(settings: settings)
        XCTAssertEqual(coordinator.snapshot.phase, .recording)
        XCTAssertTrue(coordinator.snapshot.isOffline)

        coordinator.toggle(settings: settings)
        await waitUntil { coordinator.snapshot.phase == .idle && !target.delivered.isEmpty }

        XCTAssertEqual(target.delivered, ["飞机上写文档 HeyType。"])
        var entries: [HistoryEntry] = []
        for event in events { _ = event.apply(to: &entries) }
        XCTAssertEqual(entries.first?.original?.route, .offline)
        XCTAssertEqual(entries.first?.original?.models, ["apple-speech-ondevice-lm", "apple-local-polish"])
        XCTAssertEqual(entries.first?.original?.vocabularySent, 1)
    }

    func testProactiveAirplaneModeAndReactiveCaptiveWiFiFallbackToOffline() async {
        let recorder = StubRecorder()
        let target = StubTarget()
        let apple = AppleSpeechProvider(backend: StubOfflineBackend(reply: "离线兜底成功。", tier: .sfSpeechOnDevice))
        var online = false
        let offline = OfflineSessionService(
            provider: apple,
            isOnline: { online },
            canProcessOffline: { apple.canProcessOffline(mode: $0) },
            isFallbackEligible: AppleNetworkReachability.isFallbackEligible
        )
        let remote = FailingRemoteProvider(id: .google, failure: .networkUnavailable)
        var events: [HistoryEvent] = []
        let coordinator = SessionCoordinator(
            recorder: recorder,
            target: target,
            providers: [remote],
            offline: offline,
            keyForProvider: { _ in "test-api-key" }
        )
        coordinator.onArchive = { events.append($0) }

        var settings = DictationSettings()
        settings.serviceRoute = .byok
        settings.provider = .google
        settings.offlineFallback = true

        // 1. Proactive Airplane Mode (isOnline == false): goes straight to offline even without touching settings.
        coordinator.toggle(settings: settings)
        XCTAssertTrue(coordinator.snapshot.isOffline)
        coordinator.toggle(settings: settings)
        await waitUntil { target.delivered.count == 1 && coordinator.snapshot.phase == .idle }
        XCTAssertEqual(target.delivered.last, "离线兜底成功。")

        // 2. Reactive fallback (isOnline == true, e.g. captive airplane Wi-Fi, but remote throws .networkUnavailable).
        online = true
        coordinator.toggle(settings: settings)
        XCTAssertFalse(coordinator.snapshot.isOffline)
        coordinator.toggle(settings: settings)
        await waitUntil { target.delivered.count == 2 && coordinator.snapshot.phase == .idle }
        XCTAssertEqual(target.delivered.last, "离线兜底成功。")

        // 3. When offlineFallback is disabled by user, networkUnavailable surfaces as failure without silent fallback.
        settings.offlineFallback = false
        coordinator.toggle(settings: settings)
        coordinator.toggle(settings: settings)
        await waitUntil { coordinator.snapshot.phase == .failed }
        XCTAssertEqual(target.delivered.count, 2)
    }

    func testQuotaOrConsentErrorsNeverSilentlyFallbackToOffline() async {
        let recorder = StubRecorder()
        let target = StubTarget()
        let apple = AppleSpeechProvider(backend: StubOfflineBackend(reply: "不应触发", tier: .sfSpeechOnDevice))
        let offline = OfflineSessionService(
            provider: apple,
            isOnline: { true },
            canProcessOffline: { apple.canProcessOffline(mode: $0) },
            isFallbackEligible: AppleNetworkReachability.isFallbackEligible
        )
        let cloudStub = CloudSessionService(
            provider: FailingRemoteProvider(id: .qwen, failure: .cloudQuotaExceeded(resetsAt: nil)),
            isSignedIn: { true },
            token: { "cloud-token" }
        )
        let coordinator = SessionCoordinator(
            recorder: recorder,
            target: target,
            providers: [],
            cloud: cloudStub,
            offline: offline,
            keyForProvider: { _ in nil }
        )

        var settings = DictationSettings()
        settings.serviceRoute = .cloud
        settings.offlineFallback = true

        coordinator.toggle(settings: settings)
        coordinator.toggle(settings: settings)
        await waitUntil { coordinator.snapshot.phase == .failed }
        XCTAssertTrue(target.delivered.isEmpty)
    }

    func testHistorySyncPreservesOfflineRoute() {
        let device = UUID()
        var entry = HistoryEntry(mode: .dictate, provider: .google, appName: "Notes", text: "离线记录", audioDuration: 2.0)
        var attempt = HistoryAttempt(provider: .google, mode: .dictate, models: ["apple-speech-ondevice"], text: "离线记录", status: .success)
        attempt.route = .offline
        entry.append(attempt)

        let remote = HistorySync.remote(entry, device: device)
        XCTAssertEqual(remote.route, "offline")
        let roundTripped = HistorySync.local(remote, fallbackProvider: .google)
        XCTAssertEqual(roundTripped?.original?.route, .offline)
    }
}
