import XCTest

@testable import LarmindonKit

#if os(iOS)
/// The scheduling on its own, with a scripted restart in place of a session.
@MainActor
final class InterruptionRecoveryTests: XCTestCase {
    private final class Log {
        var restarts = 0
        var recoveredOn: Int?
        var gaveUp: AudioInterruptionFailureReason?
    }

    private func makeRecovery(log: Log, restartResults: [Bool]) -> InterruptionRecovery {
        let recovery = InterruptionRecovery()
        var results = restartResults
        recovery.actions = InterruptionRecovery.Actions(
            restart: {
                log.restarts += 1
                return results.isEmpty ? false : results.removeFirst()
            },
            recovered: { log.recoveredOn = $0 },
            gaveUp: { log.gaveUp = $0 }
        )
        return recovery
    }

    func testNothingRunningMeansNothingIsResumed() async {
        let log = Log()
        let recovery = makeRecovery(log: log, restartResults: [true])
        recovery.apply(recovery.receive(.began, sessionIsRunning: false), delay: .continuous)
        let decision = recovery.receive(.ended(shouldResume: true), sessionIsRunning: false)
        XCTAssertEqual(decision, .hold)
        recovery.apply(decision, delay: .continuous)
        XCTAssertNil(recovery.task)
        XCTAssertEqual(log.restarts, 0)
    }

    func testTheRunningLatchOutlivesTheTeardown() async {
        let log = Log()
        let recovery = makeRecovery(log: log, restartResults: [true])
        _ = recovery.receive(.began, sessionIsRunning: true)
        // By `.ended` the session has torn down; the latch still says it was running.
        let decision = recovery.receive(.ended(shouldResume: true), sessionIsRunning: false)
        XCTAssertEqual(decision, .restart)
        recovery.apply(decision, delay: .continuous)
        await recovery.task?.value

        XCTAssertEqual(log.restarts, 1)
        XCTAssertEqual(log.recoveredOn, 1)
        XCTAssertFalse(recovery.wasRunning)
        XCTAssertEqual(recovery.attempt, 0)
    }

    func testFailedRestartsBackOffThenGiveUp() async {
        let log = Log()
        let delay = ManualDelay()
        let recovery = makeRecovery(log: log, restartResults: [])
        _ = recovery.receive(.began, sessionIsRunning: true)
        recovery.apply(recovery.receive(.ended(shouldResume: true), sessionIsRunning: false), delay: delay.dependency)

        for interval in [500, 1000, 2000].map({ Duration.milliseconds($0) }) {
            await delay.waitUntilScheduled(interval)
            await delay.advance(by: interval)
        }
        while log.gaveUp == nil { await Task.yield() }

        XCTAssertEqual(log.restarts, 4)
        XCTAssertEqual(log.gaveUp, .restartAttemptsExhausted)
        XCTAssertNil(log.recoveredOn)
        XCTAssertNil(recovery.task)
        XCTAssertFalse(recovery.wasRunning)
    }

    func testCancelDisarmsAPendingRetry() async {
        let log = Log()
        let delay = ManualDelay()
        let recovery = makeRecovery(log: log, restartResults: [])
        _ = recovery.receive(.began, sessionIsRunning: true)
        recovery.apply(recovery.receive(.ended(shouldResume: true), sessionIsRunning: false), delay: delay.dependency)
        await delay.waitUntilScheduled(.milliseconds(500))
        let pending = recovery.task

        recovery.cancel()
        await delay.advance(by: .seconds(60))
        await pending?.value

        XCTAssertEqual(log.restarts, 1)
        XCTAssertNil(log.gaveUp)
        XCTAssertFalse(recovery.wasRunning)
    }
}
#endif
