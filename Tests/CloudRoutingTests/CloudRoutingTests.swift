import DictationContracts
import Foundation
import HeyTypeCloud
import SessionCore
import XCTest

/// MAC-R-01 … MAC-R-09: service resolution in the session coordinator, history retries and learning
/// (Mac design 4.3). Platform-neutral: runs on macOS and in Linux CI.
@MainActor final class CloudRoutingTests: XCTestCase {
    private func settings(_ route: ServiceRoute) -> DictationSettings {
        var s = DictationSettings()
        s.serviceRoute = route
        return s
    }

    /// MAC-R-01 BYOK keeps the synchronous key read before recording and records no route.
    func testByokUnchanged() async {
        let recorder = Recorder(), target = Target(), seen = Seen()
        var reads = 0
        let session = SessionCoordinator(recorder: recorder, target: target, providers: [Provider(seen, "own-key result")],
                                         cloud: cloudService(Provider(seen, "cloud result"), signedIn: true)) { _ in
            reads += 1
            XCTAssertEqual(recorder.starts, 0, "the key is read before recording")
            return "own-key"
        }
        var completed: [HistoryAttempt] = []
        session.onArchive = { if case .complete(_, let attempt) = $0 { completed.append(attempt) } }
        session.toggle(settings: settings(.byok))
        session.toggle(settings: settings(.byok))
        await waitUntil { session.snapshot.phase == .idle && !target.deliveries.isEmpty }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(target.deliveries, ["own-key result"])
        XCTAssertEqual(seen.keys, ["own-key"])
        XCTAssertNil(completed.first?.route, "BYOK attempts keep route nil, as older records")
    }

    /// MAC-R-02 Cloud: recording starts without waiting for the token; the request uses the access token,
    /// carries the entry ID, and the attempt records route = cloud and the server's provider.
    func testCloudUsesTokenAndRecordsRoute() async {
        let recorder = Recorder(), target = Target(), seen = Seen()
        let gate = Gate()
        let cloud = CloudSessionService(provider: Provider(seen, "云端成稿"), isSignedIn: { true },
                                        token: { await gate.wait(); return "access-token" },
                                        providerForEntry: { _ in .qwen })
        let session = SessionCoordinator(recorder: recorder, target: target, providers: [], cloud: cloud) { _ in
            XCTFail("cloud route must not read an own key")
            return nil
        }
        var completed: [HistoryAttempt] = []
        session.onArchive = { if case .complete(_, let attempt) = $0 { completed.append(attempt) } }
        session.toggle(settings: settings(.cloud))
        XCTAssertEqual(session.snapshot.phase, .recording, "recording starts before the token arrives")
        XCTAssertEqual(recorder.starts, 1)
        XCTAssertTrue(session.snapshot.message.contains("HeyType"))
        session.toggle(settings: settings(.cloud))
        await gate.open()
        await waitUntil { !target.deliveries.isEmpty }
        XCTAssertEqual(seen.keys, ["access-token"])
        XCTAssertEqual(seen.entryIDs.count, 1)
        XCTAssertNotNil(seen.entryIDs.first ?? nil)
        XCTAssertEqual(completed.last?.route, .cloud)
        XCTAssertEqual(completed.last?.provider, .qwen)
    }

    /// MAC-R-03 Cloud route without a session fails before recording with "sign in again".
    func testCloudWithoutSession() {
        let recorder = Recorder(), target = Target()
        let session = SessionCoordinator(recorder: recorder, target: target, providers: [],
                                         cloud: cloudService(Provider(Seen(), "x"), signedIn: false)) { _ in "unused" }
        session.toggle(settings: settings(.cloud))
        XCTAssertEqual(session.snapshot.phase, .failed)
        XCTAssertEqual(session.snapshot.message, DictationError.signInRequired.description(in: .chinese))
        XCTAssertEqual(recorder.starts, 0)
        XCTAssertEqual(target.discarded, 1)
    }

