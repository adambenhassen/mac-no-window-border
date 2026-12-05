import XCTest
@testable import NoBorderNative

/// The resident-agent engine's retry policy. A refusal that is a fact about the process (a
/// sandboxed app may never `bootstrap_register`: err 1100) is not retried — each retry runs the
/// entry again and leaves its pages mapped in the target (measured live 2026-10-22: new Outlook
/// was retried every ~2 s, ~3400 times, ~110 MB of agent pages).
final class AgentEngineTests: XCTestCase {
    func testSandboxRefusalIsPermanent() {
        XCTAssertTrue(AgentEngine.isPermanentRefusal(installErr: 1100), "BOOTSTRAP_NOT_PRIVILEGED")
    }

    func testMomentaryRefusalsAreRetried() {
        XCTAssertFalse(AgentEngine.isPermanentRefusal(installErr: nil), "not-parked / timed-out carry no err")
        XCTAssertFalse(AgentEngine.isPermanentRefusal(installErr: 0), "no blob error")
        XCTAssertFalse(AgentEngine.isPermanentRefusal(installErr: 1101), "a name collision: the retry gets a fresh nonce")
    }

    /// The start time binds a holder to its process (pid reuse). The engine's own sysctl copy
    /// answered ENOMEM for every pid (measured 2026-12-05), so reuse was never detected.
    func testProcStartNamesALiveProcessStablyAndAnExitedOneNot() throws {
        let mine = try XCTUnwrap(BlobClient.procStart(getpid()))
        XCTAssertEqual(BlobClient.procStart(getpid()), mine, "the same process, the same start")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        let pid = child.processIdentifier
        child.waitUntilExit()
        XCTAssertNil(BlobClient.procStart(pid), "an exited, reaped process has no start")
    }

    /// Only the agent's two key answers are key state; anything else is no answer, and the
    /// scan loop leaves the window as it is.
    func testKeyStateIsOnlyTheAgentsKeyAnswers() {
        XCTAssertEqual(AgentEngine.keyState(.isKey), true)
        XCTAssertEqual(AgentEngine.keyState(.notKey), false)
        XCTAssertNil(AgentEngine.keyState(.notFound))
        XCTAssertNil(AgentEngine.keyState(.applied))
        XCTAssertNil(AgentEngine.keyState(nil))
    }

    /// The hung-app backoff's log lines: one when a call makes the app silent, one when a late answer
    /// ends the silence, both (in that order) when a late answer is followed by a new unanswered
    /// wait in the same call; nothing while it stays either way.
    func testTheSilenceLinesAreSaidOnTheTransitionsOnly() {
        let s: UInt64 = 1_000_000_000
        XCTAssertEqual(AgentEngine.silenceLines(pid: 42, was: nil, now: 5 * s, stage: "no-ack", at: 5 * s),
                       ["agent 42 unanswered: holding requests (no-ack)"])
        XCTAssertEqual(AgentEngine.silenceLines(pid: 42, was: 5 * s, now: nil, stage: nil, at: 17 * s + s / 2),
                       ["agent 42 answers again after 12.5 s"])
        XCTAssertEqual(AgentEngine.silenceLines(pid: 42, was: 5 * s, now: 30 * s, stage: "no-ack", at: 30 * s),
                       ["agent 42 answers again after 25.0 s", "agent 42 unanswered: holding requests (no-ack)"])
        XCTAssertEqual(AgentEngine.silenceLines(pid: 42, was: nil, now: nil, stage: nil, at: 5 * s), [])
        XCTAssertEqual(AgentEngine.silenceLines(pid: 42, was: 5 * s, now: 5 * s, stage: "silent", at: 9 * s), [])
    }

    /// An apply the app received and left unanswered (`no-ack`) may yet run — the agent stays at
    /// Quit — so the window stays ours and Quit queues its restore behind it. One never sent (held
    /// while silent, not delivered, no agent) or the agent's own "ask again" goes back to the scan.
    func testAnUnansweredApplyStaysOursSoQuitRestoresIt() {
        XCTAssertFalse(AgentEngine.applyHandsBack(nil, stage: "no-ack"), "received, unanswered: it may yet run")
        XCTAssertTrue(AgentEngine.applyHandsBack(nil, stage: "silent"), "held: never sent")
        XCTAssertTrue(AgentEngine.applyHandsBack(nil, stage: "op-send=268435460"), "not delivered")
        XCTAssertTrue(AgentEngine.applyHandsBack(nil, stage: "no-install"))
        XCTAssertTrue(AgentEngine.applyHandsBack(.deferred, stage: nil))
        XCTAssertTrue(AgentEngine.applyHandsBack(.notFound, stage: nil))
        XCTAssertFalse(AgentEngine.applyHandsBack(.applied, stage: nil))
        XCTAssertFalse(AgentEngine.applyHandsBack(.unsupported, stage: nil), "a final answer")
    }
}
