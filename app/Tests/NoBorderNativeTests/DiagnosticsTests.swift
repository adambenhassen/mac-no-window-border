import XCTest
@testable import NoBorderNative

/// The engine's own warnings reach the sink the app routes them to (its log file), not only the
/// system log: a stalled-entry park was invisible in a bug report's log (2026-12-05).
final class DiagnosticsTests: XCTestCase {
    func testALineReachesTheRoutedSink() {
        var lines: [String] = []
        Diagnostics.route { lines.append($0) }
        Diagnostics.say("noborder: 42 parked after a stalled entry")
        XCTAssertEqual(lines, ["noborder: 42 parked after a stalled entry"])
    }

    /// Debug lines are one per app every few seconds: written only while debug logging is on.
    func testADebugLineIsWrittenOnlyWhileDebugLoggingIsOn() {
        var lines: [String] = []
        Diagnostics.route { lines.append($0) }
        Diagnostics.isDebugOn = false
        Diagnostics.debug("entry 42 key-read: ok")
        Diagnostics.isDebugOn = true
        Diagnostics.debug("entry 42 key-read: ok")
        Diagnostics.isDebugOn = false
        XCTAssertEqual(lines, ["entry 42 key-read: ok"])
    }
}
