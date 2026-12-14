import Foundation
import XCTest
@testable import DatabucketsAnalytics
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class FileIOTests: XCTestCase {
    func testInterruptedAndShortWritesAndReadsPreserveExactBytes() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let native = FileIO()
        var io = native
        var writes = 0, reads = 0
        io.write = { fd, bytes, size in
            writes += 1
            if writes == 1 { errno = EINTR; return -1 }
            return native.write(fd, bytes, min(size, 7))
        }
        io.read = { fd, bytes, size in
            reads += 1
            if reads == 1 { errno = EINTR; return -1 }
            return native.read(fd, bytes, min(size, 3))
        }
        let queue = try DiskQueue(options: options, io: io)
        defer { queue.close() }
        let body = Data("{\"unicode\":\"Tiếng Việt 🚀\",\"text\":\"abcdefghijklmnopqrstuvwxyz\"}\n".utf8)
        let batch = Batch(id: try queue.reserveID(), body: body)
        try queue.save(batch)
        XCTAssertEqual(try queue.read(batch.id), batch)
        XCTAssertEqual(queue.byteCount, body.count)
        XCTAssertGreaterThan(reads, 10)
        XCTAssertGreaterThan(writes, 10)
    }

    func testWriteSyncAndRenameFailurePreserveOldMetadataAndCleanStaging() throws {
        for stage in ["write", "zero-write", "sync", "rename"] {
            let options = testOptions()
            defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
            let native = FileIO()
            var io = native
            var failing = false
            io.write = { fd, bytes, size in
                if failing && stage == "write" { errno = ENOSPC; return -1 }
                if failing && stage == "zero-write" { errno = EIO; return 0 }
                return native.write(fd, bytes, size)
            }
            io.sync = { fd in
                if failing && stage == "sync" { errno = EIO; return -1 }
                return native.sync(fd)
            }
            io.rename = { from, to in
                if failing && stage == "rename" { errno = EACCES; return -1 }
                return native.rename(from, to)
            }
            let queue = try DiskQueue(options: options, io: io)
            defer { queue.close() }
            try queue.writeMetadata(["value": 1], name: "custom.json")
            failing = true
            XCTAssertThrowsError(try queue.writeMetadata(["value": 2], name: "custom.json"))
            XCTAssertEqual(try JSONFields.decode(XCTUnwrap(queue.readMetadata("custom.json", limit: 128)))["value"], 1)
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: queue.directory.path).contains { $0.hasPrefix("writing-") })
            failing = false
            try queue.writeMetadata(["value": 2], name: "custom.json")
            XCTAssertEqual(try JSONFields.decode(XCTUnwrap(queue.readMetadata("custom.json", limit: 128)))["value"], 2)
        }
    }

    func testReadAndRestoreErrorsPreserveQueueAccounting() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let native = FileIO()
        var io = native
        var failRead = false, failMove = false
        io.read = { fd, bytes, size in
            if failRead { errno = EIO; return -1 }
            return native.read(fd, bytes, size)
        }
        io.rename = { from, to in
            if failMove { errno = EACCES; return -1 }
            return native.rename(from, to)
        }
        let queue = try DiskQueue(options: options, io: io)
        defer { queue.close() }
        let batch = Batch(id: try queue.reserveID(), body: Data("{}\n".utf8))
        try queue.save(batch)
        failRead = true
        XCTAssertThrowsError(try queue.read(batch.id))
        XCTAssertEqual(queue.newestID, batch.id)
        failRead = false
        try queue.claim(batch)
        failMove = true
        XCTAssertThrowsError(try queue.restore(batch))
        XCTAssertNil(queue.newestID)
        XCTAssertEqual(queue.byteCount, batch.body.count)
        failMove = false
        try queue.restore(batch)
        XCTAssertEqual(try queue.read(batch.id), batch)
        XCTAssertEqual(queue.count, 1)
    }
}
