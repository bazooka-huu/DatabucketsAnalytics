import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import DatabucketsAnalytics

final class DiskRecoveryTests: XCTestCase {
    func testOSLeaseConflictFailsAndCanBeRetriedAfterUnlock() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        try FileManager.default.createDirectory(at: options.resolvedDirectory, withIntermediateDirectories: true)
        let fd = open(options.resolvedDirectory.appendingPathComponent("queue.lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try DiskQueue(options: options))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        let store = try DiskQueue(options: options)
        store.close()
    }

    func testEnumerationFailureReleasesLeaseAndPreservesStorage() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        XCTAssertThrowsError(try DiskQueue(options: options, enumerate: { _, _ in nil }))
        let store = try DiskQueue(options: options)
        store.close()
    }

    func testAccountingAcrossClaimRestoreRetireQuotaAndRecovery() throws {
        var options = testOptions(); options.maxDiskBytes = 16; options.maxDiskFiles = 3
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let q = try DiskQueue(options: options)
        for id in UInt64(1)...3 { try q.save(Batch(id: id, body: Data("{}\n".utf8))) }
        q.protectedIDs = [1]
        try q.save(Batch(id: 4, body: Data("{\"a\":0}\n".utf8)))
        XCTAssertEqual(q.byteCount, 14)
        XCTAssertThrowsError(try q.read(2))
        let last = try q.read(4)
        try q.claim(last); XCTAssertEqual(q.byteCount, 14); XCTAssertEqual(q.newestID, 3)
        try q.restore(last); XCTAssertEqual(q.byteCount, 14)
        try q.save(last); XCTAssertEqual(q.byteCount, 14)
        XCTAssertThrowsError(try q.save(Batch(id: 4, body: Data("{}\n".utf8))))
        q.close()
        let reopened = try DiskQueue(options: options)
        XCTAssertEqual(reopened.byteCount, 14)
        try reopened.retire(4); try reopened.retire(4)
        XCTAssertEqual(reopened.byteCount, 6)
        reopened.close()
    }

    func testFirstOpenRetryAndRetirementAccounting() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let q = try DiskQueue(options: options)
        let body = Data("{\"event_name\":\"first_open\",\"_ts\":123,\"first_open_timestamp\":123}\n".utf8)
        try q.createFirstOpen(timestamp: 123, payload: body)
        try q.createFirstOpen(timestamp: 456, payload: nil)
        q.close()
        let recovered = try DiskQueue(options: options)
        XCTAssertEqual(recovered.byteCount, body.count)
        let batch = try recovered.read(0)
        try recovered.claim(batch); try recovered.restore(batch)
        XCTAssertEqual(try recovered.read(0).body, body)
        try recovered.retire(0)
        XCTAssertEqual(recovered.byteCount, 0)
        XCTAssertEqual(recovered.count, 0)
        XCTAssertEqual(recovered.firstOpen?.timestamp, 123)
        recovered.close()
    }

    func testRecoveryRemovesEmptyPartialFileAndPreservesUnknownHistory() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let q = try DiskQueue(options: options)
        try Data("partial".utf8).write(to: q.path("pending-00000000000000000001.ndjson"))
        try Data("unknown".utf8).write(to: q.path("legacy.ndjson"))
        q.close()
        let recovered = try DiskQueue(options: options)
        XCTAssertEqual(recovered.byteCount, 0)
        XCTAssertNil(recovered.newestID)
        XCTAssertTrue(recovered.exists("legacy.ndjson"))
        recovered.close()
    }

    func testInvalidDiskRecordsFailWithoutDeletingCommittedData() throws {
        for (name, content) in [
            ("format.json", "{\"version\":99}"), ("pending-bad.ndjson", "{}\n"),
            ("first-open.json", "{\"timestamp\":0,\"state\":\"retired\"}"),
            ("first-open.json", "{\"timestamp\":1,\"state\":\"pending\"}"),
            ("first-open.json", "{\"timestamp\":1,\"state\":\"pending\",\"payload\":\"{}\\n\"}"),
            ("pending-00000000000000000001.ndjson", "not json\n")
        ] {
            let options = testOptions()
            defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
            let q = try DiskQueue(options: options)
            try Data(content.utf8).write(to: q.path(name)); q.close()
            XCTAssertThrowsError(try DiskQueue(options: options))
            XCTAssertEqual(try Data(contentsOf: q.path(name)), Data(content.utf8))
        }
    }

    func testLimitsAndFailedTransitionsPreserveOwnershipAndData() throws {
        var options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let q = try DiskQueue(options: options)
        XCTAssertThrowsError(try q.reservePast(0))
        try q.reservePast(UInt64.max - 2)
        XCTAssertThrowsError(try q.reserveID())
        for name in ["pending-1-2.ndjson", "pending-00000000000000000000.ndjson", "pending-18446744073709551615.ndjson"] {
            XCTAssertThrowsError(try DiskQueue.parseID(name))
        }
        for body in [Data(), Data("{}".utf8), Data("{}\n{}\n".utf8)] { XCTAssertThrowsError(try DiskQueue.singleEvent(body)) }
        XCTAssertThrowsError(try q.save(Batch(id: 0, body: Data("{}\n".utf8))))
        let batch = Batch(id: 1, body: Data("{}\n".utf8))
        XCTAssertThrowsError(try q.claim(batch))
        try q.save(batch)
        try Data().write(to: q.path("sending-00000000000000000001.ndjson"))
        XCTAssertThrowsError(try q.claim(batch))
        try FileManager.default.removeItem(at: q.path("sending-00000000000000000001.ndjson"))
        try q.save(Batch(id: 2, body: batch.body))
        try q.atomicWrite(Data(repeating: 32, count: 129), name: "oversized")
        XCTAssertThrowsError(try q.readMetadata("oversized", limit: 128))
        q.close()
        options.maxDiskFiles = 1
        XCTAssertThrowsError(try DiskQueue(options: options))
    }

    func testFailedWriteCleansTemporaryFileAndReadDirectoryFails() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let q = try DiskQueue(options: options)
        defer { q.close() }
        try FileManager.default.createDirectory(at: q.path("blocker"), withIntermediateDirectories: false)
        XCTAssertThrowsError(try q.atomicWrite(Data("x".utf8), name: "blocker"))
        XCTAssertThrowsError(try q.readMetadata("blocker", limit: 128))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: q.directory.path).contains { $0.hasPrefix("writing-") })
    }
}
