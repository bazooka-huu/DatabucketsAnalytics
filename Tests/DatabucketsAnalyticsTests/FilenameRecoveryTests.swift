import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class FilenameRecoveryTests: XCTestCase {
    func testBatchNamesRequireExactlyOneSeparatorAndKnownState() throws {
        let digits = "00000000000000000001"
        for state in ["pending", "sending"] {
            XCTAssertEqual(try DiskQueue.parseID("\(state)-\(digits).ndjson"), 1)
            for name in ["\(state)--\(digits).ndjson", "\(state)---\(digits).ndjson",
                         "\(state)-\(digits).ndjson-", "-\(state)-\(digits).ndjson"] {
                XCTAssertThrowsError(try DiskQueue.parseID(name), name)
            }
        }
        XCTAssertThrowsError(try DiskQueue.parseID("unknown-\(digits).ndjson"))
        XCTAssertThrowsError(try DiskQueue.parseID("-\(digits).ndjson"))
    }

    func testMalformedAliasesFailBeforeCleanupAndReleaseLease() throws {
        for state in ["pending", "sending"] {
            for id in [1, 2] {
                let digits = String(format: "%020d", id)
                for name in ["\(state)--\(digits).ndjson", "\(state)---\(digits).ndjson",
                             "\(state)-\(digits).ndjson-"] {
                    let options = testOptions()
                    defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
                    let queue = try DiskQueue(options: options)
                    let committed = Batch(id: 1, body: Data("{\"event_name\":\"committed\"}\n".utf8))
                    try queue.save(committed)
                    let malformed = Data("{\"event_name\":\"malformed-name\"}\n".utf8)
                    let sending = "sending-00000000000000000003.ndjson"
                    try malformed.write(to: queue.path(name))
                    try committed.body.write(to: queue.path(sending))
                    try Data("partial".utf8).write(to: queue.path("writing-interrupted"))
                    queue.close()

                    for _ in 0..<2 {
                        XCTAssertThrowsError(try DiskQueue(options: options), name) { error in
                            XCTAssertTrue(error.localizedDescription.contains("Invalid batch filename"), "\(error)")
                        }
                        XCTAssertEqual(try Data(contentsOf: queue.path(name)), malformed)
                        XCTAssertEqual(try Data(contentsOf: queue.path(sending)), committed.body)
                        XCTAssertTrue(queue.exists("writing-interrupted"))
                    }
                    // Removing the corrupt filename allows a new owner to recover normal storage.
                    try FileManager.default.removeItem(at: queue.path(name))
                    let recovered = try DiskQueue(options: options)
                    defer { recovered.close() }
                    XCTAssertEqual(try recovered.read(1), committed)
                    XCTAssertEqual(recovered.count, 1)
                    XCTAssertFalse(recovered.exists(sending))
                    XCTAssertFalse(recovered.exists("writing-interrupted"))
                }
            }
        }
    }
}
