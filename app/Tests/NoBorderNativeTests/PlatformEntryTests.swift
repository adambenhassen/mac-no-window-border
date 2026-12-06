import NoBorderAttach
@testable import NoBorderNative
import XCTest

final class PlatformEntryTests: XCTestCase {
    func testOffByDefaultAndNeedsBoth() {
        XCTAssertFalse(PlatformEntry.isOn)
        XCTAssertFalse(PlatformEntry.allowed)
        PlatformEntry.isOn = true
        defer { PlatformEntry.isOn = false }
        XCTAssertEqual(PlatformEntry.allowed, PlatformEntry.hardwareTested)
    }

    func testThisMacsFamilyIsReadable() {
        XCTAssertNotNil(PlatformEntry.cpuFamily())
    }

    func testOutcomes() {
        XCTAssertEqual(PlatformEntry.outcome(of: Int32(NB_ATTACH_OK)), .entered)
        XCTAssertEqual(PlatformEntry.outcome(of: Int32(NB_ATTACH_NOT_ARRIVED)), .late)
        XCTAssertEqual(PlatformEntry.outcome(of: Int32(NB_ATTACH_NOT_LEFT)), .late)
        XCTAssertEqual(PlatformEntry.outcome(of: Int32(NB_ATTACH_REFUSED)), .refused(PlatformEntry.attachRefused))
        XCTAssertEqual(PlatformEntry.outcome(of: Int32(NB_ATTACH_NOT_DEBUGGED)), .refused(PlatformEntry.notDebugged))
        XCTAssertEqual(PlatformEntry.outcome(of: Int32(NB_ATTACH_PATCH_FAILED)), .refused(PlatformEntry.patchFailed))
        XCTAssertEqual(PlatformEntry.outcome(of: Int32(NB_ATTACH_NOT_MAIN)), .refused("platform-stop-not-main"))
        XCTAssertEqual(PlatformEntry.outcome(of: 99), .refused("platform-result-99"))
    }

    func testDispatchAsyncFResolves() {
        XCTAssertNotNil(PlatformEntry.dispatchAsyncF)
    }
}
