import Foundation
import XCTest
@testable import DatabucketsAnalytics
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class LivenessTests: XCTestCase {
    func testStoredJSONDepthIsBoundedBeforeRecursiveDecodingAndPreservesFile() throws {
        for shape in ["array", "object"] {
            for depth in [31, 32, 500] {
                let opening = shape == "array" ? "[" : "{\"x\":"
                let closing = shape == "array" ? "]" : "}"
                let body = Data(("{\"nested\":" + String(repeating: opening, count: depth) + "0" + String(repeating: closing, count: depth) + "}\n").utf8)
                if depth == 31 {
                    let fields = try JSONFields.decode(body)
                    _ = try JSONFields.capture(fields, limit: 4096)
                } else {
                    XCTAssertThrowsError(try JSONFields.decode(body))
                    let options = testOptions()
                    defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
                    try FileManager.default.createDirectory(at: options.resolvedDirectory, withIntermediateDirectories: true)
                    let url = options.resolvedDirectory.appendingPathComponent("pending-00000000000000000001.ndjson")
                    try body.write(to: url)
                    XCTAssertThrowsError(try DiskQueue(options: options))
                    XCTAssertEqual(try Data(contentsOf: url), body)
                }
            }
        }
    }

    func testTimingLimitsRejectUnrepresentableAndBusyLoopIntervals() throws {
        let keys: [WritableKeyPath<EventOptions, TimeInterval>] = [
            \.flushInterval, \.initialRetryDelay, \.maxRetryDelay, \.requestTimeout
        ]
        for key in keys {
            for value in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude,
                          .leastNonzeroMagnitude, 0.001.nextDown, 86400.0.nextUp] {
                var options = testOptions()
                options[keyPath: key] = value
                XCTAssertThrowsError(try options.validated(), "Unsafe timing value: \(value)")
            }
        }
        for boundary in [0.001, 86400.0] {
            var options = testOptions()
            for key in keys { options[keyPath: key] = boundary }
            _ = try options.validated()
        }
    }

    func testRecoveryRejectsSpecialFilesAndLinksAndReleasesLease() throws {
        for name in ["queue.lock", "format.json", "pending-00000000000000000001.ndjson"] {
            for kind in ["fifo", "symlink", "directory"] {
                let options = testOptions()
                let directory = options.resolvedDirectory
                defer { try? FileManager.default.removeItem(at: directory) }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let target = directory.appendingPathComponent("untouched.json")
                let bytes = Data("{\"version\":1}\n".utf8)
                try bytes.write(to: target)
                let invalid = directory.appendingPathComponent(name)
                if kind == "fifo" { XCTAssertEqual(mkfifo(invalid.path, 0o600), 0) }
                else if kind == "symlink" { try FileManager.default.createSymbolicLink(at: invalid, withDestinationURL: target) }
                else { try FileManager.default.createDirectory(at: invalid, withIntermediateDirectories: false) }
                XCTAssertThrowsError(try DiskQueue(options: options))
                XCTAssertEqual(try Data(contentsOf: target), bytes)
                XCTAssertTrue(FileManager.default.fileExists(atPath: invalid.path))
                try FileManager.default.removeItem(at: invalid)
                let reopened = try DiskQueue(options: options)
                reopened.close()
            }
        }
    }

    func testCancelledWaitReturnsWithoutResolvingOperationOrDroppingObservers() async throws {
        let operation = SDKOperation()
        let cancelled = expectation(description: "cancelled waiters stop waiting")
        cancelled.expectedFulfillmentCount = 64
        let observed = expectation(description: "callback still receives underlying completion")
        operation.observe(on: .global()) { result in
            if case .success = result { XCTFail("Expected the underlying failure") }
            observed.fulfill()
        }
        let tasks = (0..<64).map { _ in
            Task {
                do { try await operation.value; XCTFail("Expected cancellation") }
                catch is CancellationError {}
                catch { XCTFail("Unexpected error: \(error)") }
                cancelled.fulfill()
            }
        }
        // Exercise cancellation of registered waiters as well as the race with registration.
        try await Task.sleep(nanoseconds: 20_000_000)
        for task in tasks { task.cancel() }
        await fulfillment(of: [cancelled], timeout: 3)
        XCTAssertFalse(operation.isCompleted)
        operation.resolve(.failure(SDKError.closed))
        await fulfillment(of: [observed], timeout: 3)
        do { try await operation.value; XCTFail("Expected stored operation failure") }
        catch { XCTAssertEqual(error as? SDKError, .closed) }
    }

    func testCancellationBeforeRegistrationReturnsImmediately() async {
        let operation = SDKOperation()
        let cancelled = expectation(description: "cancellation before continuation registration")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do { try await operation.value; XCTFail("Expected cancellation") }
            catch is CancellationError {}
            catch { XCTFail("Unexpected error: \(error)") }
            cancelled.fulfill()
        }
        await fulfillment(of: [cancelled], timeout: 3)
        XCTAssertFalse(operation.isCompleted)
        operation.resolve(.success(()))
        await task.value
    }

    func testCompletionCancellationAndDuplicateResolutionRaceIsExactlyOnce() async {
        let done = expectation(description: "racing continuations all resume once")
        done.expectedFulfillmentCount = 1000
        let operations = (0..<1000).map { _ in SDKOperation() }
        let tasks = operations.map { operation in
            Task {
                do { try await operation.value }
                catch is CancellationError {}
                catch { XCTAssertEqual(error as? SDKError, .closed) }
                done.fulfill()
            }
        }
        DispatchQueue.concurrentPerform(iterations: operations.count * 3) { index in
            let slot = index / 3
            switch index % 3 {
            case 0: tasks[slot].cancel()
            case 1: operations[slot].resolve(.success(()))
            default: operations[slot].resolve(.failure(SDKError.closed))
            }
        }
        await fulfillment(of: [done], timeout: 10)
        XCTAssertTrue(operations.allSatisfy(\.isCompleted))
    }

    func testCancellingStartupWaitDoesNotDiscardAcceptedEventsOrPreventShutdown() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let release = DispatchSemaphore(value: 0)
        let entered = expectation(description: "initialization is paused")
        let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:], installationTime: {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 10)
            return -1
        }, legacy: { LegacyState() }, initiallySuspended: true, automaticTimer: false)
        defer { release.signal(); client.close() }
        await fulfillment(of: [entered], timeout: 3)
        let event = try client.track("survives-wait-cancellation")
        let stopped = expectation(description: "startup waiter stopped")
        let waiter = Task {
            do { try await client.ready.value; XCTFail("Expected cancellation") }
            catch is CancellationError {}
            catch { XCTFail("Unexpected error: \(error)") }
            stopped.fulfill()
        }
        waiter.cancel()
        await fulfillment(of: [stopped], timeout: 3)
        XCTAssertFalse(client.ready.isCompleted)
        client.close()
        release.signal()
        try await event.value
        try await client.completion.value
        let recovered = try DiskQueue(options: options)
        defer { recovered.close() }
        let rows = try events(recovered.read(XCTUnwrap(recovered.newestID)).body)
        XCTAssertEqual(rows.last?["event_name"], "survives-wait-cancellation")
    }
}