    /// MAC-R-04 A cloud failure (e.g. quota) is reported to the app, archived with route cloud, and retryable;
    /// the retry fetches a fresh token.
    func testCloudFailureIsReportedAndRetryable() async {
        let recorder = Recorder(), target = Target(), seen = Seen()
        let tokens = Counter()
        let provider = Provider(seen, "after retry", failFirst: DictationError.cloudQuotaExceeded(resetsAt: nil))
        let cloud = CloudSessionService(provider: provider, isSignedIn: { true }, token: { "token-\(tokens.next())" })
        let session = SessionCoordinator(recorder: recorder, target: target, providers: [], cloud: cloud) { _ in nil }
        var failures: [Error] = []
        session.onFailure = { failures.append($0) }
        var completed: [HistoryAttempt] = []
        session.onArchive = { if case .complete(_, let attempt) = $0 { completed.append(attempt) } }
        session.toggle(settings: settings(.cloud))
        session.toggle(settings: settings(.cloud))
        await waitUntil { session.snapshot.phase == .failed }
        XCTAssertEqual(failures.first as? DictationError, .cloudQuotaExceeded(resetsAt: nil))
        XCTAssertEqual(completed.first?.status, .failed)
        XCTAssertEqual(completed.first?.route, .cloud)
        XCTAssertTrue(session.snapshot.canRetry)
        session.retry()
        await waitUntil { !target.deliveries.isEmpty }
        XCTAssertEqual(seen.keys, ["token-1", "token-2"])
    }

    /// MAC-R-05 The cloud provider is not part of the BYOK provider table: both report `.google` and the
    /// coordinator must not trap on a duplicate key.
    func testCloudProviderNotInByokTable() {
        let transport = CloudTransport(baseURL: URL(string: "http://127.0.0.1:9")!, clientHeader: "mac/0.7.0 (41)")
        let account = AccountSession(transport: transport, store: InMemorySessionTokenStore(),
                                     deviceInfo: { CloudDeviceInfo(id: "d", platform: "mac", model: "m", osVersion: "o", appVersion: "0.7.0 (41)", name: "n") })
        let cloudProvider = CloudSpeechProvider(client: CloudClient(transport: transport, account: account))
        XCTAssertEqual(cloudProvider.id, .google)
        let session = SessionCoordinator(recorder: Recorder(), target: Target(), providers: [Provider(Seen(), "byok")],
                                         cloud: CloudSessionService(provider: cloudProvider, isSignedIn: { false }, token: { "" })) { _ in "k" }
        XCTAssertEqual(session.snapshot.phase, .idle)
    }

    /// MAC-R-06 History retries use the same resolution; the retry request keeps the entry ID.
    func testRetryResolver() async throws {
        let seen = Seen()
        let resolve = ServiceResolution.resolver(providers: [Provider(seen, "byok")], keyForProvider: { _ in "own" },
                                                 cloud: cloudService(Provider(seen, "cloud"), signedIn: true))
        let byok = try await resolve(settings(.byok))
        XCTAssertEqual(byok.credential, "own")
        XCTAssertEqual(byok.route, .byok)
        let cloud = try await resolve(settings(.cloud))
        XCTAssertEqual(cloud.credential, "access-token")
        XCTAssertEqual(cloud.route, .cloud)
        let signedOut = ServiceResolution.resolver(providers: [], keyForProvider: { _ in nil },
                                                   cloud: cloudService(Provider(seen, ""), signedIn: false))
        do { _ = try await signedOut(settings(.cloud)); XCTFail() } catch {
            XCTAssertEqual(error as? DictationError, .signInRequired)
        }
        do { _ = try await signedOut(settings(.byok)); XCTFail() } catch {
            XCTAssertEqual(error as? DictationError, .unsupportedMode)
        }

        var entry = HistoryEntry(mode: .dictate, provider: .google, appName: nil, text: "x", audioDuration: 1, hasAudio: true)
        entry.append(HistoryAttempt(provider: .google, mode: .dictate, text: "x"))
        let request = try HistoryPipeline.retryRequest(for: entry, wav: wav(), mode: .dictate, settings: DictationSettings())
        XCTAssertEqual(request.entryID, entry.id)
    }

