import XCTest
@testable import Bonk

@MainActor
final class SFTPTransferSafetyTests: XCTestCase {
    func testProgressNeverGoesBackwardsWhenFallbackRestartsAtZero() {
        let gate = SFTPProgressGate()
        XCTAssertTrue(gate.accept(0.6))
        XCTAssertFalse(gate.accept(0.0), "a retry at byte zero must not reset the UI")
        XCTAssertFalse(gate.accept(0.3))
        XCTAssertTrue(gate.accept(0.7))
        XCTAssertEqual(gate.current, 0.7)
    }

    func testFinalProgressIsAcceptedEvenAfterARegression() {
        let gate = SFTPProgressGate()
        XCTAssertTrue(gate.accept(1.0))
        XCTAssertTrue(gate.accept(1.0), "a repeated completion mark is harmless")
    }

    func testOnlyAPartialPartFileIsResumable() {
        XCTAssertEqual(SFTPResumeDecision.offset(remoteSize: 4096, total: 1_000_000), 4096)
        XCTAssertEqual(SFTPResumeDecision.offset(remoteSize: 0, total: 1_000_000), 0)
        XCTAssertEqual(SFTPResumeDecision.offset(remoteSize: nil, total: 1_000_000), 0)
        XCTAssertEqual(SFTPResumeDecision.offset(remoteSize: 1_000_000, total: 1_000_000), 0,
                       "a full part is not a resume offset; it must be verified")
        XCTAssertEqual(SFTPResumeDecision.offset(remoteSize: 1_000_001, total: 1_000_000), 0,
                       "an oversized part is corrupt, not resumable")
    }
}
