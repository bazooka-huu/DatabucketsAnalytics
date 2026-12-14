import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class EnumerationRecoveryTests: XCTestCase {
    func testReportedEnumerationFailurePreservesFilesBeforeCleanupOrRepair() throws {
        let options = testOptions()
        defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
        let original = Batch(id: 1, body: Data("{\"event_name\":\"preserved\"}\n".utf8))
        let queue = try DiskQueue(options: options)
        try queue.save(original)
        let pendingName = "pending-00000000000000000001.ndjson"
        let sendingName = "sending-00000000000000000002.ndjson"
        let partial = original.body + Data("{\"unfinished\":".utf8)
        try partial.write(to: queue.path(pendingName))
        try original.body.write(to: queue.path(sendingName))
        try Data("staging".utf8).write(to: queue.path("writing-interrupted"))
        queue.close()

        for _ in 0..<2 {
            XCTAssertThrowsError(try DiskQueue(options: options, enumerate: { directory, onError in
                XCTAssertFalse(onError(directory, CocoaError(.fileReadNoPermission)))
                return FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                    options: [.skipsSubdirectoryDescendants])
            })) { error in
                XCTAssertTrue(error.localizedDescription.contains("Cannot enumerate queue directory"))
            }
            XCTAssertEqual(try Data(contentsOf: queue.path(pendingName)), partial)
            XCTAssertEqual(try Data(contentsOf: queue.path(sendingName)), original.body)
            XCTAssertEqual(try Data(contentsOf: queue.path("writing-interrupted")), Data("staging".utf8))
        }

        let recovered = try DiskQueue(options: options)
        defer { recovered.close() }
        XCTAssertEqual(try recovered.read(1), original)
        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(recovered.byteCount, original.body.count)
        XCTAssertEqual(try recovered.reserveID(), 3)
        XCTAssertFalse(recovered.exists(sendingName))
        XCTAssertFalse(recovered.exists("writing-interrupted"))
    }

    func testUnreadableDirectoryCannotBeMistakenForAnEmptyQueue() throws {
        let options = testOptions()
        let directory = options.resolvedDirectory
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let original = Batch(id: 1, body: Data("{\"event_name\":\"preserved\"}\n".utf8))
        let queue = try DiskQueue(options: options)
        try queue.save(original)
        queue.close()
        // Searching and writing remain possible, but listing the directory must fail.
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try DiskQueue(options: options))
        XCTAssertEqual(try Data(contentsOf: queue.path("pending-00000000000000000001.ndjson")), original.body)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let recovered = try DiskQueue(options: options)
        defer { recovered.close() }
        XCTAssertEqual(try recovered.read(1), original)
        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(try recovered.reserveID(), 2)
    }
}
