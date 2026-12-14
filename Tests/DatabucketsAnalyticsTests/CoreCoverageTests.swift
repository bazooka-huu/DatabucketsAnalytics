import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class CoreCoverageTests: XCTestCase {
    func testInstallationTimeUsesOnlyExistingDocumentsAndRejectsFutureDates() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(DeviceProperties.installationTime(now: 1, documents: nil), -1)
        XCTAssertEqual(DeviceProperties.installationTime(now: 1, documents: url), -1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let date = try XCTUnwrap(attrs[.creationDate] as? Date)
        let created = Int64(date.timeIntervalSince1970 * 1000)
        XCTAssertEqual(DeviceProperties.installationTime(now: 1, documents: url), -1)
        XCTAssertEqual(DeviceProperties.installationTime(now: created + 1000, documents: url), created + 1000)
        XCTAssertEqual(DeviceProperties.installationTime(now: created + 172_800_001, documents: url), created)
    }

    func testOrderedIndexMatchesSetAcrossRetriesProtectionAndCompaction() {
        var index = OrderedIDs(Array(0..<4096))
        var oracle = Set<UInt64>(0..<4096)
        for id in UInt64(0)..<3072 { index.remove(id); oracle.remove(id) }
        var random: UInt64 = 91234
        for step in 0..<10000 {
            random = random &* 6364136223846793005 &+ 1
            let id = random % 4096
            if step % 3 == 0 { index.remove(id); oracle.remove(id) }
            else { index.insert(id); oracle.insert(id) }
            let protected: Set<UInt64> = [id, oracle.max() ?? 0, oracle.min() ?? 0]
            XCTAssertEqual(index.newest(excluding: protected), oracle.filter { !protected.contains($0) }.max())
            XCTAssertEqual(index.oldest(before: id, excluding: protected), oracle.filter { $0 < id && !protected.contains($0) }.min())
        }
        for id in oracle { index.remove(id) }
        XCTAssertNil(index.newest(excluding: []))
        index.insert(1); index.insert(1)
        XCTAssertEqual(index.oldest(before: 2, excluding: []), 1)
        index.remove(1)
        XCTAssertNil(index.newest(excluding: []))
    }

    func testEveryJSONValueRoundTripsAndInvalidShapesFail() throws {
        let nested: JSONValue = ["duplicate": 1, "duplicate": 2, "object": ["key": true]]
        let fields: [String: JSONValue] = ["null": nil, "bool": false, "int": .integer(Int64.min), "float": 1.25,
                                         "string": "é\n\\\"", "array": [true, 2, "a"], "object": nested]
        XCTAssertEqual(try JSONFields.decode(JSONFields.capture(fields, limit: 4096)), fields)
        XCTAssertNil(JSONValue.bool(true).string)
        XCTAssertNil(JSONValue.string("1").integer)
        XCTAssertNil(JSONValue.null.array)
        XCTAssertThrowsError(try JSONFields.decode(Data("[]".utf8)))
        XCTAssertThrowsError(try JSONFields.capture(Dictionary(uniqueKeysWithValues: (0...1024).map { (String($0), .null) }), limit: 65536))
        XCTAssertThrowsError(try JSONFields.capture(["x": "\n\n\n"], limit: 8))
        XCTAssertThrowsError(try JSONFields.capture(["x": .string(String(repeating: "x", count: 20))], limit: 10))
    }

    func testOperationObserversResolveExactlyOnceOnChosenQueue() async throws {
        let operation = SDKOperation()
        XCTAssertFalse(operation.isCompleted)
        let queue = DispatchQueue(label: "test.observers")
        let key = DispatchSpecificKey<Bool>(); queue.setSpecific(key: key, value: true)
        let observed = expectation(description: "before and after observers"); observed.expectedFulfillmentCount = 2
        let callback: (Result<Void, Error>) -> Void = { result in
            XCTAssertEqual(DispatchQueue.getSpecific(key: key), true)
            if case .failure(let error) = result { XCTFail("Unexpected failure: \(error)") }
            observed.fulfill()
        }
        operation.observe(on: queue, callback)
        operation.resolve(.success(())); operation.resolve(.failure(SDKError.closed))
        operation.observe(on: queue, callback)
        try await operation.value
        await fulfillment(of: [observed], timeout: 2)
        XCTAssertTrue(operation.isCompleted)
    }

    func testOptionsDefaultPartitionAndErrorMessages() throws {
        var options = EventOptions(endpoint: URL(string: "https://a.example/push")!, apiKey: "key")
        let first = options.resolvedDirectory
        options.apiKey = "rotated"
        XCTAssertEqual(first, options.resolvedDirectory)
        options.endpoint = URL(string: "https://b.example/push")!
        XCTAssertNotEqual(first, options.resolvedDirectory)
        for error in [SDKError.notInitialized, .closed, .disabled, .queueFull, .invalidInput("bad"), .storage("disk")] {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
        for edit: (inout EventOptions) -> Void in [
            { $0.maxBatchEvents = 0 }, { $0.maxDiskFiles = 65537 }, { $0.maxBatchBytes = 2 },
            { $0.maxPendingBytes = 0 }, { $0.flushInterval = 0 }, { $0.requestTimeout = .infinity },
            { $0.initialRetryDelay = 61 }, { $0.storageDirectory = URL(string: "https://example.com")! }, { $0.apiKey = " " }
        ] {
            var invalid = testOptions(); edit(&invalid)
            XCTAssertThrowsError(try invalid.validated())
        }
    }

    func testSessionCacheRejectsInvalidOutboxAndCounter() throws {
        XCTAssertThrowsError(try SessionState().validate())
        var state = SessionState(id: "user:1", number: 1, lastActivity: 1, active: true)
        try state.validate()
        state.pendingID = 0; state.pendingEvent = "{}\n"
        XCTAssertThrowsError(try state.validate())
        state.pendingID = 1
        XCTAssertThrowsError(try state.validate())
        state.pendingEvent = nil
        XCTAssertThrowsError(try state.validate())
        state.pendingID = nil; state.lastActivity = Int64.max
        XCTAssertThrowsError(try state.validate())
    }

    func testWorkerByteLimitAndConcurrentFIFOShutdown() throws {
        var options = testOptions(); options.maxPendingBytes = 10
        let worker = SerialWorker(options: options)
        let release = DispatchSemaphore(value: 0)
        let done = expectation(description: "drained")
        try worker.submit(bytes: 10) { _ = release.wait(timeout: .now() + 5) }
        XCTAssertThrowsError(try worker.submit(bytes: 1) {})
        worker.close { done.fulfill() }
        worker.close { XCTFail("Shutdown twice") }
        release.signal()
        wait(for: [done], timeout: 3)
    }
}
