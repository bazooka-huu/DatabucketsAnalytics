import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class OfflineQuotaRecoveryTests: XCTestCase {
    func testProlongedOfflineRecordingEvictsOldestAndRecoversExactNewestEvents() throws {
        for status in [0, 503] {
            var options = testOptions()
            options.maxDiskFiles = 3
            let f = try ProcessorFixture(options: options)
            f.drain()
            var originals: [Int64: Data] = [:]
            var checkedAttempts = f.transport.bodies.count
            for index in Int64(0)..<128 {
                f.advance(1)
                try f.processor.track(name: "offline-quota", fields: ["index": .integer(index)],
                                      time: f.now, persistImmediately: true)
                let saved = try f.store.read(XCTUnwrap(f.store.newestID))
                originals[index] = saved.body
                f.processor.flush()
                for body in f.transport.bodies.dropFirst(checkedAttempts) {
                    let row = try XCTUnwrap(events(body).first)
                    let attempted = try XCTUnwrap(row["index"]?.integer)
                    XCTAssertEqual(body, originals[attempted], "Retry must retain the captured bytes")
                }
                checkedAttempts = f.transport.bodies.count
                if f.transport.completion != nil {
                    f.transport.finish(TransportOutcome(disposition: .retry, status: status, error: "offline"))
                }
                XCTAssertLessThanOrEqual(f.store.count, options.maxDiskFiles)
                XCTAssertLessThanOrEqual(f.store.byteCount, options.maxDiskBytes)
            }
            XCTAssertEqual(f.store.count, 3)
            // Closing adds a newer focus-end record, evicting one more oldest batch.
            try f.processor.close()
            let recovered = try ProcessorFixture(options: options)
            recovered.drain()
            let rows = try recovered.recorded().filter { $0["event_name"] == "offline-quota" }
            XCTAssertEqual(rows.compactMap { $0["index"]?.integer }, [127, 126])
            for body in recovered.transport.bodies {
                if let index = try events(body).first?["index"]?.integer {
                    XCTAssertEqual(body, originals[index], "Restart must not regenerate retained events")
                }
            }
            XCTAssertEqual(recovered.store.count, 0)
            XCTAssertNil(recovered.transport.completion)
        }
    }

    func testSlowSendingBatchRemainsProtectedWhileOfflineQuotaEvictsNewerBacklog() throws {
        var options = testOptions()
        options.maxDiskFiles = 3
        let f = try ProcessorFixture(options: options)
        f.drain()
        try f.processor.track(name: "slow-protected", fields: [:], time: f.now, persistImmediately: true)
        let original = try f.store.read(XCTUnwrap(f.store.newestID))
        f.processor.flush()
        XCTAssertTrue(f.store.isSending(original.id))
        let attempts = f.transport.bodies.count
        for index in Int64(0)..<32 {
            try f.processor.track(name: "newer", fields: ["index": .integer(index)],
                                  time: f.now, persistImmediately: false)
            f.advance(options.flushInterval)
            f.processor.tick()
            XCTAssertEqual(f.transport.bodies.count, attempts, "Slow upload cannot create overlapping attempts")
            XCTAssertTrue(f.store.isSending(original.id))
            XCTAssertLessThanOrEqual(f.store.count, options.maxDiskFiles)
        }
        f.transport.finish(TransportOutcome(disposition: .retry, status: 503))
        XCTAssertEqual(try f.store.read(original.id), original)
        f.advance(options.initialRetryDelay)
        f.drain()
        let rows = try f.recorded()
        XCTAssertEqual(rows.filter { $0["event_name"] == "newer" }.compactMap { $0["index"]?.integer }, [31, 30])
        XCTAssertEqual(f.transport.bodies.filter { $0 == original.body }.count, 2)
        XCTAssertEqual(f.store.count, 0)
        XCTAssertNil(f.transport.completion)
    }
}
