#if canImport(UIKit)
import UIKit
import XCTest
@testable import DatabucketsAnalytics

final class BackgroundLeaseRegressionTests: XCTestCase {
    @MainActor
    func testEarlierSuspensionCannotEndLeaseWhileLatestSuspensionIsQueued() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let startup = DispatchSemaphore(value: 0)
        let progress = DispatchSemaphore(value: 0)
        defer { startup.signal(); progress.signal() }
        let blocked = expectation(description: "resume is blocked behind the first suspension")
        let ticks = LockedValue(0)
        let now = EventTime(utc: 1_790_000_000_000, monotonic: 100)
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], clock: {
            if !Thread.isMainThread, ticks.withValue({ $0 += 1; return $0 }) == 2 {
                blocked.fulfill()
                XCTAssertEqual(progress.wait(timeout: .now() + 10), .success)
            }
            return now
        }, installationTime: {
            XCTAssertEqual(startup.wait(timeout: .now() + 10), .success)
            return -1
        }, legacy: { LegacyState() }, automaticTimer: false)
        let center = NotificationCenter()
        var starts = 0, ends = 0
        let ended = expectation(description: "latest suspension releases the shared lease once")
        let tracker = EventTracker(client: client, center: center, beginTask: { _ in
            starts += 1
            return UIBackgroundTaskIdentifier(rawValue: starts)
        }, endTask: { _ in ends += 1; ended.fulfill() })
        defer { tracker.close() }

        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let accepted = try client.track("between-focus-transitions")
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        startup.signal()
        await fulfillment(of: [blocked], timeout: 3)
        let callbacks = expectation(description: "earlier suspension callback has run")
        DispatchQueue.main.async { callbacks.fulfill() }
        await fulfillment(of: [callbacks], timeout: 3)
        XCTAssertEqual(starts, 1, "Queued suspensions should share one background budget")
        XCTAssertEqual(ends, 0, "Earlier completion must not release the latest suspension's budget")
        XCTAssertFalse(accepted.isCompleted)

        progress.signal()
        await fulfillment(of: [ended], timeout: 3)
        XCTAssertTrue(accepted.isCompleted)
        try await accepted.value
        tracker.close()
        try await client.completion.value
        XCTAssertEqual(ends, 1)
        let recovered = try DiskQueue(options: options)
        defer { recovered.close() }
        var rows: [[String: JSONValue]] = []
        while let id = recovered.newestID {
            rows += try events(recovered.read(id).body)
            try recovered.retire(id)
        }
        XCTAssertEqual(rows.filter { $0["event_name"] == "between-focus-transitions" }.count, 1)
        XCTAssertEqual(rows.filter { $0["event_name"] == "app_focus_end" }.count, 2)
    }

    @MainActor
    func testFailedSuspensionRetainsLeaseUntilAutomaticShutdownDrains() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let startup = DispatchSemaphore(value: 0)
        let progress = DispatchSemaphore(value: 0)
        defer { startup.signal(); progress.signal() }
        let blocked = expectation(description: "accepted event blocks after suspension fails")
        let ticks = LockedValue(0)
        let now = EventTime(utc: 1_790_000_000_000, monotonic: 100)
        let blocker = options.resolvedDirectory.appendingPathComponent("pending-00000000000000000002.ndjson")
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], clock: {
            if !Thread.isMainThread, ticks.withValue({ $0 += 1; return $0 }) == 1 {
                blocked.fulfill()
                XCTAssertEqual(progress.wait(timeout: .now() + 10), .success)
            }
            return now
        }, installationTime: { -1 }, legacy: {
            // Recovery has finished, but initialization still holds the worker.
            do { try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false) }
            catch { XCTFail("Cannot install storage failure: \(error)") }
            XCTAssertEqual(startup.wait(timeout: .now() + 10), .success)
            return LegacyState()
        }, automaticTimer: false)
        let center = NotificationCenter()
        var ends = 0
        let ended = expectation(description: "failed suspension keeps its lease until shutdown")
        let tracker = EventTracker(client: client, center: center,
            beginTask: { _ in UIBackgroundTaskIdentifier(rawValue: 42) }, endTask: { _ in
                XCTAssertTrue(client.completion.isCompleted)
                ends += 1
                ended.fulfill()
            })
        defer { tracker.close() }
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        let accepted = try client.track("accepted-before-lifecycle-failure")
        startup.signal()
        await fulfillment(of: [blocked], timeout: 3)
        let callbacks = expectation(description: "failed suspension callback has run")
        DispatchQueue.main.async { callbacks.fulfill() }
        await fulfillment(of: [callbacks], timeout: 3)
        XCTAssertEqual(ends, 0)
        XCTAssertFalse(client.completion.isCompleted)
        try FileManager.default.removeItem(at: blocker)
        progress.signal()
        try await accepted.value
        await fulfillment(of: [ended], timeout: 3)
        do { try await client.completion.value; XCTFail("Expected lifecycle storage failure") }
        catch { XCTAssertTrue(error is SDKError) }
        XCTAssertEqual(ends, 1)
        let recovered = try DiskQueue(options: options)
        defer { recovered.close() }
        var rows: [[String: JSONValue]] = []
        while let id = recovered.newestID {
            rows += try events(recovered.read(id).body)
            try recovered.retire(id)
        }
        XCTAssertEqual(rows.filter { $0["event_name"] == "accepted-before-lifecycle-failure" }.count, 1)
    }
}
#endif
