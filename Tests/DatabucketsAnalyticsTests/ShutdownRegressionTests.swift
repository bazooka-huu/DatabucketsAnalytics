import Foundation
import XCTest
@testable import DatabucketsAnalytics
#if canImport(UIKit)
import UIKit
#endif

final class ShutdownRegressionTests: XCTestCase {
    func testImplicitShutdownReportsEarlierFailureAndFinalPersistenceFailure() async throws {
        for earlierFailure in [true, false] {
            var options = testOptions(); options.maxUserPropertiesBytes = 512
            defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
            var client: EventClient? = try EventClient(options: options, transport: FakeTransport(), metadata: [:],
                installationTime: { -1 }, legacy: { LegacyState() }, initiallySuspended: earlierFailure, automaticTimer: false)
            try await client!.ready.value
            if earlierFailure {
                do { try await client!.setUserProperties(["large": .string(String(repeating: "x", count: 480))]).value; XCTFail("Expected size error") }
                catch {}
            } else {
                try FileManager.default.createDirectory(at: options.resolvedDirectory.appendingPathComponent("pending-00000000000000000002.ndjson"), withIntermediateDirectories: false)
            }
            let done = expectation(description: "implicit shutdown reports failure")
            let completion = client!.completion
            completion.observe(on: .global()) { result in
                if case .success = result { XCTFail("Expected shutdown failure") }
                done.fulfill()
            }
            client = nil
            await fulfillment(of: [done], timeout: 3)
            XCTAssertTrue(completion.isCompleted)
        }
    }

    func testReleasingClientResolvesRetainedCompletionAfterDraining() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        var client: EventClient? = try EventClient(options: options, transport: FakeTransport(), metadata: [:],
            installationTime: { -1 }, legacy: { LegacyState() }, initiallySuspended: true, automaticTimer: false)
        try await client!.ready.value
        try await client!.track("retained-completion").value
        let completion = client!.completion
        let completed = expectation(description: "implicit shutdown completed")
        completion.observe(on: .global()) { result in
            if case .failure(let error) = result { XCTFail("Unexpected close failure: \(error)") }
            completed.fulfill()
        }
        client = nil
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertTrue(completion.isCompleted)
        let reopened = try DiskQueue(options: options)
        defer { reopened.close() }
        let row = try events(reopened.read(XCTUnwrap(reopened.newestID)).body).first
        XCTAssertEqual(row?["event_name"], "retained-completion")
    }

    #if canImport(UIKit)
    @MainActor
    func testLifecycleAdmissionFailureKeepsLeaseUntilDrain() async throws {
        var options = testOptions(); options.maxPendingOperations = 1
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let release = DispatchSemaphore(value: 0)
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], installationTime: {
            _ = release.wait(timeout: .now() + 5); return -1
        }, legacy: { LegacyState() }, automaticTimer: false)
        let accepted = try client.track("before-lifecycle-overflow")
        let center = NotificationCenter()
        let ended = expectation(description: "lease ended after failed admission drains")
        var endCount = 0
        let tracker = EventTracker(client: client, center: center, beginTask: { _ in UIBackgroundTaskIdentifier(rawValue: 42) }, endTask: { _ in
            XCTAssertTrue(client.completion.isCompleted)
            endCount += 1; ended.fulfill()
        })
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertEqual(endCount, 0)
        release.signal()
        try await accepted.value
        do { try await client.completion.value; XCTFail("Expected queue admission failure") }
        catch { XCTAssertEqual(error as? SDKError, .queueFull) }
        await fulfillment(of: [ended], timeout: 3)
        tracker.close()
        XCTAssertEqual(endCount, 1)
    }

    @MainActor
    func testLeaseHandlesSynchronousExpirationAndReentrantEnd() {
        var ended: [Int] = []
        let expired = BackgroundTaskLease(begin: { expiration in
            expiration(); return UIBackgroundTaskIdentifier(rawValue: 1)
        }, end: { ended.append($0.rawValue) })
        XCTAssertTrue(expired.isFinished)
        expired.finish()
        var lease: BackgroundTaskLease?
        lease = BackgroundTaskLease(begin: { _ in UIBackgroundTaskIdentifier(rawValue: 2) }, end: {
            ended.append($0.rawValue); lease?.finish()
        })
        lease?.finish(); lease?.finish()
        XCTAssertEqual(ended, [1, 2])
        let invalid = BackgroundTaskLease(begin: { expiration in expiration(); return .invalid }, end: { _ in XCTFail("Invalid task ended") })
        invalid.finish()
        let unavailable = BackgroundTaskLease(begin: { _ in .invalid }, end: { _ in XCTFail("Unavailable task ended") })
        XCTAssertTrue(unavailable.isFinished)
    }

    @MainActor
    func testDefaultBackgroundApplicationAdapterPairsBeginAndEnd() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], installationTime: { -1 }, legacy: { LegacyState() }, automaticTimer: false)
        try await client.ready.value
        let center = NotificationCenter()
        let ended = expectation(description: "default adapter ended task")
        let application = TestBackgroundApplication(ended: ended)
        let tracker = EventTracker(client: client, center: center, application: application)
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        try XCTUnwrap(application.expiration)()
        await fulfillment(of: [ended], timeout: 3)
        tracker.close()
        try await client.completion.value
        XCTAssertEqual(application.starts, 1)
    }

    @MainActor
    func testExpirationStillEndsLeaseAfterTrackerIsReleased() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let release = DispatchSemaphore(value: 0)
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], installationTime: {
            _ = release.wait(timeout: .now() + 5); return -1
        }, legacy: { LegacyState() }, automaticTimer: false)
        let center = NotificationCenter()
        var expiration: (() -> Void)?
        var ends = 0
        var tracker: EventTracker? = EventTracker(client: client, center: center, beginTask: {
            expiration = $0; return UIBackgroundTaskIdentifier(rawValue: 42)
        }, endTask: { _ in ends += 1 })
        weak var released = tracker
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        tracker = nil
        XCTAssertNil(released)
        try XCTUnwrap(expiration)()
        XCTAssertEqual(ends, 1, "Expiration must end the OS task even while client shutdown is blocked")
        release.signal()
        try await client.completion.value
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertEqual(ends, 1)
    }
    #endif
}

#if canImport(UIKit)
private final class TestBackgroundApplication: BackgroundTaskApplication {
    let ended: XCTestExpectation
    var starts = 0
    var expiration: (@MainActor @Sendable () -> Void)?
    init(ended: XCTestExpectation) { self.ended = ended }
    func beginBackgroundTask(withName taskName: String?, expirationHandler handler: (@MainActor @Sendable () -> Void)?) -> UIBackgroundTaskIdentifier {
        XCTAssertEqual(taskName, "Databuckets persistence")
        starts += 1
        expiration = handler
        return UIBackgroundTaskIdentifier(rawValue: 42)
    }
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        XCTAssertEqual(identifier.rawValue, 42)
        expiration = nil
        ended.fulfill()
    }
}
#endif
