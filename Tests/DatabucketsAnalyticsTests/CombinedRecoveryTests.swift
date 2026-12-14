import Foundation
import XCTest
@testable import DatabucketsAnalytics
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class CombinedRecoveryTests: XCTestCase {
    func testAcknowledgedFirstOpenIsNotResentWhenRetirementFailsAndNewEventsKeepPersisting() throws {
        let native = FileIO()
        var io = native
        var failRetirement = false
        io.rename = { from, to in
            if failRetirement && to.hasSuffix("first-open.json") { errno = ENOSPC; return -1 }
            return native.rename(from, to)
        }
        let installed: Int64 = 1_700_000_000_000
        let f = try ProcessorFixture(installed: installed, io: io)
        f.processor.flush()
        f.transport.finish(TransportOutcome(disposition: .retire, status: 200))
        let acknowledged = try XCTUnwrap(f.transport.bodies.last)
        XCTAssertEqual(try events(acknowledged).first?["event_name"], "first_open")
        failRetirement = true
        f.transport.finish(TransportOutcome(disposition: .retire, status: 200, country: "IE"))
        let attempts = f.transport.bodies.count
        XCTAssertNotNil(f.snapshot.lastError)
        XCTAssertTrue(f.store.isSending(0))

        var saved: [Data] = []
        for index in Int64(0)..<4 {
            try f.processor.track(name: "during-retirement-failure", fields: ["index": .integer(index)],
                                  time: f.now, persistImmediately: false)
            f.advance(61)
            f.processor.tick()
            let batch = try f.store.read(XCTUnwrap(f.store.newestID))
            XCTAssertEqual(try events(batch.body).first?["index"], .integer(index))
            saved.append(batch.body)
            XCTAssertEqual(f.transport.bodies.count, attempts, "A confirmed success must never be resent")
        }

        failRetirement = false
        f.advance(61)
        f.drain()
        XCTAssertEqual(Array(f.transport.bodies.dropFirst(attempts)), Array(saved.reversed()))
        XCTAssertEqual(f.transport.bodies.filter { $0 == acknowledged }.count, 1)
        XCTAssertEqual(f.store.count, 0)
        XCTAssertEqual(f.snapshot.country, "IE")
        try f.processor.close()
        let reopened = try ProcessorFixture(options: f.options)
        reopened.drain()
        XCTAssertEqual(reopened.snapshot.firstOpenTimestamp, installed)
        XCTAssertEqual(reopened.snapshot.country, "IE")
        XCTAssertFalse(try reopened.recorded().contains { $0["event_name"] == "first_open" })
    }

    func testSessionExpiryAtFullQuotaDrainsAfterSlowUploadAndHonorsEvictionPolicy() throws {
        for afterExpiryRetry in [false, true] { try checkExpiryAtQuota(afterExpiryRetry: afterExpiryRetry) }
    }

    private func checkExpiryAtQuota(afterExpiryRetry: Bool) throws {
        var options = testOptions()
        options.maxDiskFiles = 1
        let f = try ProcessorFixture(options: options)
        f.drain()
        try f.processor.track(name: "slow-at-quota", fields: [:], time: f.now, persistImmediately: true)
        let original = try f.store.read(XCTUnwrap(f.store.newestID))
        f.processor.flush()
        try f.processor.track(name: "buffered-at-quota", fields: ["value": 42], time: f.now, persistImmediately: false)
        let capturedTime = f.now.utc
        f.advance(1801)
        for step in 0..<3 {
            f.processor.tick()
            XCTAssertTrue(f.store.isSending(original.id))
            XCTAssertEqual(f.store.count, 1)
            XCTAssertEqual(f.processor.session.number, 1)
            if step < 2 { f.advance(61) }
        }
        XCTAssertNotNil(f.snapshot.lastError)
        XCTAssertEqual(f.transport.bodies.filter { $0 == original.body }.count, 1)

        // With one disk slot, expiry may persist the buffered event and then evict it
        // for the newer session boundary. Before that retry, memory can send directly.
        if afterExpiryRetry { f.advance(61) }
        f.transport.finish(TransportOutcome(disposition: .retire, status: 200))
        f.drain()
        f.advance(61)
        f.drain()
        let rows = try f.recorded()
        let buffered = rows.filter { $0["event_name"] == "buffered-at-quota" }
        XCTAssertEqual(buffered.count, afterExpiryRetry ? 0 : 1)
        if !afterExpiryRetry {
            XCTAssertEqual(buffered.first?["value"], 42)
            XCTAssertEqual(buffered.first?["_ts"], .integer(capturedTime))
            XCTAssertEqual(buffered.first?["session_number"], 1)
        }
        XCTAssertEqual(rows.filter { $0["event_name"] == "session_end" }.count, 1)
        XCTAssertFalse(f.processor.session.active)
        XCTAssertEqual(f.store.count, 0)
        XCTAssertNil(f.transport.completion)
        try f.processor.session.validate()
        try f.processor.track(name: "after-storage-recovers", fields: [:], time: f.now, persistImmediately: false)
        f.drain()
        XCTAssertEqual(try f.recorded().first { $0["event_name"] == "after-storage-recovers" }?["session_number"], 2)
    }
}
