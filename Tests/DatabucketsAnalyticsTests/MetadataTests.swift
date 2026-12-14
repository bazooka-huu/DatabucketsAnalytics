import Foundation
import XCTest
#if canImport(UIKit)
import UIKit
import Darwin
#endif
@testable import DatabucketsAnalytics

final class MetadataTests: XCTestCase {
    @MainActor
    func testMetadataUsesPreferredLanguageAndHardwareModel() async throws {
        let empty = try DeviceProperties.capture(bundleInfo: nil, languages: [])
        XCTAssertEqual(empty["app_id"], .null)
        XCTAssertEqual(empty["app_version"], .null)
        XCTAssertEqual(empty["device.user_default_language"], .null)
        let supplied = try DeviceProperties.capture(bundleInfo: ["CFBundleIdentifier": "com.example.game", "CFBundleShortVersionString": "1.2.3"],
                                                     languages: ["VI_VN", "en-US"])
        XCTAssertEqual(supplied["app_id"], "com.example.game")
        XCTAssertEqual(supplied["app_version"], "1.2.3")
        XCTAssertEqual(supplied["device.user_default_language"], "vi-vn")
        #if canImport(UIKit)
        var hardware = utsname()
        XCTAssertEqual(uname(&hardware), 0)
        let model = withUnsafeBytes(of: &hardware.machine) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        for key in ["device.mobile_model_name", "device.mobile_marketing_name", "device.mobile_os_hardware_model"] {
            XCTAssertEqual(supplied[key], .string(model))
        }
        XCTAssertEqual(supplied["device.operating_system_version"], .string("iOS \(UIDevice.current.systemVersion)"))
        #endif
    }

    #if canImport(UIKit)
    func testMetadataCaptureRejectsWrongThreadBeforeUsingUIKit() async {
        let done = expectation(description: "off-main metadata")
        DispatchQueue.global().async {
            do { _ = try DeviceProperties.capture(); XCTFail("Must reject background UIKit capture") }
            catch { XCTAssertEqual(error as? SDKError, .invalidInput("Capture UIKit metadata on the main thread")) }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 3)
    }
    #endif

    func testClearingIdentityKeepsValidSessionPayloadAndProtectedInstallDay() throws {
        let f = try ProcessorFixture(installed: 1_700_000_000_000)
        f.drain()
        let installedDay = f.processor.properties["install_day"]
        try f.processor.setProperties(["user_pseudo_id": .null, "install_day": 1])
        f.advance(1801)
        try f.processor.track(name: "cleared-identity", fields: [:], time: f.now, persistImmediately: true)
        f.drain()
        let row = try XCTUnwrap(f.recorded().first { $0["event_name"] == "cleared-identity" })
        XCTAssertEqual(row["session_id"], .string(":\(f.now.utc)"))
        XCTAssertEqual(row["user_pseudo_id"], .null)
        XCTAssertEqual(row["install_day"], installedDay)
        try f.processor.session.validate()
    }
}
