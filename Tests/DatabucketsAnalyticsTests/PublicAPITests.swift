import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class PublicAPITests: XCTestCase {
    @MainActor
    func testTimerDeliversAndNativeCompletionPublishesOnWorker() async throws {
        var options = testOptions(); options.flushInterval = 0.02
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let started = expectation(description: "timer upload")
        let transport = FakeTransport(onSend: { _ in started.fulfill() })
        let client = try EventClient(options: options, transport: transport, metadata: [:], installationTime: { -1 }, legacy: { LegacyState() })
        try await client.ready.value
        await fulfillment(of: [started], timeout: 3)
        transport.finish(TransportOutcome(disposition: .retire, status: 200, country: "IE"))
        try await client.persist().value
        XCTAssertEqual(client.snapshot.country, "IE")
        client.close()
        try await client.completion.value
    }

    @MainActor
    func testStaticFacadeAllOperationsConfigurationAndReinitialization() async throws {
        XCTAssertNil(DatabucketsTracker.client)
        XCTAssertNil(DatabucketsTracker.ready)
        XCTAssertNil(DatabucketsTracker.completion)
        XCTAssertEqual(DatabucketsTracker.getCountry(), "__")
        XCTAssertThrowsError(try DatabucketsTracker.record("before-init")) { XCTAssertEqual($0 as? SDKError, .notInitialized) }
        var options = testOptions()
        options.initialUserProperties = ["user_pseudo_id": "facade-user"]
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let client = try DatabucketsTracker.initialize(options: options)
        try await client.setSuspended(true).value
        try await XCTUnwrap(DatabucketsTracker.ready).value
        XCTAssertTrue(try DatabucketsTracker.initialize(options: options) === client)
        var mismatch = options; mismatch.apiKey = "other"
        XCTAssertThrowsError(try DatabucketsTracker.initialize(options: mismatch))
        XCTAssertEqual(DatabucketsTracker.getUserPseudoID(), "facade-user")
        XCTAssertEqual(DatabucketsTracker.getDeviceModel(), client.snapshot.deviceModel)
        XCTAssertNil(DatabucketsTracker.lastError)
        try await DatabucketsTracker.setUserProperties(["plan": "premium"]).value
        try await DatabucketsTracker.addVariants(["a", "b", "a"]).value
        try await DatabucketsTracker.removeVariants(["a"]).value
        try await DatabucketsTracker.addSegments(["one", "two"]).value
        try await DatabucketsTracker.removeSegments(["one"]).value
        try await DatabucketsTracker.refreshDeviceProperties().value
        try await DatabucketsTracker.record("facade-event").value
        try await DatabucketsTracker.persist().value
        try await DatabucketsTracker.flush().value
        DatabucketsTracker.close(); DatabucketsTracker.close()
        try await XCTUnwrap(DatabucketsTracker.completion).value
        XCTAssertThrowsError(try client.track("closed"))
        let store = try DiskQueue(options: options)
        let properties = try JSONFields.decode(XCTUnwrap(store.readMetadata("user-properties.json", limit: options.maxUserPropertiesBytes)))
        XCTAssertEqual(properties["realtime_variants"], ["b"])
        XCTAssertEqual(properties["realtime_segments"], ["two"])
        store.close()

        // Exercise the default-directory convenience overload without making a network request.
        let endpoint = URL(string: "https://\(UUID().uuidString.lowercased()).invalid/push")!
        let defaultOptions = EventOptions(endpoint: endpoint, apiKey: "test")
        defer { try? FileManager.default.removeItem(at: defaultOptions.resolvedDirectory) }
        let disabled = try DiskQueue(options: defaultOptions)
        try disabled.atomicWrite(Data("disabled".utf8), name: "sdk-disabled"); disabled.close()
        let next = try DatabucketsTracker.initialize(endpoint: endpoint, apiKey: "test", initialUserProperties: ["a": true])
        try await next.ready.value
        XCTAssertTrue(DatabucketsTracker.snapshot.isDisabled)
        DatabucketsTracker.close()
        try await next.completion.value
    }

    @MainActor
    func testInputValidationAndUnobservedFailureReportedAtClose() async throws {
        var options = testOptions(); options.maxUserPropertiesBytes = 512
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], automaticTimer: false)
        try await client.ready.value
        XCTAssertThrowsError(try client.track(" \n"))
        try await client.addSegments(["", " "]).value
        try await client.removeVariants(["\n"]).value
        let failed = try client.setUserProperties(["x": .string(String(repeating: "x", count: 480))])
        do { try await failed.value; XCTFail("Expected size error") } catch {}
        XCTAssertNotNil(client.lastError)
        client.close()
        do { try await client.completion.value; XCTFail("Expected earlier error") } catch {}
    }

    @MainActor
    func testFullLifecycleQueueImmediatelyClosesAdmissionButDrainsAcceptedWork() async throws {
        var options = testOptions(); options.maxPendingOperations = 1
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let release = DispatchSemaphore(value: 0)
        let transport = FakeTransport()
        let client = try EventClient(options: options, transport: transport, metadata: [:], installationTime: {
            _ = release.wait(timeout: .now() + 5); return -1
        }, legacy: { LegacyState() }, automaticTimer: false)
        let accepted = try client.track("accepted-before-close")
        XCTAssertThrowsError(try client.setSuspended(true)) { XCTAssertEqual($0 as? SDKError, .queueFull) }
        XCTAssertTrue(transport.suspended)
        for _ in 0..<100 {
            XCTAssertThrowsError(try client.setSuspended(false)) { XCTAssertEqual($0 as? SDKError, .closed) }
            XCTAssertThrowsError(try client.track("rejected")) { XCTAssertEqual($0 as? SDKError, .closed) }
        }
        release.signal()
        try await accepted.value
        do { try await client.completion.value; XCTFail("Expected admission failure") }
        catch { XCTAssertEqual(error as? SDKError, .queueFull) }
        let store = try DiskQueue(options: options)
        defer { store.close() }
        var rows: [[String: JSONValue]] = []
        while let id = store.newestID { rows += try events(store.read(id).body); try store.retire(id) }
        XCTAssertEqual(rows.filter { $0["event_name"] == "accepted-before-close" }.count, 1)
    }

    @MainActor
    func testLifecycleStorageFailureClosesAndReleasesLease() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let transport = FakeTransport()
        let client = try EventClient(options: options, transport: transport, metadata: [:], installationTime: { -1 }, legacy: { LegacyState() }, automaticTimer: false)
        try await client.ready.value
        let blocker = options.resolvedDirectory.appendingPathComponent("pending-00000000000000000002.ndjson")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        do { try await client.setSuspended(true).value; XCTFail("Expected failure") } catch {}
        do { try await client.completion.value; XCTFail("Expected close failure") } catch {}
        XCTAssertTrue(transport.suspended)
        try FileManager.default.removeItem(at: blocker)
        let reopened = try DiskQueue(options: options); reopened.close()
    }

    func testConcurrentCallersCanTrackAndCloseWithoutLosingAcceptedPersistedEvents() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], installationTime: { -1 }, legacy: { LegacyState() }, initiallySuspended: true, automaticTimer: false)
        try await client.ready.value
        let operations = LockedValue<[SDKOperation]>([])
        DispatchQueue.concurrentPerform(iterations: 100) { i in
            do { let operation = try client.track("parallel", fields: ["index": .integer(Int64(i))]); operations.withValue { $0.append(operation) } }
            catch { XCTFail("Unexpected rejection: \(error)") }
        }
        DispatchQueue.concurrentPerform(iterations: 20) { _ in client.close() }
        for operation in operations.withValue({ $0 }) { try await operation.value }
        try await client.completion.value
        let store = try DiskQueue(options: options)
        defer { store.close() }
        var indexes = Set<Int64>()
        while let id = store.newestID {
            for row in try events(store.read(id).body) where row["event_name"] == "parallel" {
                indexes.insert(try XCTUnwrap(row["index"]?.integer))
            }
            try store.retire(id)
        }
        XCTAssertEqual(indexes.count, 100)
    }

    func testDeinitializationDrainsBeforeReleasingDirectory() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let transport = FakeTransport()
        var client: EventClient? = try EventClient(options: options, transport: transport, metadata: [:], installationTime: { -1 }, legacy: { LegacyState() }, initiallySuspended: true, automaticTimer: false)
        try await client!.ready.value
        try await client!.track("deinit").value
        weak var weakClient = client
        client = nil
        let released = expectation(description: "asynchronous deinit")
        DispatchQueue.global().async {
            for _ in 0..<1000 {
                if let store = try? DiskQueue(options: options) { store.close(); released.fulfill(); return }
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        await fulfillment(of: [released], timeout: 3)
        XCTAssertNil(weakClient)
    }
}