    /// MAC-R-07 Learning on the cloud route skips the provider lookup and model validation.
    func testLearnerCloudPath() async {
        var correction = CorrectionSettings()
        correction.engine = .google
        correction.model = "not-a-supported-model"
        XCTAssertFalse(correction.isValid)
        let cloudLearner = LearnDouble(term: "Claude Code")
        let result = await CorrectionLearner(providers: []).identify(
            original: "我用 cloud code 写代码", edited: "我用 Claude Code 写代码", settings: correction,
            cloud: .init(provider: cloudLearner, token: { "access-token" })) { _ in
            XCTFail("no own key on the cloud path")
            return nil
        }
        XCTAssertEqual(result.route, .model)
        XCTAssertEqual(result.term, "Claude Code")
        XCTAssertEqual(cloudLearner.keys, ["access-token"])
    }

    /// MAC-R-08 "Local only" stays local even on the cloud route; BYOK learning still validates the model.
    func testLearnerLocalAndByokUnchanged() async {
        var local = CorrectionSettings()
        local.engine = .local
        let probe = LearnDouble(term: "X")
        let localResult = await CorrectionLearner(providers: []).identify(
            original: "我用 cloud code 写代码", edited: "我用 Claude Code 写代码", settings: local,
            cloud: .init(provider: probe, token: { "t" })) { _ in nil }
        XCTAssertEqual(localResult.route, .local)
        XCTAssertTrue(probe.keys.isEmpty)

        var byok = CorrectionSettings()
        byok.engine = .google
        byok.model = "not-a-supported-model"
        let invalid = await CorrectionLearner(providers: [probe]).identify(
            original: "我用 cloud code 写代码", edited: "我用 Claude Code 写代码", settings: byok) { _ in "k" }
        XCTAssertEqual(invalid.route, .invalidModel)
    }

    /// MAC-R-09 No token on the cloud learning path falls back to the local rule (missing key).
    func testLearnerCloudWithoutToken() async {
        var correction = CorrectionSettings()
        correction.engine = .google
        let result = await CorrectionLearner(providers: []).identify(
            original: "我用 cloud code 写代码", edited: "我用 Claude Code 写代码", settings: correction,
            cloud: .init(provider: LearnDouble(term: nil), token: { throw DictationError.signInRequired })) { _ in nil }
        XCTAssertEqual(result.route, .missingKey)
    }

    // MARK: Helpers

    private func cloudService(_ provider: any SpeechProvider, signedIn: Bool) -> CloudSessionService {
        CloudSessionService(provider: provider, isSignedIn: { signedIn }, token: { "access-token" })
    }

    private func waitUntil(_ predicate: @escaping @MainActor () async -> Bool) async {
        for _ in 0..<400 {
            if await predicate() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting for session state")
    }
}

func wav() -> Data {
    let samples = [Int16](repeating: 0, count: 1600)
    var data = Data("RIFF".utf8)
    func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { data.append(contentsOf: $0) } }
    func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { data.append(contentsOf: $0) } }
    u32(36 + samples.count * 2); data.append(contentsOf: Data("WAVEfmt ".utf8))
    u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
    data.append(contentsOf: Data("data".utf8)); u32(samples.count * 2)
    for s in samples { withUnsafeBytes(of: s.littleEndian) { data.append(contentsOf: $0) } }
    return data
}

@MainActor final class Recorder: AudioRecorder {
    var starts = 0
    func start() throws { starts += 1 }
    func stop() throws -> AudioRecording { AudioRecording(wav: Data([1, 2]), duration: 1, hasSpeech: true) }
    func cancel() {}
}

@MainActor final class Target: TextTargeting {
    var deliveries: [String] = []
    var discarded = 0
    func capture(includeSelection: Bool) -> FocusAnchor? {
        FocusAnchor(appName: "Editor", bundleIdentifier: "test.editor", isEditable: true)
    }
    func deliver(_ text: String, to anchor: FocusAnchor, replaceSelection: Bool) async -> DeliveryResult {
        deliveries.append(text)
        return .inserted
    }
    func discard(_ anchor: FocusAnchor) { discarded += 1 }
}

