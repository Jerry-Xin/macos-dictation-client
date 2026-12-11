import DictationContracts
import Foundation
import SessionCore
import XCTest

final class SessionTests: XCTestCase {
    @MainActor func testLateResultAfterCancellationDoesNotInsert() async {
        let audio = RecorderDouble()
        let target = TargetDouble()
        let reply = PendingReply()
        let session = makeSession(audio, target, ProviderDouble { _ in await reply.get() })

        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())
        await waitUntil { await reply.isWaiting }
        session.cancel()
        await reply.finish("不应插入")
        await waitUntil { await reply.didReturn }
        await Task.yield()
        XCTAssertEqual(session.snapshot.phase, .idle)
        XCTAssertTrue(target.deliveries.isEmpty)
        XCTAssertEqual(target.discarded, 1)
    }

    @MainActor func testRewriteRequiresExplicitConfirmationAndDoesNotRetryUnknownPaste() async {
        let target = TargetDouble()
        target.anchor = FocusAnchor(
            appName: "Editor", bundleIdentifier: "test.editor", isEditable: true, selectedText: "原文"
        )
        target.result = .unknown
        let session = makeSession(RecorderDouble(), target, ProviderDouble { request in
            XCTAssertEqual(request.selectedText, "原文")
            return "成稿"
        })
        var settings = DictationSettings()
        settings.mode = .rewrite

        session.toggle(settings: settings)
        session.toggle(settings: settings)
        await waitUntil { session.snapshot.phase == .preview }
        XCTAssertTrue(target.deliveries.isEmpty)
        XCTAssertTrue(session.snapshot.canReplace)
        session.confirmReplacement()
        await waitUntil { target.deliveries.count == 1 && session.snapshot.phase == .preview }
        XCTAssertFalse(session.snapshot.canReplace)
        session.confirmReplacement()
        XCTAssertEqual(target.deliveries.count, 1)
        XCTAssertEqual(target.deliveries.first?.0, "成稿")
        XCTAssertEqual(target.deliveries.first?.1, true)
    }

    @MainActor func testProtectedControlStopsBeforeRecording() {
        let audio = RecorderDouble()
        let target = TargetDouble()
        target.anchor = FocusAnchor(
            appName: "Editor", bundleIdentifier: "test.editor", isEditable: true, isProtected: true
        )
        let session = makeSession(audio, target, ProviderDouble { _ in
            XCTFail("Protected input must not start a network request.")
            return ""
        })
        session.toggle(settings: DictationSettings())
        XCTAssertEqual(session.snapshot.phase, .failed)
        XCTAssertEqual(audio.starts, 0)
        XCTAssertEqual(target.discarded, 1)
    }

    @MainActor func testOrdinaryDictationDeliversOnlyItsFinalText() async {
        let target = TargetDouble()
        let session = makeSession(RecorderDouble(), target, ProviderDouble { _ in "  成稿  " })
        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())
        await waitUntil { target.deliveries.count == 1 && session.snapshot.phase == .idle }
        XCTAssertEqual(target.deliveries.map { $0.0 }, ["成稿"])
        XCTAssertEqual(target.deliveries.first?.1, false)
    }

    @MainActor private func makeSession(
        _ recorder: RecorderDouble, _ target: TargetDouble, _ provider: ProviderDouble
    ) -> SessionCoordinator {
        SessionCoordinator(recorder: recorder, target: target, providers: [provider]) { _ in "test-credential" }
    }

    @MainActor private func waitUntil(_ predicate: @escaping @MainActor () async -> Bool) async {
        for _ in 0..<200 {
            if await predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for session state")
    }
}

@MainActor private final class RecorderDouble: AudioRecorder {
    var starts = 0

    func start() throws { starts += 1 }
    func stop() throws -> AudioRecording {
        AudioRecording(wav: Data([1]), duration: 1, hasSpeech: true)
    }
    func cancel() {}
}

@MainActor private final class TargetDouble: TextTargeting {
    var anchor = FocusAnchor(appName: "Editor", bundleIdentifier: "test.editor", isEditable: true)
    var deliveries: [(String, Bool)] = []
    var discarded = 0
    var result: DeliveryResult = .inserted

    func capture(includeSelection: Bool) -> FocusAnchor? { anchor }
    func deliver(_ text: String, to anchor: FocusAnchor, replaceSelection: Bool) async -> DeliveryResult {
        deliveries.append((text, replaceSelection))
        return result
    }
    func discard(_ anchor: FocusAnchor) { discarded += 1 }
}

private struct ProviderDouble: SpeechProvider {
    let id: ProviderID = .google
    let operation: @Sendable (ProviderRequest) async -> String
    init(_ operation: @escaping @Sendable (ProviderRequest) async -> String) { self.operation = operation }
    func process(_ request: ProviderRequest, apiKey: String) async throws -> String {
        await operation(request)
    }
}

private actor PendingReply {
    private var continuation: CheckedContinuation<String, Never>?
    private(set) var didReturn = false
    var isWaiting: Bool { continuation != nil }
    func get() async -> String {
        let value = await withCheckedContinuation { continuation = $0 }
        didReturn = true
        return value
    }
    func finish(_ value: String) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}
