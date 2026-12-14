import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class EventProcessorTests: XCTestCase {
    func testInitialPropertiesAndProtectedMetadataAppearOnStartupEvents() throws {
        var options = testOptions()
        options.initialUserProperties = ["plan": "premium", "sdk_ver": "wrong", "platform": "wrong", "user_pseudo_id": "stable"]
        let fixture = try ProcessorFixture(options: options, installed: 1_789_000_000_000)
        fixture.drain()
        let rows = try fixture.recorded()
        XCTAssertEqual(Set(rows.compactMap { $0["event_name"]?.string }), ["first_open", "session_start"])
        for row in rows {
            XCTAssertEqual(row["plan"], "premium")
            XCTAssertEqual(row["sdk_ver"], .string(SDKInfo.version))
            XCTAssertEqual(row["sdk_ver_num"], .integer(Int64(SDKInfo.versionNumber)))
            XCTAssertEqual(row["platform"], "ios")
            XCTAssertEqual(row["user_pseudo_id"], "stable")
            XCTAssertEqual(row["session_number"], 1)
        }
        XCTAssertEqual(rows.last?["event_name"], "first_open", "Historical first-open is oldest in LIFO order")
    }

    func testPropertiesOverrideOrdinaryFieldsButNotSDKTimingOrSessionFields() throws {
        let f = try ProcessorFixture()
        f.drain(); f.advance(2)
        try f.processor.setProperties(["event_name": "saved_name", "score": 20, "session_number": 99, "_ts": 1])
        try f.processor.track(name: "caller_name", fields: ["score": 1, "engagement_time_msec": 9000], time: f.now, persistImmediately: false)
        f.drain()
        let event = try XCTUnwrap(f.recorded().last)
        XCTAssertEqual(event["event_name"], "saved_name")
        XCTAssertEqual(event["score"], 20)
        XCTAssertEqual(event["session_number"], 1)
        XCTAssertEqual(event["_ts"], .integer(f.now.utc))
        XCTAssertEqual(event["engagement_time_msec"], 2000)
        XCTAssertEqual(event["realtime_variants"], .null)
    }

    func testTimestampRetentionAndLocalTimeStayWithCapturedEvent() throws {
        let installed: Int64 = 1_779_753_600_000 // 2026-05-26 UTC
        let f = try ProcessorFixture(installed: installed)
        f.drain()
        f.now = EventTime(utc: installed + 116 * 86_400_000 + 6 * 3_600_000 + 37 * 60_000, monotonic: 102)
        try f.processor.track(name: "timing", fields: [:], time: f.now, persistImmediately: false)
        f.advance(3600)
        f.drain()
        let event = try XCTUnwrap(f.recorded().first { $0["event_name"] == "timing" })
        XCTAssertEqual(event["retention_day"], 116)
        XCTAssertEqual(event["retention_hour"], 2790)
        XCTAssertEqual(event["retention_minute"], 167437)
        XCTAssertEqual(event["event_local_hour"], 6)
        XCTAssertEqual(event["event_local_hour_minute"], 637)
        XCTAssertEqual(event["_ts"], .integer(f.now.utc - 3_600_000))
    }

    func testRetentionDayCountsUTCMidnightsWhileHoursAndMinutesUseElapsedTime() throws {
        let installed: Int64 = 1_779_753_600_000 + 23 * 3_600_000 + 30 * 60_000 // 2026-05-26 23:30 UTC
        let f = try ProcessorFixture(installed: installed)
        f.drain()
        try f.processor.setProperties(["device.time_zone_offset_seconds": 25_200]) // UTC+7
        let cases: [(name: String, elapsed: Int64, day: Int64, hour: Int64, minute: Int64)] = [
            ("previous_day", -86_400_000, 0, 0, 0),
            ("at_first_open", 0, 0, 0, 0),
            ("before_midnight", 30 * 60_000 - 1, 0, 0, 29),
            ("at_midnight", 30 * 60_000, 1, 0, 30),
            ("before_full_day", 86_400_000 - 1, 1, 23, 1439),
            ("at_full_day", 86_400_000, 1, 24, 1440),
            ("at_second_midnight", 86_400_000 + 30 * 60_000, 2, 24, 1470)
        ]
        for sample in cases {
            f.now = EventTime(utc: installed + sample.elapsed, monotonic: f.now.monotonic + 1)
            try f.processor.track(name: sample.name, fields: [:], time: f.now, persistImmediately: false)
        }
        f.drain()
        let rows = try f.recorded()
        for sample in cases {
            let event = try XCTUnwrap(rows.first { $0["event_name"]?.string == sample.name })
            XCTAssertEqual(event["retention_day"], .integer(sample.day), sample.name)
            XCTAssertEqual(event["retention_hour"], .integer(sample.hour), sample.name)
            XCTAssertEqual(event["retention_minute"], .integer(sample.minute), sample.name)
            XCTAssertEqual(event["install_day"], 20260526, sample.name)
        }
    }

    func testRetentionDayMatchesUTCCalendarAcrossLeapDaysAndYearChanges() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let formatter = ISO8601DateFormatter()
        let anchors = ["2024-02-28T23:59:59Z", "2024-02-29T23:59:59Z",
                       "2025-12-31T23:59:59Z", "2026-03-29T00:59:59Z", "2026-10-25T00:59:59Z"]
        var seed: UInt64 = 20261016
        for anchor in anchors {
            let firstOpen = try XCTUnwrap(formatter.date(from: anchor)).addingTimeInterval(0.999)
            let installed = Int64((firstOpen.timeIntervalSince1970 * 1000).rounded())
            let f = try ProcessorFixture(installed: installed)
            f.drain()
            try f.processor.setProperties(["device.time_zone_offset_seconds": -28_800, "retention_day": -99])
            var offsets: [Int64] = [-86_400_000, -1, 0, 1, 1001, 86_400_000, 2 * 86_400_000]
            for _ in 0..<32 {
                seed = seed &* 6364136223846793005 &+ 1
                offsets.append(Int64(seed % (400 * 86_400_000)))
            }
            for (index, offset) in offsets.enumerated() {
                f.now = EventTime(utc: installed + offset, monotonic: f.now.monotonic + 1)
                try f.processor.track(name: "calendar_\(index)", fields: ["retention_day": 999],
                                      time: f.now, persistImmediately: false)
            }
            f.drain()
            let rows = try f.recorded()
            for (index, offset) in offsets.enumerated() {
                let event = try XCTUnwrap(rows.first { $0["event_name"]?.string == "calendar_\(index)" })
                let eventDate = firstOpen.addingTimeInterval(Double(offset) / 1000)
                let days = try XCTUnwrap(calendar.dateComponents([.day], from: calendar.startOfDay(for: firstOpen),
                                                                to: calendar.startOfDay(for: eventDate)).day)
                XCTAssertEqual(event["retention_day"], .integer(Int64(max(0, days))), "\(anchor), offset \(offset)")
            }
        }
    }

    func testUnknownInstallTimestampDoesNotEmitFirstOpen() throws {
        let f = try ProcessorFixture()
        f.drain()
        XCTAssertEqual(f.snapshot.firstOpenTimestamp, -1)
        XCTAssertEqual(try f.recorded().count, 1)
        XCTAssertEqual(try f.recorded()[0]["retention_day"], .null)
        XCTAssertEqual(try f.recorded()[0]["retention_hour"], .null)
        XCTAssertEqual(try f.recorded()[0]["retention_minute"], .null)
        XCTAssertEqual(try f.recorded()[0]["install_day"], .null)
    }

    func testFocusEngagementAndThirtyMinuteSessionExpiry() throws {
        let f = try ProcessorFixture()
        f.drain(); f.advance(2)
        try f.processor.track(name: "first", fields: [:], time: f.now, persistImmediately: false)
        f.advance(3)
        try f.processor.setSuspended(true, time: f.now, metadata: nil)
        f.advance(3600)
        try f.processor.setSuspended(false, time: f.now, metadata: nil)
        f.advance(4)
        try f.processor.track(name: "second", fields: [:], time: f.now, persistImmediately: false)
        f.drain()
        let rows = try f.recorded()
        XCTAssertEqual(rows.first { $0["event_name"] == "first" }?["engagement_time_msec"], 2000)
        XCTAssertEqual(rows.first { $0["event_name"] == "app_focus_end" }?["engagement_time_msec"], 3000)
        XCTAssertEqual(rows.first { $0["event_name"] == "session_end" }?["engagement_time_msec"], 0)
        XCTAssertEqual(rows.first { $0["event_name"] == "second" }?["engagement_time_msec"], 4000)
        XCTAssertEqual(rows.first { $0["event_name"] == "second" }?["session_number"], 2)
        XCTAssertEqual(rows.filter { $0["event_name"] == "app_focus_start" }.count, 1)
    }

    func testRejectedOversizedEventDoesNotConsumeEngagement() throws {
        var options = testOptions(); options.maxBatchBytes = 1600
        let f = try ProcessorFixture(options: options)
        f.drain(); f.advance(2)
        XCTAssertThrowsError(try f.processor.track(name: "large", fields: ["text": .string(String(repeating: "x", count: 1400))], time: f.now, persistImmediately: false))
        f.advance(3)
        try f.processor.track(name: "small", fields: [:], time: f.now, persistImmediately: false)
        f.drain()
        XCTAssertEqual(try f.recorded().last?["engagement_time_msec"], 5000)
    }

    func test503RetryPreservesExactBytesAndRespectsBackoff() throws {
        let f = try ProcessorFixture()
        f.drain(); f.advance(1)
        try f.processor.track(name: "retry_me", fields: [:], time: f.now, persistImmediately: false)
        f.processor.flush()
        let original = try XCTUnwrap(f.transport.bodies.last)
        let count = f.transport.bodies.count
        f.transport.finish(TransportOutcome(disposition: .retry, status: 503))
        f.processor.flush()
        XCTAssertEqual(f.transport.bodies.count, count)
        f.advance(2); f.processor.tick()
        XCTAssertEqual(f.transport.bodies.count, count + 1)
        XCTAssertEqual(f.transport.bodies.last, original)
    }

    func testSlowRequestDoesNotBlockNewerPersistenceDeadline() throws {
        let f = try ProcessorFixture()
        f.drain()
        try f.processor.track(name: "slow", fields: [:], time: f.now, persistImmediately: false)
        f.processor.flush()
        XCTAssertNotNil(f.transport.completion)
        f.advance(0.5)
        try f.processor.track(name: "newer", fields: [:], time: f.now, persistImmediately: false)
        f.advance(1)
        f.processor.tick()
        let saved = try f.store.read(XCTUnwrap(f.store.newestID))
        XCTAssertEqual(try events(saved.body).first?["event_name"], "newer")
        XCTAssertEqual(f.transport.bodies.count, 2)
    }

    func test410PersistsDisablementAndIgnoresFurtherEvents() throws {
        let f = try ProcessorFixture()
        f.processor.flush()
        f.transport.finish(TransportOutcome(disposition: .disable, status: 410))
        XCTAssertTrue(f.snapshot.isDisabled)
        XCTAssertTrue(f.store.exists("sdk-disabled"))
        let count = f.store.count
        try f.processor.track(name: "ignored", fields: [:], time: f.now, persistImmediately: true)
        XCTAssertEqual(f.store.count, count)
        f.processor.flush()
        XCTAssertNil(f.transport.completion)
    }

    func testFirstSuccessfulCountryIsCachedAndNeverReplaced() throws {
        let f = try ProcessorFixture()
        f.processor.flush()
        f.transport.finish(TransportOutcome(disposition: .retire, status: 200, country: "VN"))
        XCTAssertEqual(f.snapshot.country, "VN")
        try f.processor.track(name: "country", fields: [:], time: f.now, persistImmediately: false)
        f.processor.flush()
        XCTAssertEqual(try events(XCTUnwrap(f.transport.bodies.last)).first?["geo.country"], "VN")
        f.transport.finish(TransportOutcome(disposition: .retire, status: 200, country: "US"))
        XCTAssertEqual(f.snapshot.country, "VN")
        XCTAssertEqual(try f.store.readMetadata("country-code.txt", limit: 64), Data("VN".utf8))
    }

    func testLegacyIdentityAndCounterMigrateWithoutFirstOpenReplay() throws {
        let f = try ProcessorFixture(legacy: LegacyState(userID: "old-user", sessionNumber: 12, firstOpen: 1_700_000_000_000))
        f.drain()
        XCTAssertEqual(f.snapshot.userPseudoID, "old-user")
        XCTAssertEqual(f.snapshot.sessionNumber, 13)
        XCTAssertEqual(f.snapshot.firstOpenTimestamp, 1_700_000_000_000)
        XCTAssertFalse(try f.recorded().contains { $0["event_name"] == "first_open" })
    }

    func testSessionOutboxResumesWithoutDuplicatingBoundary() throws {
        let options = testOptions()
        let f = try ProcessorFixture(options: options)
        let id = try XCTUnwrap(f.store.newestID)
        let batch = try f.store.read(id)
        var state = f.processor.session
        state.pendingID = id; state.pendingEvent = String(data: batch.body, encoding: .utf8)
        try f.store.writeMetadata(state, name: "session.json")
        f.store.close()
        let recovered = try ProcessorFixture(options: options)
        XCTAssertNil(recovered.processor.session.pendingID)
        XCTAssertEqual(recovered.store.count, 1)
        XCTAssertEqual(recovered.snapshot.sessionNumber, 1)
    }

    func testPropertyFailureLeavesPreviousSnapshotActive() throws {
        var options = testOptions(); options.maxUserPropertiesBytes = 512
        let f = try ProcessorFixture(options: options)
        try f.processor.setProperties(["plan": "free"])
        XCTAssertThrowsError(try f.processor.setProperties(["plan": "premium", "huge": .string(String(repeating: "a", count: 512))]))
        XCTAssertEqual(f.processor.properties["plan"], "free")
    }

    func testLocalTimeUsesWinningOffsetAndItsOwnTypedDefaults() throws {
        let f = try ProcessorFixture(installed: 1_700_000_000_000, metadata: [:])
        f.drain()
        for row in try f.recorded() {
            XCTAssertEqual(row["event_local_day_of_week"], "-1 - Unknown")
            XCTAssertEqual(row["event_local_hour"], -1)
            XCTAssertEqual(row["event_local_hour_minute"], -1)
        }
        let offset = "device.time_zone_offset_seconds"
        // 2024-01-06 23:05 UTC (Saturday). An event offset of +1 hour crosses into Sunday.
        f.now.utc = 1_704_582_300_000
        let cases: [(JSONValue?, JSONValue, JSONValue, JSONValue)] = [
            (.none, "0 - Sunday", 0, 5), (0, "6 - Saturday", 23, 2305),
            (.null, "-1 - Unknown", -1, -1), (.double(3600), "-1 - Unknown", -1, -1)
        ]
        for (saved, day, hour, hhmm) in cases {
            if let saved { try f.processor.setProperties([offset: saved]) }
            try f.processor.track(name: "local", fields: [offset: 3600, "event_local_hour": 99], time: f.now, persistImmediately: true)
            f.drain()
            let row = try XCTUnwrap(f.recorded().last { $0["event_name"] == "local" })
            XCTAssertEqual(row["event_local_day_of_week"], day)
            XCTAssertEqual(row["event_local_hour"], hour)
            XCTAssertEqual(row["event_local_hour_minute"], hhmm)
        }
        // The UTC timestamp is valid at the end of year 9999, but UTC+1 would be in year 10000.
        try f.processor.setProperties([offset: 3600])
        f.now.utc = 253_402_300_799_999
        try f.processor.track(name: "outside_local_range", fields: [:], time: f.now, persistImmediately: true)
        f.drain()
        let outside = try XCTUnwrap(f.recorded().first { $0["event_name"] == "outside_local_range" })
        XCTAssertEqual(outside["event_local_hour"], -1)
    }

    func testArrayHelpersCompareOrdinallyAndOnlyClearAfterAnActualRemoval() throws {
        let f = try ProcessorFixture()
        for key in ["realtime_segments", "realtime_variants"] {
            try f.processor.modifyArray(key: key, values: ["missing"], removing: true)
            XCTAssertNil(f.processor.properties[key])
            let composed = "\u{e9}", decomposed = "e\u{301}"
            try f.processor.modifyArray(key: key, values: [composed, decomposed, composed], removing: false)
            XCTAssertEqual(f.processor.properties[key]?.array?.count, 2)
            try f.processor.modifyArray(key: key, values: [composed], removing: true)
            let remaining = try XCTUnwrap(f.processor.properties[key]?.array?.first?.string)
            XCTAssertEqual(Array(remaining.utf8), Array(decomposed.utf8))
            try f.processor.modifyArray(key: key, values: [decomposed], removing: true)
            XCTAssertEqual(f.processor.properties[key], .null)
            for invalid: JSONValue in ["scalar", ["ok", 1]] {
                try f.processor.setProperties([key: invalid])
                XCTAssertThrowsError(try f.processor.modifyArray(key: key, values: ["new"], removing: false))
                XCTAssertEqual(f.processor.properties[key], invalid)
            }
        }
    }

    func testVariantsAreOrderedDistinctAndPersisted() throws {
        let f = try ProcessorFixture()
        try f.processor.modifyArray(key: "realtime_variants", values: ["a", "b", "a"], removing: false)
        try f.processor.modifyArray(key: "realtime_variants", values: ["a"], removing: true)
        XCTAssertEqual(f.processor.properties["realtime_variants"], ["b"])
        let disk = try JSONFields.decode(XCTUnwrap(f.store.readMetadata("user-properties.json", limit: 65536)))
        XCTAssertEqual(disk["realtime_variants"], ["b"])
    }

    func testFailedMemorySaveRetainsAcceptedEventForLaterPersistence() throws {
        let f = try ProcessorFixture()
        f.drain()
        try f.processor.track(name: "retained", fields: [:], time: f.now, persistImmediately: false)
        // The startup batch used ID 1. A directory at ID 2 forces the atomic rename to fail.
        let blocker = f.store.path("pending-00000000000000000002.ndjson")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        XCTAssertThrowsError(try f.processor.persist())
        try FileManager.default.removeItem(at: blocker)
        try f.processor.persist()
        let body = try f.store.read(XCTUnwrap(f.store.newestID)).body
        XCTAssertEqual(try events(body).filter { $0["event_name"] == "retained" }.count, 1)
    }

    func testOptionalDeviceMetadataFailureDoesNotFailInitialization() throws {
        var options = testOptions(); options.maxUserPropertiesBytes = 512
        let store = try DiskQueue(options: options)
        defer { store.close(); try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        var snapshot = ClientSnapshot()
        let now = EventTime(utc: 1_790_000_000_000, monotonic: 1)
        let processor = try EventProcessor(options: options, store: store, transport: FakeTransport(), initialTime: now,
                                           installationTime: -1, metadata: ["large_optional": .string(String(repeating: "x", count: 600))],
                                           legacy: LegacyState(), suspended: false, clock: { now }, deliver: { $0() }, publish: { snapshot = $0 })
        XCTAssertEqual(snapshot.sessionNumber, 1)
        XCTAssertNotNil(snapshot.lastError)
        XCTAssertNil(processor.properties["large_optional"])
    }

    func testPendingFirstOpenEventuallyCommitsAfterQuotaDrains() throws {
        var options = testOptions(); options.maxDiskFiles = 1
        let f = try ProcessorFixture(options: options, installed: 1_700_000_000_000)
        XCTAssertEqual(f.store.count, 1)
        XCTAssertNotNil(f.snapshot.lastError)
        f.drain()
        f.advance(2); f.drain()
        let names = try f.recorded().compactMap { $0["event_name"]?.string }
        XCTAssertEqual(names.filter { $0 == "session_start" }.count, 1)
        XCTAssertEqual(names.filter { $0 == "first_open" }.count, 1)
    }

    func testDisableMarkerSurvivesRestart() throws {
        let options = testOptions()
        let f = try ProcessorFixture(options: options)
        f.processor.flush()
        f.transport.finish(TransportOutcome(disposition: .disable, status: 410))
        try f.processor.close()
        let recovered = try ProcessorFixture(options: options)
        XCTAssertTrue(recovered.snapshot.isDisabled)
        recovered.drain()
        XCTAssertTrue(recovered.transport.bodies.isEmpty)
    }

    func testConcurrentCaptureOrderCannotDoubleCountEngagement() throws {
        let f = try ProcessorFixture()
        f.drain()
        for (name, monotonic) in [("newer-capture", 101.0), ("older-capture", 100.5), ("latest-capture", 102.0)] {
            var time = f.now; time.monotonic = monotonic
            try f.processor.track(name: name, fields: [:], time: time, persistImmediately: false)
        }
        f.drain()
        let rows = try f.recorded()
        XCTAssertEqual(rows.first { $0["event_name"] == "newer-capture" }?["engagement_time_msec"], 1000)
        XCTAssertEqual(rows.first { $0["event_name"] == "older-capture" }?["engagement_time_msec"], 0)
        XCTAssertEqual(rows.first { $0["event_name"] == "latest-capture" }?["engagement_time_msec"], 1000)
    }

    func testSubMillisecondEventsRetainAccumulatedEngagement() throws {
        let f = try ProcessorFixture()
        f.drain()
        for index in 1...3 {
            var time = f.now; time.monotonic += Double(index) * 0.0006
            try f.processor.track(name: "rapid", fields: [:], time: time, persistImmediately: false)
        }
        f.drain()
        let engagement = try f.recorded().filter { $0["event_name"] == "rapid" }.compactMap { $0["engagement_time_msec"]?.integer }.reduce(0, +)
        XCTAssertEqual(engagement, 1)
    }
}
