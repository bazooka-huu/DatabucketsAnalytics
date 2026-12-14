import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import DatabucketsAnalytics

final class CellularRecoveryTests: XCTestCase {
    func testCellularSetupErrorsRetryOnlyBeforeAnyPossibleUpload() {
        for code: URLError.Code in [.dataNotAllowed, .internationalRoamingOff, .callIsActive] {
            let error = URLError(code)
            XCTAssertEqual(URLSessionTransport.classify(status: 0, uploadedBytes: 0,
                error: error, uncertain: false, response: nil).disposition, .retry, "\(code)")
            for (status, bytes, uncertain) in [(0, Int64(1), false), (200, 0, false), (0, 0, true)] {
                XCTAssertEqual(URLSessionTransport.classify(status: status, uploadedBytes: bytes,
                    error: error, uncertain: uncertain, response: nil).disposition, .retire, "\(code)")
            }
            XCTAssertEqual(URLSessionTransport.classify(status: 0, uploadedBytes: 0,
                error: NSError(domain: "unrelated", code: code.rawValue), uncertain: false,
                response: nil).disposition, .retire)
        }
    }

    func testCellularFailurePreservesExactBatchThroughBackoffAndRestart() throws {
        for code: URLError.Code in [.dataNotAllowed, .internationalRoamingOff, .callIsActive] {
            for persisted in [false, true] {
                let f = try ProcessorFixture()
                f.drain()
                try f.processor.track(name: "cellular-outage", fields: ["value": 42], time: f.now,
                    persistImmediately: persisted)
                f.processor.flush()
                let original = try XCTUnwrap(f.transport.bodies.last)
                let attempts = f.transport.bodies.count
                let offline = URLSessionTransport.classify(status: 0, uploadedBytes: 0,
                    error: URLError(code), uncertain: false, response: nil)
                f.transport.finish(offline)
                XCTAssertEqual(try f.store.read(2).body, original, "\(code), persisted=\(persisted)")
                f.advance(f.options.initialRetryDelay - 0.001)
                f.processor.flush()
                XCTAssertEqual(f.transport.bodies.count, attempts)
                f.advance(0.002)
                f.processor.tick()
                XCTAssertEqual(f.transport.bodies.count, attempts + 1)
                XCTAssertEqual(f.transport.bodies.last, original)
                f.transport.finish(offline)
                try f.processor.close()

                let recovered = try ProcessorFixture(options: f.options)
                XCTAssertEqual(try recovered.store.read(2).body, original)
                recovered.drain()
                XCTAssertEqual(recovered.transport.bodies.filter { $0 == original }.count, 1)
                XCTAssertEqual(try recovered.recorded().filter { $0["event_name"] == "cellular-outage" }.count, 1)
                XCTAssertEqual(recovered.store.count, 0)
            }
        }
    }
}
