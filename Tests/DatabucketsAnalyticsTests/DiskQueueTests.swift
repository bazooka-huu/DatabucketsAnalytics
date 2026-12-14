import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class DiskQueueTests: XCTestCase {
    func testNewestFirstAndExclusiveOwnership() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let queue = try DiskQueue(options: options)
        XCTAssertThrowsError(try DiskQueue(options: options))
        let first = Batch(id: try queue.reserveID(), body: Data("{\"n\":1}\n".utf8))
        let second = Batch(id: try queue.reserveID(), body: Data("{\"n\":2}\n".utf8))
        try queue.save(first); try queue.save(second)
        XCTAssertEqual(queue.newestID, second.id)
        try queue.claim(second)
        XCTAssertEqual(queue.newestID, first.id)
        try queue.restore(second)
        XCTAssertEqual(try queue.read(second.id), second)
        queue.close()
        let reopened = try DiskQueue(options: options)
        XCTAssertEqual(reopened.count, 2)
    }

    func testCrashRecoveryDiscardsWritingAndSendingButPreservesPending() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let queue = try DiskQueue(options: options)
        let first = Batch(id: try queue.reserveID(), body: Data("{\"safe\":true}\n".utf8))
        let second = Batch(id: try queue.reserveID(), body: Data("{\"uncertain\":true}\n".utf8))
        try queue.save(first); try queue.save(second); try queue.claim(second)
        try Data("partial".utf8).write(to: queue.path("writing-interrupted"))
        queue.close()
        let recovered = try DiskQueue(options: options)
        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(try recovered.read(first.id), first)
        XCTAssertFalse(recovered.exists("writing-interrupted"))
        XCTAssertFalse(recovered.exists(String(format: "sending-%020llu.ndjson", second.id)))
    }

    func testConflictingCopiesFaultWithoutDeletingEither() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let queue = try DiskQueue(options: options)
        let batch = Batch(id: try queue.reserveID(), body: Data("{}\n".utf8))
        try queue.save(batch)
        let sending = queue.path(String(format: "sending-%020llu.ndjson", batch.id))
        try Data().write(to: sending)
        queue.close()
        XCTAssertThrowsError(try DiskQueue(options: options))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sending.path))
        XCTAssertTrue(queue.exists(String(format: "pending-%020llu.ndjson", batch.id)))
    }

    func testTrailingIncompleteLineIsTrimmed() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let queue = try DiskQueue(options: options)
        try Data("{\"n\":1}\n{\"partial\":".utf8).write(to: queue.path("pending-00000000000000000001.ndjson"))
        queue.close()
        let recovered = try DiskQueue(options: options)
        XCTAssertEqual(try recovered.read(1).body, Data("{\"n\":1}\n".utf8))
    }

    func testInvalidUTF8FailsAndPreservesFile() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let queue = try DiskQueue(options: options)
        let url = queue.path("pending-00000000000000000001.ndjson")
        try Data([0xff, 10]).write(to: url)
        queue.close()
        XCTAssertThrowsError(try DiskQueue(options: options))
        XCTAssertEqual(try Data(contentsOf: url), Data([0xff, 10]))
    }

    func testQuotaEvictsOldestAndProtectsSending() throws {
        var options = testOptions(); options.maxDiskFiles = 2
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let queue = try DiskQueue(options: options)
        let a = Batch(id: try queue.reserveID(), body: Data("{\"a\":1}\n".utf8))
        let b = Batch(id: try queue.reserveID(), body: Data("{\"b\":1}\n".utf8))
        let c = Batch(id: try queue.reserveID(), body: Data("{\"c\":1}\n".utf8))
        try queue.save(a); try queue.claim(a); try queue.save(b); try queue.save(c)
        XCTAssertThrowsError(try queue.read(b.id))
        XCTAssertEqual(queue.count, 2)
        try queue.restore(a)
        XCTAssertEqual(try queue.read(a.id), a)
    }

    func testOlderReservedRetryCannotEvictNewerFiles() throws {
        var options = testOptions(); options.maxDiskFiles = 1
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let queue = try DiskQueue(options: options)
        let old = Batch(id: try queue.reserveID(), body: Data("{}\n".utf8))
        let new = Batch(id: try queue.reserveID(), body: Data("{}\n".utf8))
        try queue.save(new)
        XCTAssertThrowsError(try queue.save(old))
        XCTAssertEqual(try queue.read(new.id), new)
    }

    func testFirstOpenRetainsTimestampAfterCrashDuringSend() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let queue = try DiskQueue(options: options)
        let body = Data("{\"event_name\":\"first_open\",\"_ts\":123,\"first_open_timestamp\":123}\n".utf8)
        try queue.createFirstOpen(timestamp: 123, payload: body)
        try queue.claim(queue.read(0))
        queue.close()
        let recovered = try DiskQueue(options: options)
        XCTAssertEqual(recovered.firstOpen?.timestamp, 123)
        XCTAssertEqual(recovered.firstOpen?.state, .retired)
        XCTAssertEqual(recovered.count, 0)
    }
}