final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var k: [String] = []
    private var e: [UUID?] = []
    func add(_ key: String, _ entry: UUID?) { lock.lock(); k.append(key); e.append(entry); lock.unlock() }
    var keys: [String] { lock.lock(); defer { lock.unlock() }; return k }
    var entryIDs: [UUID?] { lock.lock(); defer { lock.unlock() }; return e }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
}

struct Provider: SpeechProvider {
    let id: ProviderID = .google
    let seen: Seen
    let text: String
    let failures = Counter()
    let failFirst: DictationError?
    init(_ seen: Seen, _ text: String, failFirst: DictationError? = nil) {
        self.seen = seen
        self.text = text
        self.failFirst = failFirst
    }
    func process(_ request: ProviderRequest, apiKey: String) async throws -> String {
        seen.add(apiKey, request.entryID)
        request.trace.record("model-x")
        if let failFirst, failures.next() == 1 { throw failFirst }
        return text
    }
}

final class LearnDouble: CorrectionProvider, @unchecked Sendable {
    let id: ProviderID = .openAI
    let term: String?
    private let lock = NSLock()
    private var k: [String] = []
    init(term: String?) { self.term = term }
    var keys: [String] { lock.withLock { k } }
    func identify(_ edit: CorrectionEdit, model: String, apiKey: String, timeoutSeconds: Int) async throws -> String? {
        lock.withLock { k.append(apiKey) }
        return term
    }
}

actor Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// MAC-H-01 … MAC-H-03: history events used by history sync (Mac design 7.2–7.4).
final class RemoteHistoryEventTests: XCTestCase {
    private func row(_ text: String, device: UUID?) -> HistoryEntry {
        var e = HistoryEntry(mode: .dictate, provider: .google, appName: "Notes", text: text, audioDuration: 1, hasAudio: true)
        e.deviceID = device
        return e
    }

    /// MAC-H-01 Copies are inserted without audio and replaced by newer copies; local rows are never overwritten.
    func testRemoteUpsert() {
        let other = UUID()
        let local = row("本机", device: nil)
        var copy = row("其他设备", device: other)
        var rows = [local]
        XCTAssertTrue(HistoryEvent.remoteUpsert([copy]).apply(to: &rows))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.last?.hasAudio, false)
        copy.text = "更新"
        XCTAssertTrue(HistoryEvent.remoteUpsert([copy]).apply(to: &rows))
        XCTAssertEqual(rows.last?.text, "更新")
        var forged = local
        forged.deviceID = other
        forged.text = "篡改"
        XCTAssertFalse(HistoryEvent.remoteUpsert([forged]).apply(to: &rows))
        XCTAssertEqual(rows.first?.text, "本机")
        XCTAssertFalse(HistoryEvent.remoteUpsert([row("无设备", device: nil)]).apply(to: &rows), "copies need a device")
    }

    /// MAC-H-02 Cloud deletions remove only copies; turning sync off removes all copies.
    func testRemoteRemoval() {
        let me = UUID(), other = UUID()
        let local = row("本机", device: nil), mine = row("本机（带设备）", device: me)
        let copyA = row("A", device: other), copyB = row("B", device: other)
        var rows = [local, mine, copyA, copyB]
        XCTAssertTrue(HistoryEvent.remoteRemove([copyA.id, local.id]).apply(to: &rows))
        XCTAssertEqual(rows.map(\.text), ["本机", "本机（带设备）", "B"])
        let index = rows.map(HistorySummary.init)
        XCTAssertEqual(HistoryEvent.removeRemoteCopies(localDevice: me).syncTargets(index), [copyB.id])
        XCTAssertTrue(HistoryEvent.removeRemoteCopies(localDevice: me).apply(to: &rows))
        XCTAssertEqual(rows.map(\.text), ["本机", "本机（带设备）"])
    }

    /// MAC-H-03 Ordinary events have no sync targets.
    func testOrdinaryEventsHaveNoSyncTargets() {
        XCTAssertNil(HistoryEvent.clear.syncTargets([]))
        XCTAssertEqual(HistoryEvent.remoteRemove([UUID()]).syncTargets([])?.count, 1)
    }
}
