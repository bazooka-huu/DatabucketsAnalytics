import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class RegressionTests: XCTestCase {
    func testRejectedEventDoesNotStartSessionAfterIdleTimeout() throws {
        var options = testOptions(); options.maxBatchBytes = 1600
        let f = try ProcessorFixture(options: options)
        f.drain(); f.advance(1801)
        XCTAssertThrowsError(try f.processor.track(name: "oversized", fields: ["text": .string(String(repeating: "x", count: 1400))], time: f.now, persistImmediately: false))
        XCTAssertEqual(f.processor.session.number, 1)
        f.drain()
        XCTAssertEqual(try f.recorded().filter { $0["event_name"] == "session_start" }.count, 1)
        try f.processor.track(name: "accepted", fields: [:], time: f.now, persistImmediately: false)
        f.drain()
        XCTAssertEqual(try f.recorded().first { $0["event_name"] == "accepted" }?["session_number"], 2)
    }

    func testSuspendingExpiredSessionDoesNotCreatePhantomSession() throws {
        let f = try ProcessorFixture()
        f.drain(); f.advance(1801)
        try f.processor.setSuspended(true, time: f.now, metadata: nil)
        XCTAssertEqual(f.processor.session.number, 1)
        XCTAssertFalse(f.processor.session.active)
        try f.processor.setSuspended(false, time: f.now, metadata: nil)
        f.drain()
        XCTAssertEqual(f.processor.session.number, 2)
        XCTAssertEqual(try f.recorded().filter { $0["event_name"] == "session_start" }.count, 2)
    }

    func testClosingIdleSessionDoesNotStartAnotherSession() throws {
        let f = try ProcessorFixture()
        f.drain(); f.advance(1801); f.processor.tick(); f.drain()
        XCTAssertFalse(f.processor.session.active)
        try f.processor.close()
        XCTAssertEqual(f.processor.session.number, 1)
        XCTAssertFalse(f.processor.session.active)
    }

    func testFirstOpenQuotaRetryDoesNotBlockCallerEvents() throws {
        var options = testOptions(); options.maxDiskFiles = 1
        let f = try ProcessorFixture(options: options, installed: 1_700_000_000_000)
        XCTAssertNil(f.store.firstOpen)
        try f.processor.track(name: "accepted", fields: [:], time: f.now, persistImmediately: false)
        f.drain(); f.advance(2); f.drain()
        XCTAssertEqual(try f.recorded().filter { $0["event_name"] == "accepted" }.count, 1)
        XCTAssertEqual(try f.recorded().filter { $0["event_name"] == "first_open" }.count, 1)
    }

    func testConflictingSessionOutboxFailsStartupAndPreservesCommittedBatch() throws {
        let options = testOptions()
        let f = try ProcessorFixture(options: options)
        let id = try XCTUnwrap(f.store.newestID)
        let original = try f.store.read(id)
        var state = f.processor.session
        var row = try XCTUnwrap(events(original.body).first)
        row["extra"] = "conflicting copy"
        state.pendingID = id
        state.pendingEvent = String(data: try JSONFields.encode(row), encoding: .utf8)! + "\n"
        try f.store.writeMetadata(state, name: "session.json")
        f.store.close()
        let reopened = try DiskQueue(options: options)
        defer { reopened.close() }
        XCTAssertThrowsError(try EventProcessor(options: options, store: reopened, transport: FakeTransport(), initialTime: f.now,
            installationTime: -1, metadata: [:], legacy: LegacyState(), suspended: false, clock: { f.now }, deliver: { $0() }, publish: { _ in }))
        XCTAssertEqual(try reopened.read(id), original)
    }
}
