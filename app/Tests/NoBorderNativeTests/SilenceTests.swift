import Darwin
import XCTest
@testable import NoBorderNative

/// The hung-app backoff's rules (2026-12-05): once an app leaves a wait unanswered, the client sends
/// it nothing that waits; a late answer — to the request it left, or to a probe — resumes it.
final class SilenceTests: XCTestCase {
    private let s: UInt64 = 1_000_000_000   // one second in ns

    func testAnAnsweringAppProceeds() {
        let silence = Silence()
        XCTAssertNil(silence.since)
        XCTAssertEqual(silence.step(lateAnswer: false, isRestore: false, wid: 7, now: 5 * s), .proceed)
        XCTAssertEqual(silence.step(lateAnswer: false, isRestore: true, wid: 7, now: 5 * s), .proceed)
    }

    func testNoAnswerHoldsAppliesAndKeyReadsUntilTheRecheck() {
        var silence = Silence()
        silence.unanswered(at: 100 * s)
        XCTAssertEqual(silence.since, 100 * s)
        XCTAssertEqual(silence.recheckAt, 110 * s, "the first recheck is 10 s after the first unanswered wait")
        XCTAssertEqual(silence.step(lateAnswer: false, isRestore: false, wid: 7, now: 100 * s), .hold)
        XCTAssertEqual(silence.step(lateAnswer: false, isRestore: false, wid: 7, now: 110 * s - 1), .hold)
        XCTAssertEqual(silence.step(lateAnswer: false, isRestore: false, wid: 7, now: 110 * s), .probe)
    }

    func testAnUnansweredWaitWhileSilentChangesNothing() {
        var silence = Silence()
        silence.unanswered(at: 100 * s)
        silence.unanswered(at: 104 * s)
        XCTAssertEqual(silence.since, 100 * s)
        XCTAssertEqual(silence.recheckAt, 110 * s)
    }

    func testALateAnswerResumes() {
        var silence = Silence()
        silence.unanswered(at: 100 * s)
        XCTAssertEqual(silence.step(lateAnswer: true, isRestore: false, wid: 7, now: 101 * s), .proceed)
        XCTAssertEqual(silence.step(lateAnswer: true, isRestore: true, wid: 7, now: 101 * s), .proceed)
    }

    func testARestoreIsQueuedOncePerWindowAndNeverWaits() {
        var silence = Silence()
        silence.unanswered(at: 100 * s)
        XCTAssertEqual(silence.step(lateAnswer: false, isRestore: true, wid: 7, now: 101 * s), .queueRestore)
        silence.queued(7)
        XCTAssertEqual(silence.step(lateAnswer: false, isRestore: true, wid: 7, now: 101 * s), .hold,
                       "already queued in this silence")
        XCTAssertEqual(silence.step(lateAnswer: false, isRestore: true, wid: 8, now: 101 * s), .queueRestore,
                       "once per window")
        XCTAssertEqual(silence.step(lateAnswer: false, isRestore: true, wid: 7, now: 500 * s), .hold,
                       "a restore never takes the recheck")
    }

    func testEachProbeDoublesTheIntervalUpTo300s() {
        var silence = Silence()
        silence.unanswered(at: 0)
        var intervals: [UInt64] = []
        for _ in 0..<8 {
            let at = silence.recheckAt
            XCTAssertEqual(silence.step(lateAnswer: false, isRestore: false, wid: 7, now: at), .probe)
            silence.probed(at: at)
            XCTAssertEqual(silence.step(lateAnswer: false, isRestore: false, wid: 7, now: at), .hold,
                           "one probe per recheck")
            intervals.append((silence.recheckAt - at) / s)
        }
        XCTAssertEqual(intervals, [20, 40, 80, 160, 300, 300, 300, 300])
        XCTAssertEqual(silence.since, 0, "the silence began at the first unanswered wait")
    }

    func testAnAnswerEndsTheSilenceAndClearsItsState() {
        var silence = Silence()
        silence.unanswered(at: 0)
        silence.probed(at: 10 * s)
        silence.queued(7)
        silence.answered()
        XCTAssertEqual(silence, Silence())
        silence.unanswered(at: 50 * s)
        XCTAssertEqual(silence.recheckAt, 60 * s, "a new silence starts at 10 s again")
        XCTAssertEqual(silence.interval, Silence.firstRecheck)
        XCTAssertEqual(silence.step(lateAnswer: false, isRestore: true, wid: 7, now: 51 * s), .queueRestore)
    }

    func testOnlyTimedOutWaitsMeanSilence() {
        XCTAssertTrue(Silence.means(MACH_SEND_TIMED_OUT), "the agent's queue is full")
        XCTAssertTrue(Silence.means(MACH_RCV_TIMED_OUT), "no handshake in time")
        XCTAssertFalse(Silence.means(MACH_SEND_INVALID_DEST), "the app or its agent is gone")
        XCTAssertFalse(Silence.means(KERN_SUCCESS))
    }

    /// Adoption gives a recorded agent up — dropping its record and installing another — only on
    /// proof it is gone: its name unregistered in both namespaces, or its port dead. Anything else
    /// is busy: retried, never reinstalled over.
    func testOnlyProofRetiresARecordedAgent() {
        XCTAssertTrue(BlobClient.provesGone(stage: "rz-not-found"))
        XCTAssertTrue(BlobClient.provesGone(stage: "hello-send=\(MACH_SEND_INVALID_DEST)"))
        XCTAssertFalse(BlobClient.provesGone(stage: "hello-send=\(MACH_SEND_TIMED_OUT)"), "a full queue")
        XCTAssertFalse(BlobClient.provesGone(stage: "hello-send=268435457"), "another send error")
        XCTAssertFalse(BlobClient.provesGone(stage: "handshake-rcv=268451843"))
        XCTAssertFalse(BlobClient.provesGone(stage: "handshake-bad id=3010 token=0x1"))
        XCTAssertFalse(BlobClient.provesGone(stage: "register-kr=1101"))
        XCTAssertFalse(BlobClient.provesGone(stage: "rz-lookup-kr=1102/268435459"), "one namespace unsure")
        XCTAssertFalse(BlobClient.provesGone(stage: "own-bootstrap"))
    }

    /// A recorded start proves the pid reused only when it was recorded (non-zero) and differs from
    /// the live one; an install that could not read the start recorded 0 — the rendezvous decides.
    func testOnlyARecordedDifferentStartProvesPidReuse() {
        XCTAssertTrue(BlobClient.startProvesReuse(recorded: 100, live: 200))
        XCTAssertFalse(BlobClient.startProvesReuse(recorded: 100, live: 100))
        XCTAssertFalse(BlobClient.startProvesReuse(recorded: 0, live: 200), "not recorded: unknown")
    }
}
