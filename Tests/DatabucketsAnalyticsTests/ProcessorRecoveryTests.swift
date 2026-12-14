import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class ProcessorRecoveryTests: XCTestCase {
    func testOldLanguageAndCachedCountryMigrateBeforeStartup() throws {
        var options = testOptions(); options.initialUserProperties = ["plan": "premium"]
        let f = try ProcessorFixture(options: options, prepare: { store in
            try store.writeMetadata(["device.language": "vi", "user_pseudo_id": "persisted", "plan": "free"], name: "user-properties.json")
            try store.atomicWrite(Data("VN".utf8), name: "country-code.txt")
        })
        f.drain()
        XCTAssertEqual(f.snapshot.country, "VN")
        XCTAssertEqual(f.snapshot.userPseudoID, "persisted")
        XCTAssertEqual(f.processor.properties["device.user_default_language"], "vi")
        XCTAssertNil(f.processor.properties["device.language"])
        XCTAssertEqual(try f.recorded().first?["geo.country"], "VN")
        XCTAssertEqual(try f.recorded().first?["plan"], "premium")
    }

    func testCountryReadFailureRetriesWithoutReplacingCommittedIdentity() throws {
        let f = try ProcessorFixture(prepare: { store in
            try FileManager.default.createDirectory(at: store.path("country-code.txt"), withIntermediateDirectories: false)
        })
        let identity = f.snapshot.userPseudoID
        XCTAssertNotNil(f.snapshot.lastError)
        XCTAssertEqual(f.snapshot.country, "__")
        try FileManager.default.removeItem(at: f.store.path("country-code.txt"))
        try f.store.atomicWrite(Data("IE".utf8), name: "country-code.txt")
        f.processor.tick()
        XCTAssertEqual(f.snapshot.country, "IE")
        XCTAssertEqual(f.snapshot.userPseudoID, identity)
    }

    func testCountryWriteFailureRetriesSameCountryAndMetadataCanRecover() throws {
        let f = try ProcessorFixture()
        try FileManager.default.createDirectory(at: f.store.path("country-code.txt"), withIntermediateDirectories: false)
        f.processor.flush()
        f.transport.finish(TransportOutcome(disposition: .retire, status: 200, country: "VN"))
        XCTAssertEqual(f.snapshot.country, "__")
        XCTAssertNotNil(f.snapshot.lastError)
        try FileManager.default.removeItem(at: f.store.path("country-code.txt"))
        f.advance(2); f.processor.tick()
        XCTAssertEqual(f.snapshot.country, "VN")
        f.processor.refreshDevice(["device.mobile_model_name": "new-model"])
        XCTAssertEqual(f.snapshot.deviceModel, "new-model")
    }

    func test410ClosesGateEvenWhenDisableMarkerCannotBeWritten() throws {
        let f = try ProcessorFixture()
        try FileManager.default.createDirectory(at: f.store.path("sdk-disabled"), withIntermediateDirectories: false)
        f.processor.flush()
        f.transport.finish(TransportOutcome(disposition: .disable, status: 410))
        XCTAssertTrue(f.snapshot.isDisabled)
        XCTAssertTrue(f.transport.suspended)
        let properties = f.processor.properties
        try f.processor.setProperties(["ignored": true])
        XCTAssertEqual(f.processor.properties, properties)
        try FileManager.default.removeItem(at: f.store.path("sdk-disabled"))
        f.advance(2); f.processor.tick()
        XCTAssertEqual(try f.store.readMetadata("sdk-disabled", limit: 64), Data("HTTP 410\n".utf8))
    }

    func testPreSendFailureRestoresExactMemoryBatchAndHonorsBackoff() throws {
        let f = try ProcessorFixture()
        f.drain()
        f.transport.failBeforeSend = true
        try f.processor.track(name: "offline", fields: ["a": 2], time: f.now, persistImmediately: false)
        f.processor.flush(); f.processor.tick()
        let saved = try f.store.read(XCTUnwrap(f.store.newestID))
        XCTAssertEqual(try events(saved.body).first?["event_name"], "offline")
        f.transport.failBeforeSend = false
        let count = f.transport.bodies.count
        f.processor.flush()
        XCTAssertEqual(f.transport.bodies.count, count)
        f.advance(2); f.processor.tick()
        XCTAssertEqual(f.transport.bodies.last, saved.body)
    }

    func testFailedRetryTransitionPreservesSendingUntilRetryCanCommit() throws {
        let f = try ProcessorFixture()
        let batch = try f.store.read(XCTUnwrap(f.store.newestID))
        f.processor.flush()
        let blocker = f.store.path(String(format: "pending-%020llu.ndjson", batch.id))
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        f.transport.finish(TransportOutcome(disposition: .retry, status: 503))
        XCTAssertNil(f.store.newestID)
        XCTAssertNotNil(f.snapshot.lastError)
        try FileManager.default.removeItem(at: blocker)
        f.advance(2); f.processor.tick()
        XCTAssertEqual(try f.store.read(batch.id), batch)
    }

    func testCheckpointAndMemoryFailuresRetryAfterDiskRecovers() throws {
        let f = try ProcessorFixture()
        f.drain()
        try f.processor.track(name: "in-flight", fields: [:], time: f.now, persistImmediately: false)
        f.processor.flush()
        try f.processor.track(name: "waiting", fields: [:], time: f.now, persistImmediately: false)
        let blocker = f.store.path("pending-00000000000000000003.ndjson")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        let state = try XCTUnwrap(f.store.readMetadata("session.json", limit: 65536))
        try FileManager.default.removeItem(at: f.store.path("session.json"))
        try FileManager.default.createDirectory(at: f.store.path("session.json"), withIntermediateDirectories: false)
        f.advance(1); f.processor.tick()
        XCTAssertNotNil(f.snapshot.lastError)
        try FileManager.default.removeItem(at: blocker)
        try FileManager.default.removeItem(at: f.store.path("session.json"))
        try f.store.atomicWrite(state, name: "session.json")
        f.advance(2); f.processor.tick()
        XCTAssertEqual(try events(f.store.read(3).body).first?["event_name"], "waiting")
        try f.processor.persist()
    }

    func testSessionCounterExhaustionIsReportedWithoutOverflow() throws {
        for active in [true, false] {
            let f = try ProcessorFixture(prepare: { store in
                try store.writeMetadata(SessionState(id: "last", number: Int64.max, lastActivity: 1_790_000_000_000, active: active), name: "session.json")
            })
            f.advance(1801)
            XCTAssertThrowsError(try f.processor.track(name: "cannot-start", fields: [:], time: f.now, persistImmediately: false))
            XCTAssertEqual(f.processor.session.number, Int64.max)
        }
    }

    func testLateUploadCompletionAfterCloseCannotDisableReopenedStore() throws {
        let f = try ProcessorFixture()
        f.processor.flush()
        let late = try XCTUnwrap(f.transport.completion)
        try f.processor.close(); try f.processor.close()
        late(TransportOutcome(disposition: .disable, status: 410))
        f.processor.tick()
        XCTAssertFalse(f.store.exists("sdk-disabled"))
        let reopened = try DiskQueue(options: f.options)
        reopened.close()
    }

    func testBatchCountBoundaryAndInvalidTimezone() throws {
        var options = testOptions(); options.maxBatchEvents = 1
        let f = try ProcessorFixture(options: options)
        f.drain()
        try f.processor.setProperties(["device.time_zone_offset_seconds": 86400])
        for name in ["a", "b"] { try f.processor.track(name: name, fields: [:], time: f.now, persistImmediately: false) }
        f.drain()
        let rows = try f.recorded().filter { $0["event_name"] == "a" || $0["event_name"] == "b" }
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy {
            $0["event_local_day_of_week"] == "-1 - Unknown" && $0["event_local_hour"] == -1 && $0["event_local_hour_minute"] == -1
        })
        XCTAssertEqual(EventProcessor.dateNumber(253402300800000), .null)
    }
}
