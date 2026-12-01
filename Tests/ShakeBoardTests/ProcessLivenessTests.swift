//
//  ProcessLivenessTests.swift
//  ShakeBoardTests -- pid, start-time and zombie based Perch-exit detection.
//

import Darwin
import XCTest
@testable import ShakeBoard

final class ProcessLivenessTests: XCTestCase {
    private func gone(
        killResult: Int32,
        error: Int32 = 0,
        captured: UInt64? = 10,
        read: ProcessLiveness.StartTimeRead = .process(value: 10, zombie: false)
    ) -> Bool {
        ProcessLiveness.isGone(
            pid: 123,
            capturedStartTime: captured,
            kill: { _, signal in XCTAssertEqual(signal, 0); return killResult },
            errno: { error },
            startTime: { pid in XCTAssertEqual(pid, 123); return read }
        )
    }

    func testESRCHMeansGone() {
        XCTAssertTrue(gone(killResult: -1, error: ESRCH))
    }

    func testSignalableProcessWithSameStartTimeIsAlive() {
        XCTAssertFalse(gone(killResult: 0))
    }

    func testReusedPIDWithDifferentStartTimeIsGone() {
        XCTAssertTrue(gone(killResult: 0, read: .process(value: 11, zombie: false)))
    }

    func testZombieIsGone() {
        XCTAssertTrue(gone(killResult: 0, read: .process(value: 10, zombie: true)))
    }

    func testEPERMAndUnexpectedKillErrorsFailSafeAlive() {
        XCTAssertFalse(gone(killResult: -1, error: EPERM))
        XCTAssertFalse(gone(killResult: -1, error: EIO))
    }

    func testMissingCapturedStartTimeFallsBackToKillResult() {
        XCTAssertFalse(gone(killResult: 0, captured: nil, read: .unavailable))
        XCTAssertTrue(gone(killResult: -1, error: ESRCH, captured: nil, read: .unavailable))
    }

    func testUnreadableRecheckForSignalablePIDFailsSafeAlive() {
        XCTAssertFalse(gone(killResult: 0, read: .unavailable))
    }

    func testStartTimeReaderReportingMissingMeansGone() {
        XCTAssertTrue(gone(killResult: 0, read: .missing))
    }
}
