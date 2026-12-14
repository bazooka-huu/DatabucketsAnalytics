import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class PropertyAndBarrierRegressionTests: XCTestCase {
    func testCustomCountrySurvivesStartupAndRestartIncludingExplicitNull() throws {
        for supplied: JSONValue in ["custom-country", .null] {
            var options = testOptions()
            options.initialUserProperties = ["country": supplied]
            let first = try ProcessorFixture(options: options, prepare: { store in
                try store.writeMetadata(["country": "older-country"], name: "user-properties.json")
                try store.atomicWrite(Data("IE".utf8), name: "country-code.txt")
            })
            first.drain()
            XCTAssertEqual(try first.recorded().first?["country"], supplied)
            XCTAssertEqual(first.snapshot.country, "IE")
            try first.processor.close()

            options.initialUserProperties = [:]
            let reopened = try ProcessorFixture(options: options)
            try reopened.processor.track(name: "after-restart", fields: ["country": "event-country"],
                time: reopened.now, persistImmediately: false)
            reopened.drain()
            let row = try XCTUnwrap(reopened.recorded().first { $0["event_name"] == "after-restart" })
            XCTAssertEqual(row["country"], supplied)
            XCTAssertEqual(row["geo.country"], "IE")
            let saved = try JSONFields.decode(XCTUnwrap(reopened.store.readMetadata("user-properties.json", limit: options.maxUserPropertiesBytes)))
            XCTAssertEqual(saved["country"], supplied)
        }
    }

    @MainActor
    func testFailedPersistenceCannotConsumeEarlierUnreportedOperationError() async throws {
        for finishWithClose in [false, true] {
            var options = testOptions()
            options.maxUserPropertiesBytes = 512
            options.flushInterval = 86400
            defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
            let client = try EventClient(options: options, transport: FakeTransport(), metadata: [:],
                installationTime: { -1 }, legacy: { LegacyState() }, automaticTimer: false)
            defer { client.close() }
            try await client.ready.value
            var earlier: SDKError?
            do {
                try await client.setUserProperties(["large": .string(String(repeating: "x", count: 480))]).value
                XCTFail("Expected merged-property size failure")
            } catch { earlier = error as? SDKError }
            let expected = try XCTUnwrap(earlier)
            try await client.track("must-still-persist").value

            let blocker = options.resolvedDirectory.appendingPathComponent("pending-00000000000000000002.ndjson")
            try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
            do { try await client.persist().value; XCTFail("Expected disk failure") }
            catch {
                guard case .storage = error as? SDKError else { return XCTFail("Expected storage error, got \(error)") }
            }
            try FileManager.default.removeItem(at: blocker)

            if finishWithClose {
                client.close()
                do { try await client.completion.value; XCTFail("Shutdown must report the earlier error") }
                catch { XCTAssertEqual(error as? SDKError, expected) }
            } else {
                do { try await client.persist().value; XCTFail("The next barrier must report the earlier error") }
                catch { XCTAssertEqual(error as? SDKError, expected) }
                try await client.persist().value
                client.close()
                try await client.completion.value
            }
            let recovered = try DiskQueue(options: options)
            defer { recovered.close() }
            var rows: [[String: JSONValue]] = []
            while let id = recovered.newestID {
                rows += try events(recovered.read(id).body)
                try recovered.retire(id)
            }
            XCTAssertEqual(rows.filter { $0["event_name"] == "must-still-persist" }.count, 1)
        }
    }
}
