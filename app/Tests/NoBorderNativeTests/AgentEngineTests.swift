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
}
