import Foundation
import XCTest
@testable import DatabucketsAnalytics
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class RetryLivenessTests: XCTestCase {
    func testProlongedOutageCapsBackoffAndDrainsUnchangedBatchesAfterRecovery() throws {
        for status in [0, 503] {
            let f = try ProcessorFixture()
            f.drain()
            try f.processor.track(name: "survives-outage", fields: ["value": 42], time: f.now, persistImmediately: false)
            f.processor.flush()
            let original = try XCTUnwrap(f.transport.bodies.last)
            let firstAttempt = f.transport.bodies.count - 1
            var delay = f.options.initialRetryDelay
            for _ in 0..<80 {
                XCTAssertNotNil(f.transport.completion)
                let attempts = f.transport.bodies.count
                f.transport.finish(TransportOutcome(disposition: .retry, status: status, error: "offline"))
                f.advance(delay - 0.001)
                f.processor.flush()
                XCTAssertEqual(f.transport.bodies.count, attempts, "Flush must respect the retry deadline")
                f.advance(0.002)
                f.processor.tick()
                XCTAssertEqual(f.transport.bodies.count, attempts + 1, "Retry must progress after its deadline")
                XCTAssertLessThanOrEqual(f.store.count, 2, "Retries and idle expiry cannot grow the queue indefinitely")
                XCTAssertLessThanOrEqual(f.store.byteCount, f.options.maxDiskBytes)
                delay = min(f.options.maxRetryDelay, delay * 2)
            }
            // The session expires during this outage. Its end event may be selected ahead
            // of the older event, but both must keep their original bytes through retries.
            XCTAssertFalse(f.processor.session.active)
            let attempted = Array(f.transport.bodies.dropFirst(firstAttempt))
            XCTAssertGreaterThan(attempted.filter { $0 == original }.count, 1)
            XCTAssertEqual(Set(attempted).count, 2)
            f.drain()
            XCTAssertEqual(f.store.count, 0)
            XCTAssertNil(f.transport.completion)
            try f.processor.track(name: "after-recovery", fields: [:], time: f.now, persistImmediately: false)
            f.drain()
            XCTAssertEqual(try f.recorded().filter { $0["event_name"] == "after-recovery" }.count, 1)
            XCTAssertEqual(f.processor.session.number, 2)
        }
    }

    func testSuspendedMemoryRetryHonorsPersistenceBackoffAndResumesAfterRecovery() throws {
        let native = FileIO()
        var io = native
        var failOriginal = false, failedWrites = 0
        io.rename = { from, to in
            if failOriginal && to.hasSuffix("pending-00000000000000000002.ndjson") {
                failedWrites += 1; errno = ENOSPC; return -1
            }
            return native.rename(from, to)
        }
        let f = try ProcessorFixture(io: io)
        f.drain()
        try f.processor.track(name: "pause-during-retry", fields: [:], time: f.now, persistImmediately: false)
        f.processor.flush()
        let original = try XCTUnwrap(f.transport.bodies.last)
        let attempts = f.transport.bodies.count
        failOriginal = true
        f.transport.finish(TransportOutcome(disposition: .retry, status: 503))
        XCTAssertThrowsError(try f.processor.setSuspended(true, time: f.now, metadata: nil))
        f.advance(2); f.processor.tick()
        let failures = failedWrites
        f.advance(0.1); f.processor.tick()
        XCTAssertEqual(failedWrites, failures, "Suspended ticks must respect storage backoff")
        XCTAssertEqual(f.transport.bodies.count, attempts)
        failOriginal = false
        f.advance(4); f.processor.tick()
        XCTAssertEqual(f.transport.bodies.count, attempts)
        XCTAssertEqual(try f.store.read(2).body, original)
        try f.processor.setSuspended(false, time: f.now, metadata: nil)
        f.advance(60); f.drain()
        XCTAssertEqual(f.transport.bodies.filter { $0 == original }.count, 2)
        XCTAssertEqual(f.store.count, 0)
    }

    func testSendingFileTransitionFailureCannotBypassDurableRestore() throws {
        let f = try ProcessorFixture()
        let batch = try f.store.read(XCTUnwrap(f.store.newestID))
        f.processor.flush()
        let attempts = f.transport.bodies.count
        let blocker = f.store.path(String(format: "pending-%020llu.ndjson", batch.id))
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        f.transport.finish(TransportOutcome(disposition: .retry, status: 503))
        for _ in 0..<4 { f.advance(60); f.processor.tick() }
        XCTAssertEqual(f.transport.bodies.count, attempts)
        XCTAssertTrue(f.store.isSending(batch.id))
        try FileManager.default.removeItem(at: blocker)
        f.advance(60); f.processor.tick()
        XCTAssertFalse(f.store.isSending(batch.id))
        f.advance(60); f.drain()
        XCTAssertEqual(f.transport.bodies.filter { $0 == batch.body }.count, 2)
        XCTAssertEqual(f.store.count, 0)
    }

    func testClosePersistsConfirmedMemoryRetryWhenStorageRecovers() throws {
        let native = FileIO()
        var io = native
        var failWrites = false
        io.rename = { from, to in
            if failWrites { errno = ENOSPC; return -1 }
            return native.rename(from, to)
        }
        let f = try ProcessorFixture(io: io)
        f.drain()
        try f.processor.track(name: "retry-at-close", fields: [:], time: f.now, persistImmediately: false)
        f.processor.flush()
        let original = try XCTUnwrap(f.transport.bodies.last)
        failWrites = true
        f.transport.finish(TransportOutcome(disposition: .retry, status: 503))
        failWrites = false
        try f.processor.close()
        let reopened = try DiskQueue(options: f.options)
        defer { reopened.close() }
        XCTAssertEqual(try reopened.read(2).body, original)
        XCTAssertFalse(reopened.isSending(2))
    }

    func testMemoryRetryDrainsWhenNewerBatchOccupiesOnlyDiskSlot() throws {
        for bytesLimited in [false, true] { try checkFullQuota(bytesLimited: bytesLimited) }
    }

    private func checkFullQuota(bytesLimited: Bool) throws {
        var options = testOptions()
        if bytesLimited { options.maxBatchBytes = 800; options.maxDiskBytes = 800 }
        else { options.maxDiskFiles = 1 }
        let f = try ProcessorFixture(options: options)
        f.drain()
        try f.processor.track(name: "older-memory", fields: ["value": 1], time: f.now, persistImmediately: false)
        f.processor.flush()
        let original = try XCTUnwrap(f.transport.bodies.last)
        try f.processor.track(name: "newer-disk", fields: ["value": 2], time: f.now, persistImmediately: true)
        let newer = try f.store.read(XCTUnwrap(f.store.newestID))
        let attempts = f.transport.bodies.count
        f.transport.finish(TransportOutcome(disposition: .retry, status: 503))
        XCTAssertNotNil(f.snapshot.lastError)
        XCTAssertEqual(try f.store.read(newer.id), newer)
        f.advance(1); f.processor.tick()
        XCTAssertEqual(f.transport.bodies.count, attempts, "Retry must respect backoff")
        f.advance(1); f.processor.tick()
        XCTAssertEqual(f.transport.bodies.count, attempts + 1, "A full disk must not strand a confirmed memory retry")
        XCTAssertEqual(f.transport.bodies.last, original)
        f.transport.finish(TransportOutcome(disposition: .retire, status: 200))
        XCTAssertEqual(f.transport.bodies.last, newer.body)
        f.transport.finish(TransportOutcome(disposition: .retire, status: 200))
        XCTAssertEqual(f.store.count, 0)
        XCTAssertNil(f.transport.completion)
    }

    func testMemoryRetryContinuesThroughStorageFailureAndPreservesExactBytes() throws {
        let native = FileIO()
        var io = native
        var failWrites = false
        io.rename = { from, to in
            if failWrites { errno = ENOSPC; return -1 }
            return native.rename(from, to)
        }
        let f = try ProcessorFixture(io: io)
        f.drain()
        try f.processor.track(name: "retry-with-full-volume", fields: [:], time: f.now, persistImmediately: false)
        f.processor.flush()
        let original = try XCTUnwrap(f.transport.bodies.last)
        failWrites = true
        for delay in [2.0, 4.0, 8.0] {
            let attempts = f.transport.bodies.count
            f.transport.finish(TransportOutcome(disposition: .retry, status: 503))
            XCTAssertThrowsError(try f.processor.persist())
            f.advance(delay - 0.001); f.processor.tick()
            XCTAssertEqual(f.transport.bodies.count, attempts)
            f.advance(0.002); f.processor.tick()
            XCTAssertEqual(f.transport.bodies.count, attempts + 1)
            XCTAssertEqual(f.transport.bodies.last, original)
        }
        f.transport.finish(TransportOutcome(disposition: .retire, status: 200))
        failWrites = false
        f.advance(60); f.processor.tick()
        XCTAssertNil(f.transport.completion)
        XCTAssertEqual(f.store.count, 0)
    }

    func testInterruptedEmptyBatchesDoNotPreventRecoveryAtFileQuota() throws {
        var options = testOptions(); options.maxDiskFiles = 1
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let store = try DiskQueue(options: options)
        try store.save(Batch(id: 1, body: Data("{\"accepted\":true}\n".utf8)))
        try Data().write(to: store.path("pending-00000000000000000002.ndjson"))
        try Data("{\"incomplete\":".utf8).write(to: store.path("pending-00000000000000000003.ndjson"))
        store.close()
        let recovered = try DiskQueue(options: options)
        defer { recovered.close() }
        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(try recovered.read(1).body, Data("{\"accepted\":true}\n".utf8))
        XCTAssertFalse(recovered.exists("pending-00000000000000000002.ndjson"))
        XCTAssertFalse(recovered.exists("pending-00000000000000000003.ndjson"))
        XCTAssertEqual(try recovered.reserveID(), 4)
    }
}
