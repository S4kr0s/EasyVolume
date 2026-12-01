@testable import EasyVolume
import XCTest

final class PermissionStatusTests: XCTestCase {
    func testPreflightResults() {
        XCTAssertEqual(TCCAudioCapturePermission.status(preflight: 0, canRequest: true), .granted)
        XCTAssertEqual(TCCAudioCapturePermission.status(preflight: 1, canRequest: true), .denied)
        XCTAssertEqual(TCCAudioCapturePermission.status(preflight: 2, canRequest: true), .notDetermined)
        XCTAssertEqual(TCCAudioCapturePermission.status(preflight: 7, canRequest: true), .unknown)
    }

    /// Without the request call, "not determined" can't lead to a prompt, so it counts as unknown
    /// (which offers Try anyway) instead of an Ask again button that does nothing.
    func testNotDeterminedWithoutARequestCallIsUnknown() {
        XCTAssertEqual(TCCAudioCapturePermission.status(preflight: 2, canRequest: false), .unknown)
    }
}
