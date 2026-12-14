import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import DatabucketsAnalytics

final class APIAndTransportTests: XCTestCase {
    func testOptionsRejectUnsafeEndpointsAndCredentials() throws {
        for endpoint in ["https:push", "http://example.com/push", "https://example.com/other", "https://user@example.com/push", "https://example.com/push#fragment"] {
            XCTAssertThrowsError(try EventOptions(endpoint: URL(string: endpoint)!, apiKey: "key").validated())
        }
        var options = testOptions(); options.apiKey = "key\nInjected: yes"
        XCTAssertThrowsError(try options.validated())
        options = testOptions(); options.maxRetryDelay = .nan
        XCTAssertThrowsError(try options.validated())
    }

    func testCountryQueryPreservesOtherParametersAndReplacesAllDuplicates() {
        let options = EventOptions(endpoint: URL(string: "https://example.com/push?tenant=a%20b&resolve_country=false&RESOLVE_COUNTRY=no")!, apiKey: "key")
        let items = URLComponents(url: options.requestURL, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(items.filter { $0.name == "resolve_country" }.map(\.value), ["true"])
        XCTAssertEqual(items.first { $0.name == "tenant" }?.value, "a b")
        XCTAssertEqual(items.count, 2)
    }

    func testJSONCaptureLimitsAndImmutableValues() throws {
        var fields: [String: JSONValue] = ["nested": ["a", "b"], "text": "line\nbreak"]
        let captured = try JSONFields.capture(fields, limit: 512)
        fields["nested"] = ["changed"]
        XCTAssertEqual(try JSONFields.decode(captured)["nested"], ["a", "b"])
        XCTAssertFalse(captured.contains(10))
        XCTAssertThrowsError(try JSONFields.capture(["x": .double(.infinity)], limit: 512))
        var deep: JSONValue = nil
        for _ in 0..<33 { deep = .array([deep]) }
        XCTAssertThrowsError(try JSONFields.capture(["x": deep], limit: 1024))
    }

    func testConservativeTransportDispositionMatrix() {
        let classify = URLSessionTransport.classify
        XCTAssertEqual(classify(200, 100, nil, false, Data("COUNTRY:VN".utf8)).country, "VN")
        XCTAssertEqual(classify(503, 100, URLError(.cancelled), true, nil).disposition, .retry)
        XCTAssertEqual(classify(410, 100, URLError(.timedOut), true, nil).disposition, .disable)
        XCTAssertEqual(classify(429, 100, nil, false, nil).disposition, .retire)
        XCTAssertEqual(classify(0, 0, URLError(.notConnectedToInternet), false, nil).disposition, .retry)
        XCTAssertEqual(classify(0, 1, URLError(.notConnectedToInternet), false, nil).disposition, .retire)
        XCTAssertEqual(classify(0, 0, URLError(.timedOut), false, nil).disposition, .retire)
        XCTAssertEqual(classify(0, 0, URLError(.networkConnectionLost), false, nil).disposition, .retire)
        XCTAssertEqual(classify(0, 0, URLError(.cancelled), true, nil).disposition, .retire)
    }

    func testCountryResponseValidation() {
        for input in ["COUNTRY:vn", "COUNTRY:VNN", "VN", "COUNTRY:__", String(repeating: " ", count: 65) + "COUNTRY:VN"] {
            XCTAssertNil(URLSessionTransport.country(from: Data(input.utf8)))
        }
        XCTAssertEqual(URLSessionTransport.country(from: Data(" COUNTRY:IE\n".utf8)), "IE")
    }

    func testBoundedWorkerRejectsImmediatelyAndDrainsBeforeShutdown() throws {
        var options = testOptions(); options.maxPendingOperations = 1
        let worker = SerialWorker(options: options)
        let entered = expectation(description: "entered")
        let finished = expectation(description: "shutdown")
        let release = DispatchSemaphore(value: 0)
        try worker.submit { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
        wait(for: [entered], timeout: 2)
        XCTAssertThrowsError(try worker.submit {}) { XCTAssertEqual($0 as? SDKError, .queueFull) }
        worker.close { finished.fulfill() }
        XCTAssertThrowsError(try worker.submit {}) { XCTAssertEqual($0 as? SDKError, .closed) }
        release.signal()
        wait(for: [finished], timeout: 2)
    }

    func testClientReadyPropertyOrderingPersistenceAndReopen() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], automaticTimer: false)
        try await client.ready.value
        let id = client.snapshot.userPseudoID
        try await client.setUserProperties(["plan": "premium"]).value
        try await client.track("purchase", fields: ["value": 12]).value
        try await client.persist().value
        client.close()
        try await client.completion.value
        let reopened = try EventClient(options: options, transport: FakeTransport(), metadata: [:], automaticTimer: false)
        try await reopened.ready.value
        XCTAssertEqual(reopened.snapshot.userPseudoID, id)
        reopened.close()
        try await reopened.completion.value
    }

    func testInitializationFailureAutomaticallyClosesAndReleasesLease() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let queue = try DiskQueue(options: options)
        try queue.atomicWrite(Data("not json".utf8), name: "user-properties.json")
        queue.close()
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], automaticTimer: false)
        do { try await client.ready.value; XCTFail("Expected corrupt metadata failure") } catch {}
        do { try await client.completion.value; XCTFail("Expected faulted completion") } catch {}
        let acquired = try DiskQueue(options: options)
        acquired.close()
    }

    func testPersistenceBarrierReportsPreviousOperationFailureOnce() async throws {
        var options = testOptions(); options.maxUserPropertiesBytes = 512
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], automaticTimer: false)
        try await client.ready.value
        // Fits the input snapshot but fails when merged with durable SDK properties.
        do { try await client.setUserProperties(["large": .string(String(repeating: "x", count: 450))]).value; XCTFail("Expected merged-property size failure") } catch {}
        do { try await client.persist().value; XCTFail("Expected earlier-operation failure") } catch {}
        try await client.persist().value
        client.close()
        try await client.completion.value
    }

    func testNativeLegacyMigrationRejectsBooleansAndFractionalNumbers() throws {
        let name = "databuckets-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(123, forKey: "com.databuckets.user_pseudo_id")
        defaults.set(true, forKey: "com.databuckets.session_number")
        defaults.set(1.5, forKey: "com.databuckets.first_seen_ms")
        defaults.set(Int64(1_700_000_000_000), forKey: "com.databuckets.rt2_anchor_ms")
        let state = LegacyState.read(defaults: defaults)
        XCTAssertNil(state.userID)
        XCTAssertEqual(state.sessionNumber, 0)
        XCTAssertEqual(state.firstOpen, 1_700_000_000_000)
    }

    func testInitiallySuspendedClientPersistsWithoutStartingNetwork() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let transport = FakeTransport()
        let client = try EventClient(options: options, transport: transport, metadata: [:],
                                     installationTime: { -1 }, legacy: { LegacyState() },
                                     initiallySuspended: true, automaticTimer: false)
        try await client.ready.value
        try await client.track("background-callback").value
        try await client.flush().value
        XCTAssertTrue(transport.bodies.isEmpty)
        XCTAssertTrue(transport.suspended)
        client.close()
        try await client.completion.value
        let recovered = try DiskQueue(options: options)
        XCTAssertEqual(recovered.count, 2)
        recovered.close()
    }
}
