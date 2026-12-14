#if canImport(UIKit)
import UIKit
import XCTest
@testable import DatabucketsAnalytics

final class UIKitIntegrationTests: XCTestCase {
    @MainActor
    func testCloseKeepsBackgroundLeaseUntilAcceptedWorkDrains() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let release = DispatchSemaphore(value: 0)
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], installationTime: {
            _ = release.wait(timeout: .now() + 5); return -1
        }, legacy: { LegacyState() }, automaticTimer: false)
        let center = NotificationCenter()
        let ended = expectation(description: "lease ended after drain")
        var endCount = 0
        let tracker = EventTracker(client: client, center: center, beginTask: { _ in UIBackgroundTaskIdentifier(rawValue: 42) }, endTask: { _ in
            XCTAssertTrue(client.completion.isCompleted)
            endCount += 1
            ended.fulfill()
        })
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        tracker.close()
        XCTAssertEqual(endCount, 0)
        release.signal()
        try await client.completion.value
        await fulfillment(of: [ended], timeout: 3)
        XCTAssertEqual(endCount, 1)
    }

    @MainActor
    func testNativeLifecycleBackgroundTaskPair() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let disabled = try DiskQueue(options: options)
        try disabled.atomicWrite(Data("disabled".utf8), name: "sdk-disabled"); disabled.close()
        let tracker = try EventTracker(options: options)
        try await tracker.client.ready.value
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        try await tracker.client.persist().value
        tracker.close()
        try await tracker.client.completion.value
    }

    @MainActor
    func testOldBackgroundExpirationCannotEndNewLease() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let release = DispatchSemaphore(value: 0)
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], installationTime: {
            _ = release.wait(timeout: .now() + 5); return -1
        }, legacy: { LegacyState() }, automaticTimer: false)
        let center = NotificationCenter()
        var expirations: [() -> Void] = []
        var ended: [Int] = []
        let endedBoth = expectation(description: "both leases ended"); endedBoth.expectedFulfillmentCount = 2
        let tracker = EventTracker(client: client, center: center, beginTask: { callback in
            expirations.append(callback)
            return UIBackgroundTaskIdentifier(rawValue: expirations.count)
        }, endTask: { ended.append($0.rawValue); endedBoth.fulfill() })
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        expirations[0]()
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        expirations[0]() // Late expiration from the old lease.
        XCTAssertEqual(ended, [1])
        XCTAssertEqual(expirations.count, 2)
        release.signal()
        try await client.persist().value
        tracker.close()
        try await client.completion.value
        await fulfillment(of: [endedBoth], timeout: 3)
        XCTAssertEqual(ended, [1, 2])
    }

    @MainActor
    func testAdapterNotificationsFailureCleanupAndConcurrentClose() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], installationTime: { -1 }, legacy: { LegacyState() }, initiallySuspended: true, automaticTimer: false)
        let center = NotificationCenter()
        let tracker = EventTracker(client: client, center: center, beginTask: { _ in .invalid }, endTask: { _ in XCTFail("Invalid lease") })
        try await client.ready.value
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await client.persist().value
        center.post(name: UIApplication.willTerminateNotification, object: nil)
        try await client.completion.value
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                DispatchQueue.concurrentPerform(iterations: 20) { _ in tracker.close() }
                continuation.resume()
            }
        }
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @MainActor
    func testAdapterDeinitEndsOutstandingBackgroundTask() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], installationTime: { -1 }, legacy: { LegacyState() }, automaticTimer: false)
        try await client.ready.value
        let ended = expectation(description: "background task ended")
        let center = NotificationCenter()
        var tracker: EventTracker? = EventTracker(client: client, center: center,
            beginTask: { _ in UIBackgroundTaskIdentifier(rawValue: 42) },
            endTask: { XCTAssertEqual($0.rawValue, 42); ended.fulfill() })
        weak var weakTracker = tracker
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        tracker = nil
        XCTAssertNil(weakTracker)
        await fulfillment(of: [ended], timeout: 3)
        try await client.completion.value
    }

    func testUIKitEntryPointsRejectBackgroundThread() async throws {
        let done = expectation(description: "off-main validation")
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], automaticTimer: false)
        try await client.ready.value
        DispatchQueue.global().async {
            XCTAssertFalse(Thread.isMainThread)
            func rejects(_ action: () throws -> Void) {
                do { try action(); XCTFail("Expected main-thread requirement") } catch {}
            }
            rejects { _ = try EventClient(options: options) }
            rejects { _ = try EventTracker(options: options) }
            rejects { _ = try DatabucketsTracker.initialize(options: options) }
            rejects { _ = try client.refreshDeviceProperties() }
            rejects { _ = try client.setSuspended(true) }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 3)
        client.close()
        try await client.completion.value
    }

    @MainActor
    func testNativeDeviceMetadataIsCapturedAndPersisted() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let metadata = try DeviceProperties.capture()
        XCTAssertEqual(metadata["device.mobile_brand_name"], "Apple")
        XCTAssertEqual(metadata["device.operating_system"], "iOS")
        XCTAssertFalse(try XCTUnwrap(metadata["device.mobile_model_name"]?.string).isEmpty)
        XCTAssertEqual(metadata["device.category"], .string(UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "mobile"))

        let client = try EventClient(options: options, transport: FakeTransport(), metadata: metadata,
                                     installationTime: { -1 }, legacy: { LegacyState() },
                                     initiallySuspended: true, automaticTimer: false)
        try await client.ready.value
        try await client.refreshDeviceProperties().value
        XCTAssertEqual(client.snapshot.deviceModel, metadata["device.mobile_model_name"]?.string)
        client.close()
        try await client.completion.value

        let store = try DiskQueue(options: options)
        defer { store.close() }
        let saved = try JSONFields.decode(XCTUnwrap(store.readMetadata("user-properties.json", limit: options.maxUserPropertiesBytes)))
        XCTAssertEqual(saved["device.mobile_brand_name"], "Apple")
        XCTAssertEqual(saved["device.mobile_model_name"], metadata["device.mobile_model_name"])
        XCTAssertEqual(saved["device.user_default_language"], metadata["device.user_default_language"])
        XCTAssertEqual(saved["device.time_zone_offset_seconds"], metadata["device.time_zone_offset_seconds"])
    }

    @MainActor
    func testMainThreadLifecycleCommandsPersistOneFocusPair() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let transport = FakeTransport()
        var now = EventTime(utc: 1_790_000_000_000, monotonic: 100)
        let client = try EventClient(options: options, transport: transport, metadata: DeviceProperties.capture(),
                                     clock: { now }, installationTime: { -1 }, legacy: { LegacyState() },
                                     initiallySuspended: true, automaticTimer: false)
        try await client.ready.value
        try await client.setSuspended(false).value
        try await client.setSuspended(false).value
        now.utc += 2_000; now.monotonic += 2
        try await client.track("level_completed").value
        now.utc += 3_000; now.monotonic += 3
        try await client.setSuspended(true).value
        try await client.setSuspended(true).value
        XCTAssertTrue(transport.suspended)
        client.close()
        try await client.completion.value

        var rows = try transport.bodies.flatMap(events)
        let store = try DiskQueue(options: options)
        defer { store.close() }
        while let id = store.newestID {
            rows.append(contentsOf: try events(store.read(id).body))
            try store.retire(id)
        }
        XCTAssertEqual(rows.filter { $0["event_name"] == "app_focus_start" }.count, 1)
        XCTAssertEqual(rows.filter { $0["event_name"] == "app_focus_end" }.count, 1)
        XCTAssertEqual(rows.first { $0["event_name"] == "level_completed" }?["engagement_time_msec"], 2_000)
        XCTAssertEqual(rows.first { $0["event_name"] == "app_focus_end" }?["engagement_time_msec"], 3_000)
    }
}
#endif
