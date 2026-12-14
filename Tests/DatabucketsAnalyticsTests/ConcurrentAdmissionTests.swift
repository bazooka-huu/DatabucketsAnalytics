import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class ConcurrentAdmissionTests: XCTestCase {
    @MainActor
    func testQueuedResumesCannotReopenGateAfterNewerSuspensionDuringSlowStartup() async throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let release = DispatchSemaphore(value: 0)
        let transport = FakeTransport()
        let client = try EventClient(options: options, transport: transport, metadata: [:], installationTime: {
            _ = release.wait(timeout: .now() + 5)
            return -1
        }, legacy: { LegacyState() }, initiallySuspended: true, automaticTimer: false)
        defer { release.signal(); client.close() }
        var operations: [SDKOperation] = []
        for suspended in [false, true, false, true] {
            operations.append(try client.setSuspended(suspended))
        }
        operations.append(try client.track("queued-during-startup"))
        operations.append(try client.flush())
        let done = expectation(description: "slow startup and queued lifecycle commands drain")
        done.expectedFulfillmentCount = operations.count
        for operation in operations {
            operation.observe(on: .global()) { result in
                if case .failure(let error) = result { XCTFail("Unexpected lifecycle failure: \(error)") }
                done.fulfill()
            }
        }
        release.signal()
        await fulfillment(of: [done], timeout: 5)
        XCTAssertTrue(transport.suspended)
        XCTAssertTrue(transport.bodies.isEmpty, "An older queued resume must not start an upload after suspension")
        try await client.setSuspended(false).value
        // Failed starts while the gate was closed may have established delivery backoff.
        // Explicit resume opens the gate without bypassing that backoff.
        XCTAssertFalse(transport.suspended)
        client.close()
        try await client.completion.value
        let reopened = try DiskQueue(options: options)
        defer { reopened.close() }
        var rows = try transport.bodies.flatMap(events)
        while let id = reopened.newestID {
            rows += try events(reopened.read(id).body)
            try reopened.retire(id)
        }
        XCTAssertEqual(rows.filter { $0["event_name"] == "queued-during-startup" }.count, 1)
        XCTAssertEqual(rows.filter { $0["event_name"] == "app_focus_start" }.count, 3)
        XCTAssertEqual(rows.filter { $0["event_name"] == "app_focus_end" }.count, 3)
    }

    @MainActor
    func testRecordingRacesShutdownWithoutStrandingAdmittedOperations() async throws {
        for round in 0..<8 {
            var options = testOptions()
            options.maxPendingOperations = 8
            defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
            let release = DispatchSemaphore(value: 0)
            let transport = FakeTransport()
            let client = try EventClient(options: options, transport: transport, metadata: [:], installationTime: {
                if round.isMultiple(of: 2) { _ = release.wait(timeout: .now() + 5) }
                return -1
            }, legacy: { LegacyState() }, initiallySuspended: true, automaticTimer: false)
            defer { release.signal(); client.close() }
            if !round.isMultiple(of: 2) { try await client.ready.value }

            let admitted = LockedValue<[(Int64, SDKOperation)]>([])
            for id in Int64(-4)...(-1) {
                let operation = try client.track("shutdown-race", fields: ["id": .integer(id)])
                admitted.withValue { $0.append((id, operation)) }
            }
            // Half the rounds race shutdown while startup is blocked; half allow storage to drain.
            DispatchQueue.concurrentPerform(iterations: 128) { index in
                if [64, 96, 127].contains(index) { client.close(); return }
                do {
                    let operation = try client.track("shutdown-race", fields: ["id": .integer(Int64(index))])
                    admitted.withValue { $0.append((Int64(index), operation)) }
                } catch {
                    XCTAssertTrue(error as? SDKError == .closed || error as? SDKError == .queueFull, "\(error)")
                }
            }
            client.close()
            XCTAssertThrowsError(try client.track("after-close")) { XCTAssertEqual($0 as? SDKError, .closed) }

            let operations = admitted.withValue { $0 }
            let done = expectation(description: "round \(round): every admitted operation and shutdown completes once")
            done.expectedFulfillmentCount = operations.count + 1
            done.assertForOverFulfill = true
            for operation in operations.map(\.1) + [client.completion] {
                operation.observe(on: .global()) { result in
                    if case .failure(let error) = result { XCTFail("Unexpected admitted-work failure: \(error)") }
                    done.fulfill()
                }
            }
            release.signal()
            await fulfillment(of: [done], timeout: 5)
            guard client.completion.isCompleted, operations.allSatisfy({ $0.1.isCompleted }) else {
                XCTFail("Shutdown stranded an admitted operation in round \(round)")
                return
            }
            XCTAssertTrue(transport.bodies.isEmpty)

            let recovered = try DiskQueue(options: options)
            defer { recovered.close() }
            var persisted: [Int64] = []
            while let id = recovered.newestID {
                for row in try events(recovered.read(id).body) where row["event_name"] == "shutdown-race" {
                    persisted.append(try XCTUnwrap(row["id"]?.integer))
                }
                try recovered.retire(id)
            }
            XCTAssertEqual(persisted.sorted(), operations.map(\.0).sorted(), "Lost or duplicated event in round \(round)")
        }
    }
}
