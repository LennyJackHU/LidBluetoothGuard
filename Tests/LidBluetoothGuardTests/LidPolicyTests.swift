import XCTest
@testable import LidBluetoothGuard

final class LidPolicyTests: XCTestCase {
    private var power: Bool? = true
    private var requests: [Bool] = []
    private var lid = LidState.open
    private var checks: [() -> Void] = []
    private lazy var policy = makePolicy()

    private func makePolicy(pending: Bool = false) -> LidPolicy {
        let result = LidPolicy(restoreOnOpen: true,
            read: { [unowned self] in power },
            write: { [unowned self] in requests.append($0) },
            pending: pending,
            schedule: { [unowned self] _, check in checks.append(check) })
        result.currentLid = { [unowned self] in lid }
        return result
    }

    private func tick() {
        guard !checks.isEmpty else { return XCTFail("Expected a scheduled check") }
        checks.removeFirst()()
    }

    func testWakeWithMissedOpenAndStaleLidReading() {
        policy.handle(.closed)
        power = false
        lid = .closed
        policy.woke()
        XCTAssertEqual(requests, [false])
        lid = .open
        tick()
        XCTAssertEqual(requests, [false, true])
    }

    func testTransientUnknownThenSuccessfulRetry() {
        policy.handle(.closed)
        power = nil
        policy.woke()
        XCTAssertEqual(requests, [false])
        power = false
        tick()
        tick()
        power = true
        tick()
        XCTAssertEqual(requests, [false, true, true])
        XCTAssertFalse(policy.pending)
        XCTAssertTrue(checks.isEmpty)
    }

    func testRecloseCancelsQueuedRestore() {
        policy.handle(.closed)
        power = false
        policy.handle(.open)
        policy.handle(.closed)
        tick()
        XCTAssertEqual(requests, [false, true])
        policy.handle(.open)
        XCTAssertEqual(requests, [false, true, true])
    }

    func testDisableCancelsRetries() {
        policy.handle(.closed)
        power = false
        policy.handle(.open)
        policy.restoreOnOpen = false
        tick()
        policy.restoreOnOpen = true
        policy.woke()
        XCTAssertEqual(requests, [false, true])
        XCTAssertFalse(policy.pending)
    }

    func testBoundedRetriesAfterRelaunch() {
        power = false
        let relaunched = makePolicy(pending: true)
        relaunched.handle(.open)
        relaunched.woke()
        for _ in 0..<3 { tick() }
        XCTAssertTrue(checks.isEmpty)
        XCTAssertEqual(requests, [true, true, true])
        XCTAssertFalse(relaunched.pending)
    }

    func testAlreadyOnAndNoLaterReplay() {
        policy.handle(.closed)
        policy.handle(.open)
        tick()
        power = false
        policy.woke()
        XCTAssertEqual(requests, [false])
    }

    func testResetDuringRestore() {
        policy.handle(.closed)
        power = false
        policy.handle(.open)
        policy.reset()
        tick()
        XCTAssertFalse(policy.pending)
        XCTAssertEqual(requests, [false, true])
    }

    func testDelayedPowerOff() {
        policy.handle(.closed)
        power = false
        policy.handle(.open)
        XCTAssertEqual(requests, [false, true])
    }

    func testInitiallyOff() {
        power = false
        policy.handle(.closed)
        policy.handle(.open)
        XCTAssertTrue(requests.isEmpty)
    }

    func testUnknownLidNeverPowersOn() {
        policy.handle(.closed)
        power = false
        lid = .unavailable
        policy.woke()
        for _ in 0..<3 { tick() }
        XCTAssertEqual(requests, [false])
        XCTAssertTrue(checks.isEmpty)
    }

    func testPowerOffStillSettlingOnOpen() {
        policy.handle(.closed)
        policy.handle(.open)
        power = false
        tick()
        XCTAssertEqual(requests, [false, true])
    }

    func testDuplicateCloseWhilePowerTransitionInFlight() {
        policy.handle(.closed)
        policy.handle(.closed)
        XCTAssertEqual(requests, [false])
    }

    func testNoDelayedOptIn() {
        policy.restoreOnOpen = false
        policy.handle(.closed)
        power = false
        policy.handle(.open)
        policy.restoreOnOpen = true
        policy.handle(.open)
        XCTAssertEqual(requests, [false])
    }
}
