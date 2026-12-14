#if targetEnvironment(simulator)
import UIKit
import XCTest
@testable import DatabucketsAnalytics

/// Opt-in only: scripts/integration-ios-live.sh supplies a temporary credential file.
final class LiveEndpointIntegrationTests: XCTestCase {
    private struct Configuration: Decodable {
        let endpoint: URL
        let apiKey: String
        let runID: String
        let reportPath: String
    }

    @MainActor
    func testLiveBatchAndPersistedRestartDelivery() async throws {
        guard let path = ProcessInfo.processInfo.environment["DATABUCKETS_LIVE_CONFIG"] else {
            throw XCTSkip("Live uploads require scripts/integration-ios-live.sh")
        }
        let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        var options = EventOptions(endpoint: config.endpoint, apiKey: config.apiKey)
        options.storageDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("databuckets-live-" + config.runID)
        options.initialUserProperties = ["integration_test": true, "integration_run_id": .string(config.runID),
                                         "test_environment": "ios_simulator", "test_plan": "live-integration"]
        options.maxBatchEvents = 3
        options.flushInterval = 60
        options.requestTimeout = 15
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }

        let firstTransport = ObservedLiveTransport(options: options)
        let client = try EventClient(options: options, transport: firstTransport, metadata: DeviceProperties.capture(),
                                     legacy: { LegacyState() })
        defer { client.close() }
        try await client.ready.value
        let identity = client.snapshot.userPseudoID
        let session = client.snapshot.sessionID
        let foregroundIDs = (1...3).map { "\(config.runID)-\($0)" }
        for (index, id) in foregroundIDs.enumerated() {
            try await client.track("ios_integration_foreground", fields: [
                "integration_event_id": .string(id), "sequence": .integer(Int64(index + 1)),
                "message": "Hello from iOS — tiếng Việt 🚀", "value": 12.5, "enabled": true,
                "nested": ["items": ["coin", "key"], "empty": nil]
            ]).value
        }
        try await client.flush().value
        try await waitForDelivery(foregroundIDs, client: client, transport: firstTransport, options: options)
        XCTAssertTrue(try firstTransport.records.contains { record in
            try events(record.body).filter { $0["event_name"] == "ios_integration_foreground" }.count == 3
        }, "The three foreground events should share one NDJSON batch")
        let country = client.snapshot.country
        XCTAssertTrue(URLSessionTransport.validCountry(country), "Expected a COUNTRY response from the live endpoint")

        let countBeforeSuspension = firstTransport.records.count
        try await client.setSuspended(true).value
        let persistedID = config.runID + "-4"
        try await client.track("ios_integration_persisted", fields: ["integration_event_id": .string(persistedID)]).value
        try await client.persist().value
        let persistedLine = try XCTUnwrap(queuedLines(options).first { line in
            try JSONFields.decode(Data(line.dropLast()))["integration_event_id"] == .string(persistedID)
        })
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(firstTransport.records.count, countBeforeSuspension, "Suspension must prevent native uploads")
        client.close()
        try await client.completion.value

        // Reopen the same real disk queue with a new client and native URLSession.
        options.initialUserProperties = [:]
        let secondTransport = ObservedLiveTransport(options: options)
        let restarted = try EventClient(options: options, transport: secondTransport, metadata: DeviceProperties.capture(),
                                        legacy: { LegacyState() }, initiallySuspended: true)
        defer { restarted.close() }
        try await restarted.ready.value
        XCTAssertEqual(restarted.snapshot.userPseudoID, identity)
        XCTAssertEqual(restarted.snapshot.sessionID, session)
        XCTAssertEqual(restarted.snapshot.country, country)
        try await restarted.setSuspended(false).value
        let restartedID = config.runID + "-5"
        try await restarted.track("ios_integration_after_restart", fields: ["integration_event_id": .string(restartedID)]).value
        try await restarted.flush().value
        try await waitForDelivery([persistedID, restartedID], client: restarted, transport: secondTransport, options: options)
        XCTAssertTrue(secondTransport.records.contains { $0.body.range(of: persistedLine) != nil },
                      "Restart delivery must preserve the original event bytes")

