@testable import NoBorderNative
import XCTest

final class AgentInstallerRouteTests: XCTestCase {
    typealias I = AgentInstaller
    func testRoutes() {
        XCTAssertEqual(I.route(platform: false, arch: .arm64, appleAppsAllowed: false), .executor)
        XCTAssertEqual(I.route(platform: false, arch: .arm64e, appleAppsAllowed: true), .refuse(I.arm64eRefusal))
        XCTAssertEqual(I.route(platform: true, arch: .arm64e, appleAppsAllowed: false), .refuse(I.platformRefusal))
        XCTAssertEqual(I.route(platform: true, arch: .arm64e, appleAppsAllowed: true), .platform)
        XCTAssertEqual(I.route(platform: true, arch: .other, appleAppsAllowed: true), .refuse(I.notArm64Refusal))
        XCTAssertEqual(I.route(platform: nil, arch: .arm64e, appleAppsAllowed: true), .refuse(I.arm64eRefusal))
        XCTAssertEqual(I.route(platform: nil, arch: .arm64, appleAppsAllowed: true), .refuse("unreadable-executable-path"))
    }
}
