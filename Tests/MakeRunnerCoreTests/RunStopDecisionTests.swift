import MakeRunnerCore
import XCTest

final class RunStopDecisionTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func stopped(_ code: Int32, stop: Bool = false, interruptAgo: TimeInterval?) -> Bool {
        RunStopDecision.isStopped(exitCode: code, stopRequested: stop,
                                  lastInterrupt: interruptAgo.map { t0.addingTimeInterval(-$0) }, exitedAt: t0)
    }

    func testSuccessIsNeverStopped() {
        XCTAssertFalse(stopped(0, stop: true, interruptAgo: 0))
    }

    func testStopButtonAlwaysStops() {
        XCTAssertTrue(stopped(2, stop: true, interruptAgo: nil))
        XCTAssertTrue(stopped(143, stop: true, interruptAgo: nil))
    }

    func testFailureWithoutInterruptIsError() {
        XCTAssertFalse(stopped(2, interruptAgo: nil))
        XCTAssertFalse(stopped(130, interruptAgo: nil))
    }

    func testFailureRightAfterCtrlCIsStop() {
        XCTAssertTrue(stopped(2, interruptAgo: 0.5))
        XCTAssertTrue(stopped(2, interruptAgo: RunStopDecision.interruptWindow))
    }

    /// Команда пережила Ctrl+C и упала через десять минут: это ошибка, а не остановка.
    func testLateFailureAfterCtrlCIsError() {
        XCTAssertFalse(stopped(2, interruptAgo: 600))
    }

    func testExitBySigintCountsAsStopAfterCtrlC() {
        XCTAssertTrue(stopped(130, interruptAgo: 600))
    }
}