        let records = firstTransport.records + secondTransport.records
        let sent = try records.flatMap { try events($0.body) }
        for id in foregroundIDs + [persistedID, restartedID] {
            XCTAssertEqual(sent.filter { $0["integration_event_id"] == .string(id) }.count, 1)
        }
        for event in sent where event["event_name"] == "ios_integration_foreground" {
            XCTAssertEqual(event["message"], "Hello from iOS — tiếng Việt 🚀")
            XCTAssertEqual(event["value"], 12.5)
            XCTAssertEqual(event["enabled"], true)
            XCTAssertEqual(event["nested"], ["items": ["coin", "key"], "empty": nil])
        }
        for event in sent {
            XCTAssertEqual(event["integration_run_id"], .string(config.runID))
            XCTAssertEqual(event["device.operating_system"], "iOS")
            XCTAssertEqual(event["test_plan"], "live-integration")
            XCTAssertEqual(event["user_pseudo_id"], identity.map(JSONValue.string))
        }
        XCTAssertNil(client.lastError)
        XCTAssertNil(restarted.lastError)
        restarted.close()
        try await restarted.completion.value

        let report: [String: Any] = [
            "run_id": config.runID, "endpoint": config.endpoint.absoluteString,
            "recorded_at": ISO8601DateFormatter().string(from: Date()),
            "device": ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? UIDevice.current.model,
            "os_version": UIDevice.current.systemVersion, "country": country,
            "custom_event_ids": foregroundIDs + [persistedID, restartedID],
            "custom_events": 5, "total_events": sent.count, "requests": records.count,
            "http_statuses": records.map { $0.outcome.status },
            "checks": ["foreground_batch_of_three", "unicode_and_typed_fields", "suspended_persistence",
                       "client_restart_exact_bytes", "identity_session_country_recovery", "queue_drained"],
            // hasSucceeded remains false until XCTest stops the currently running test.
            // The runner additionally requires xcodebuild's final success status.
            "passed": testRun?.totalFailureCount == 0,
            "batches": try records.map { record -> [String: Any] in
                ["http_status": record.outcome.status, "country": record.outcome.country ?? "",
                 "events": try record.body.split(separator: 10).map { try JSONSerialization.jsonObject(with: Data($0)) }]
            }
        ]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: config.reportPath), options: .atomic)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "live-integration-report"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("LIVE INTEGRATION: run=\(config.runID) custom_events=5 total_events=\(sent.count) requests=\(records.count) statuses=\(records.map { $0.outcome.status }) country=\(country)")
    }

    @MainActor
    private func waitForDelivery(_ ids: [String], client: EventClient, transport: ObservedLiveTransport,
                                 options: EventOptions) async throws {
        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline {
            let records = transport.records
            for record in records {
                guard (200..<300).contains(record.outcome.status), record.outcome.error == nil else {
                    throw SDKError.storage("Live upload failed with HTTP \(record.outcome.status)")
                }
            }
            let delivered = Set(try records.flatMap { try events($0.body) }.compactMap { $0["integration_event_id"]?.string })
            if Set(ids).isSubset(of: delivered), !transport.inFlight {
                // This worker barrier also waits for the HTTP callback's queue retirement.
                try await client.persist().value
                if try queuedLines(options).isEmpty { return }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw SDKError.storage("Timed out waiting for live HTTP acknowledgements and queue retirement")
    }

    private func queuedLines(_ options: EventOptions) throws -> [Data] {
        try FileManager.default.contentsOfDirectory(at: options.resolvedDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "ndjson" }
            .flatMap { try Data(contentsOf: $0).split(separator: 10).map { Data($0) + Data([10]) } }
    }
}

/// Observes completed uploads while forwarding every byte to the SDK's production transport.
private final class ObservedLiveTransport: EventTransport, @unchecked Sendable {
    struct Record { let body: Data; let outcome: TransportOutcome }
    private let native: URLSessionTransport
    private let lock = NSLock()
    private var saved: [Record] = []
    private var active = false
    var records: [Record] { lock.withLock { saved } }
    var inFlight: Bool { lock.withLock { active } }
    init(options: EventOptions) { native = URLSessionTransport(options: options) }
    func send(_ body: Data, completion: @escaping (TransportOutcome) -> Void) throws {
        lock.withLock { active = true }
        do {
            try native.send(body) { [self] outcome in
                lock.withLock { saved.append(Record(body: body, outcome: outcome)); active = false }
                completion(outcome)
            }
        } catch {
            lock.withLock { active = false }
            throw error
        }
    }
    func setSuspended(_ value: Bool) { native.setSuspended(value) }
    func close() { native.close() }
}
#endif
