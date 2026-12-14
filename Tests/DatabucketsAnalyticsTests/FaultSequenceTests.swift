import Foundation
import XCTest
@testable import DatabucketsAnalytics
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class FaultSequenceTests: XCTestCase {
    func testAcceptedEventsSurviveDeterministicFaultSequencesWithoutAcknowledgedReplay() throws {
        for seed in 1...5 { try runSequence(seed: UInt64(seed)) }
    }

    func testSessionExpiryDuringFaultSequencesPreservesAcceptedEventsAndValidCheckpoints() throws {
        for seed in 1...5 { try runSequence(seed: UInt64(seed), crossesSessionTimeout: true) }
    }

    private func runSequence(seed: UInt64, crossesSessionTimeout: Bool = false) throws {
        let native = FileIO()
        var io = native
        var failWrites = false, failReads = false
        io.rename = { from, to in
            if failWrites { errno = EIO; return -1 }
            return native.rename(from, to)
        }
        io.read = { fd, data, size in
            if failReads { errno = EIO; return -1 }
            return native.read(fd, data, size)
        }
        var options = testOptions(); options.maxBatchEvents = 3
        let f = try ProcessorFixture(options: options, io: io)
        var random = seed
        var accepted: [Int64: JSONValue] = [:]
        var acknowledged = Set<Int64>()
        var firstAttempt: [Int64: Data] = [:]
        var checkedAttempts = 0
        var suspended = false
        func checkNewAttempts() throws {
            let bodies = f.transport.bodies
            for body in bodies.dropFirst(checkedAttempts) {
                for row in try events(body) where row["event_name"] == "probe" {
                    let id = try XCTUnwrap(row["probe_id"]?.integer)
                    XCTAssertNotNil(accepted[id], "Unaccepted event sent, seed \(seed)")
                    XCTAssertFalse(acknowledged.contains(id), "Acknowledged event replayed, seed \(seed)")
                    XCTAssertEqual(row["plan"] ?? .null, accepted[id], "Property snapshot changed during retry")
                    if let original = firstAttempt[id] { XCTAssertEqual(body, original, "Retry changed exact bytes") }
                    else { firstAttempt[id] = body }
                }
            }
            checkedAttempts = bodies.count
        }
        func finish(retry: Bool) throws {
            guard f.transport.completion != nil else { return }
            try checkNewAttempts()
            if !retry {
                for row in try events(XCTUnwrap(f.transport.bodies.last)) where row["event_name"] == "probe" {
                    XCTAssertTrue(acknowledged.insert(try XCTUnwrap(row["probe_id"]?.integer)).inserted)
                }
            }
            f.transport.finish(TransportOutcome(disposition: retry ? .retry : .retire, status: retry ? 503 : 200))
        }
        for step in 0..<200 {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            // Exercise session outbox writes amid failed batch writes, retries, and lifecycle
            // transitions; short sequences alone never reach a session boundary.
            f.advance(crossesSessionTimeout && step.isMultiple(of: 11) ? 1801 : 0.25)
            switch (random >> 32) % 10 {
            case 0...3:
                let id = Int64(step)
                let plan = f.processor.properties["plan"] ?? .null
                do {
                    try f.processor.track(name: "probe", fields: ["probe_id": .integer(id)], time: f.now, persistImmediately: random & 1 == 0)
                    accepted[id] = plan
                } catch { XCTAssertTrue(failWrites || failReads, "Unexpected rejection: \(error)") }
            case 4:
                do { try f.processor.setProperties(["plan": .integer(Int64(step))]) }
                catch { XCTAssertTrue(failWrites) }
            case 5: try finish(retry: random & 1 == 0)
            case 6: failWrites = random & 1 == 0; failReads = random & 2 == 0
            case 7:
                failWrites = false; failReads = false
                suspended.toggle()
                try f.processor.setSuspended(suspended, time: f.now, metadata: nil)
            case 8:
                do { try f.processor.persist() } catch { XCTAssertTrue(failWrites || failReads) }
            default: f.processor.flush()
            }
            try checkNewAttempts()
            f.processor.tick()
            try checkNewAttempts()
            try f.processor.session.validate()
        }
        failWrites = false; failReads = false
        if suspended { try f.processor.setSuspended(false, time: f.now, metadata: nil) }
        try f.processor.persist()
        for _ in 0..<1000 {
            f.advance(61); f.processor.flush()
            try checkNewAttempts()
            if f.transport.completion == nil && f.store.count == 0 { break }
            try finish(retry: false)
        }
        XCTAssertEqual(acknowledged, Set(accepted.keys), "Accepted event lost, seed \(seed)")
        XCTAssertEqual(f.store.count, 0)
        XCTAssertNil(f.transport.completion)
        let checkpoint = try XCTUnwrap(f.store.readMetadata("session.json", limit: JSONFields.maximumBytes * 6 + 4096))
        try JSONDecoder().decode(SessionState.self, from: checkpoint).validate()
    }
}
