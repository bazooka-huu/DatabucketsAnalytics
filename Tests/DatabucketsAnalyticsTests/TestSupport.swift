import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withValue<Result>(_ body: (inout Value) -> Result) -> Result { lock.withLock { body(&value) } }
}

func testOptions() -> EventOptions {
    var options = EventOptions(endpoint: URL(string: "https://events.example.com/push")!, apiKey: "test-key")
    options.storageDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("databuckets-tests-" + UUID().uuidString)
    return options
}

func events(_ body: Data) throws -> [[String: JSONValue]] {
    try body.split(separator: 10).map { try JSONFields.decode(Data($0)) }
}

final class FakeTransport: EventTransport {
    private let onSend: ((Data) -> Void)?
    init(onSend: ((Data) -> Void)? = nil) { self.onSend = onSend }
    private let lock = NSLock()
    private var savedBodies: [Data] = []
    private var callback: ((TransportOutcome) -> Void)?
    private var paused = false
    private var failing = false
    var bodies: [Data] { lock.withLock { savedBodies } }
    var completion: ((TransportOutcome) -> Void)? { lock.withLock { callback } }
    var suspended: Bool { lock.withLock { paused } }
    var failBeforeSend: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    func send(_ body: Data, completion: @escaping (TransportOutcome) -> Void) throws {
        try lock.withLock {
            if paused || failing { throw SDKError.closed }
            XCTAssertNil(callback, "Only one upload may be active")
            savedBodies.append(body)
            callback = completion
        }
        onSend?(body)
    }
    func finish(_ outcome: TransportOutcome) {
        let completed = lock.withLock { let result = callback; callback = nil; return result }
        completed?(outcome)
    }
    func setSuspended(_ suspended: Bool) { lock.withLock { paused = suspended } }
    func close() { lock.withLock { callback = nil; paused = true } }
}

final class ProcessorFixture {
    var options: EventOptions
    var now = EventTime(utc: 1_790_000_000_000, monotonic: 100)
    let transport = FakeTransport()
    var processor: EventProcessor!
    var store: DiskQueue!
    var snapshot = ClientSnapshot()

    init(options: EventOptions = testOptions(), installed: Int64 = -1, legacy: LegacyState = LegacyState(),
         io: FileIO = FileIO(), metadata: [String: JSONValue] = ["device.time_zone_offset_seconds": 0],
         prepare: ((DiskQueue) throws -> Void)? = nil) throws {
        self.options = options
        store = try DiskQueue(options: options, io: io)
        try prepare?(store)
        processor = try EventProcessor(options: options, store: store, transport: transport, initialTime: now,
                                       installationTime: installed, metadata: metadata,
                                       legacy: legacy, suspended: false, clock: { [unowned self] in self.now },
                                       deliver: { $0() }, publish: { [unowned self] in self.snapshot = $0 })
    }
    func advance(_ seconds: Double) { now.utc += Int64(seconds * 1000); now.monotonic += seconds }
    func drain() {
        processor.flush()
        var attempts = 0
        while transport.completion != nil && attempts < 100 {
            attempts += 1
            transport.finish(TransportOutcome(disposition: .retire, status: 200))
        }
        XCTAssertLessThan(attempts, 100)
    }
    func recorded() throws -> [[String: JSONValue]] { try transport.bodies.flatMap(events) }
    deinit { transport.close(); store.close(); try? FileManager.default.removeItem(at: options.resolvedDirectory) }
}
