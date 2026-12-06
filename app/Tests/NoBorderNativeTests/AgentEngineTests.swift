import XCTest
@testable import NoBorderNative

/// The resident-agent engine's retry policy. A refusal that is a fact about the process is not
/// retried: a sandboxed app may never `bootstrap_register` (err 1100) — each retry runs the
/// entry again and leaves its pages mapped (measured live 2026-10-22: new Outlook retried every
/// ~2 s, ~3400 times, ~110 MB of agent pages) — and the installer refuses a platform or non-arm64
/// executable before touching it (13,962 platform refusals retried every 2 s in the logs, 2026-12-05).
final class AgentEngineTests: XCTestCase {
    func testSandboxRefusalIsPermanent() {
        XCTAssertTrue(AgentEngine.isPermanentRefusal(failure: nil, installErr: 1100), "BOOTSTRAP_NOT_PRIVILEGED")
        XCTAssertTrue(AgentEngine.isPermanentRefusal(failure: "planted-entry-not-ready", installErr: 1100),
                      "a sandboxed app whose planted install also failed")
    }

    func testExecutableRefusalsArePermanent() {
        for failure in ["platform-target-refused", "arm64e-target-refused", "not-arm64"] {
            XCTAssertTrue(AgentEngine.isPermanentRefusal(failure: failure, installErr: nil), failure)
        }
    }

    /// The platform route: an attach the system refuses, an app that does not end up debugged, or a
    /// code page that will not take the patch hold for the process's life; a stop that landed on
    /// another thread is a moment.
    func testPlatformRefusals() {
        for failure in [PlatformEntry.attachRefused, PlatformEntry.notDebugged, PlatformEntry.patchFailed] {
            XCTAssertTrue(AgentEngine.isPermanentRefusal(failure: failure, installErr: nil), failure)
        }
        XCTAssertFalse(AgentEngine.isPermanentRefusal(failure: "platform-stop-not-main", installErr: nil))
        XCTAssertFalse(AgentEngine.isPermanentRefusal(failure: "platform-no-stop", installErr: nil))
    }

    func testOutlineGateAsksAgainUntilTheAgentIsLive() {
        XCTAssertEqual(AgentEngine.outlineGate(live: false, outlines: false), .askAgain)
        XCTAssertEqual(AgentEngine.outlineGate(live: true, outlines: false), .unsupported)
        XCTAssertEqual(AgentEngine.outlineGate(live: true, outlines: true), .send)
    }

    func testMomentaryRefusalsAreRetried() {
        XCTAssertFalse(AgentEngine.isPermanentRefusal(failure: nil, installErr: nil), "no report")
        XCTAssertFalse(AgentEngine.isPermanentRefusal(failure: nil, installErr: 0), "no blob error")
        XCTAssertFalse(AgentEngine.isPermanentRefusal(failure: nil, installErr: 1101),
                       "a name collision: the retry gets a fresh nonce")
        for failure in ["entry-timed-out", "entry-not-ready:timedOut@0x1000", "entry-not-parked",
                        "unreadable-executable", "unreadable-executable-path", "no-main-thread",
                        "no-agent-addresses", "pending-giveup", "adopt-giveup"] {
            XCTAssertFalse(AgentEngine.isPermanentRefusal(failure: failure, installErr: nil), failure)
        }
    }

    func testPermanentRefusalNeedsAKnownStart() {
        XCTAssertTrue(AgentEngine.refusesForLife(failure: "platform-target-refused", installErr: nil, start: 1))
        XCTAssertFalse(AgentEngine.refusesForLife(failure: "platform-target-refused", installErr: nil, start: nil),
                       "no start: pid reuse goes unseen")
        XCTAssertFalse(AgentEngine.refusesForLife(failure: nil, installErr: 1100, start: nil))
    }

    func testPendingGiveUpOfASandboxedInstallIsForLife() {
        XCTAssertTrue(AgentEngine.refusesForLife(failure: "pending-giveup", installErr: 1100, start: 1))
        XCTAssertFalse(AgentEngine.refusesForLife(failure: "pending-giveup", installErr: nil, start: 1),
                       "a bootstrap pending give-up is retried")
        XCTAssertFalse(AgentEngine.refusesForLife(failure: "adopt-giveup", installErr: nil, start: 1))
    }

    func testExecutableRefusalsAreTheInstallersStrings() {
        XCTAssertEqual(AgentInstaller.executableRefusals,
                       ["platform-target-refused", "arm64e-target-refused", "not-arm64"])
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
