import DictationContracts
@testable import AppUI
import XCTest

final class ThinkingHUDTests: XCTestCase {
    func testWaitingAdvancesWithoutLoopingOrCompleting() {
        let sweep = ThinkingSweep(start: 10)
        let samples = [10.0, 10.3, 11, 13, 30, 70, 310].map { sweep.fraction(at: $0) }
        XCTAssertEqual(samples.first, 0)
        XCTAssertTrue(zip(samples, samples.dropFirst()).allSatisfy { $0 < $1 })
        XCTAssertLessThan(sweep.fraction(at: 1000), 1)
    }

    func testFastAndSlowResultsFinishFromCurrentPosition() {
        for end in [0.05, 1.5, 30.0] {
            var sweep = ThinkingSweep(start: 0)
            let before = sweep.fraction(at: end)
            sweep.finish = end
            XCTAssertEqual(sweep.fraction(at: end), before)
            XCTAssertGreaterThan(sweep.fraction(at: end + 0.09), before)
            XCTAssertEqual(sweep.fraction(at: end + 0.2), 1)
        }
    }

    @MainActor func testProcessingThroughDeliveryUsesOneSweepAndDefersDismissal() async throws {
        let model = SessionHUDModel()
        model.transition(to: .init(phase: .processing), reduceMotion: false) {}
        let start = try XCTUnwrap(model.sweep?.start)
        for phase in [SessionPhase.processing, .delivering] {
            model.transition(to: .init(phase: phase), reduceMotion: false) {}
            XCTAssertEqual(model.sweep?.start, start)
        }
        var dismissed = false
        model.transition(to: .init(result: "Example"), reduceMotion: false) { dismissed = true }
        XCTAssertFalse(dismissed)
        XCTAssertNotNil(model.sweep?.finish)
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertTrue(dismissed)
        XCTAssertNil(model.sweep)
        XCTAssertEqual(model.phase, .idle)
    }

    @MainActor func testNewRecordingSupersedesPendingPreview() async throws {
        let model = SessionHUDModel()
        model.transition(to: .init(phase: .processing), reduceMotion: false) {}
        model.transition(to: .init(phase: .preview, result: "Example"), reduceMotion: false) {
            XCTFail("Stale preview replaced the recording")
        }
        XCTAssertNotNil(model.sweep?.finish)
        model.transition(to: .init(phase: .recording), reduceMotion: false) {}
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertNil(model.sweep)
        XCTAssertEqual(model.phase, .recording)
    }

    @MainActor func testCancellationFailureAndReducedMotionAreImmediate() {
        let model = SessionHUDModel()
        for terminal in [SessionSnapshot(), .init(phase: .failed), .init(result: "Example")] {
            model.transition(to: .init(phase: .processing), reduceMotion: terminal.result != nil) {}
            var presented = false
            model.transition(to: terminal, reduceMotion: terminal.result != nil) { presented = true }
            XCTAssertTrue(presented)
            XCTAssertNil(model.sweep)
            XCTAssertEqual(model.phase, terminal.phase)
        }
    }
}
