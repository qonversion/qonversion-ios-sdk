//
//  TransactionReportsGateTests.swift
//  QonversionUnitTests
//

import XCTest
@testable import Qonversion

final class TransactionReportsGateTests: XCTestCase {

    func testRestoreCannotTakeTheTransactionBeforeTheParkedObservationResumes() async throws {
        let gate = TransactionReportsGate()
        let session = gate.currentSession
        let replay = try XCTUnwrap(gate.tryTakeForReplay("tx", in: session))
        let resumed = expectation(description: "one parked observation resumes")
        XCTAssertNil(gate.tryTakeForObservation("tx", in: session) {
            XCTFail("The newer observation replaced this one")
        })
        XCTAssertNil(gate.tryTakeForObservation("tx", in: session) {
            // Restore arrives after resolution unlocks, before the observation takes its claim.
            let restore = gate.tryTake("tx", in: session)
            XCTAssertNil(restore)
            let observation = gate.takeReservedObservation("tx", in: session)
            XCTAssertEqual(observation?.wasReported, true)
            XCTAssertNil(gate.takeReservedObservation("tx", in: session))
            resumed.fulfill()
        })

        await gate.completeReplay(replay, userId: "user", result: .accepted(ownerId: nil))

        await fulfillment(of: [resumed], timeout: 1)
        XCTAssertNil(gate.tryTake("tx", in: session))
    }

    func testFailedReplayReservesARetryAndReleasesAnUnusedReservation() async throws {
        let gate = TransactionReportsGate()
        let session = gate.currentSession
        let replay = try XCTUnwrap(gate.tryTakeForReplay("tx", in: session))
        let resumed = expectation(description: "observation returns before taking its claim")
        XCTAssertNil(gate.tryTakeForObservation("tx", in: session) {
            XCTAssertNil(gate.tryTake("tx", in: session))
            resumed.fulfill()
        })

        await gate.handOffFailedReplay(replay)

        await fulfillment(of: [resumed], timeout: 1)
        XCTAssertEqual(gate.tryTake("tx", in: session)?.wasReported, false)
    }

    func testOldCallbackCannotConsumeOrReleaseANewSessionsHandoff() async throws {
        let gate = TransactionReportsGate()
        let oldSession = gate.currentSession
        let replay = try XCTUnwrap(gate.tryTakeForReplay("tx", in: oldSession))
        XCTAssertNil(gate.tryTakeForObservation("tx", in: oldSession) {
            gate.reset()
            let session = gate.currentSession
            guard let next = gate.tryTakeForReplay("tx", in: session) else { return XCTFail("Expected a new replay") }
            XCTAssertNil(gate.tryTakeForObservation("tx", in: session) {
                XCTAssertNil(gate.takeReservedObservation("tx", in: oldSession))
                XCTAssertEqual(gate.takeReservedObservation("tx", in: session)?.wasReported, false)
            })
            await gate.handOffFailedReplay(next)
        })

        await gate.completeReplay(replay, userId: "user", result: .accepted(ownerId: nil))

        XCTAssertNotEqual(gate.currentSession, oldSession)
        XCTAssertNil(gate.tryTake("tx"))
    }

    func testResetDuringReplayDecisionInvalidatesTheHandoff() async throws {
        let gate = TransactionReportsGate()
        let session = gate.currentSession
        let replay = try XCTUnwrap(gate.tryTakeForReplay("tx", in: session))
        XCTAssertNil(gate.tryTakeForObservation("tx", in: session) {
            XCTFail("Reset discarded the parked observation")
        })
        gate.observeReplay { [weak gate] id, _, _, generation in
            XCTAssertEqual(generation, session)
            gate?.release(replay)
            XCTAssertNil(gate?.tryTake(id, in: session))
            gate?.reset()
        }

        await gate.completeReplay(replay, userId: "user", result: .accepted(ownerId: nil))

        XCTAssertNotEqual(gate.currentSession, session)
        XCTAssertEqual(gate.tryTake("tx")?.wasReported, false)
    }
}
