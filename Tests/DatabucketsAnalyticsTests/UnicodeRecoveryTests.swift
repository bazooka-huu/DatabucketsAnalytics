import Foundation
import XCTest
@testable import DatabucketsAnalytics

final class UnicodeRecoveryTests: XCTestCase {
    func testEveryTruncatedUTF8BoundaryPreservesCompleteEarlierRecords() throws {
        try checkTruncation(prefix: Data("{\"kept\":\"Việt Nam 🚀\"}\n".utf8))
    }

    func testEveryTruncatedUTF8BoundaryWithoutCompleteRecordIsDiscarded() throws {
        try checkTruncation(prefix: Data())
    }

    private func checkTruncation(prefix: Data) throws {
        let finalRecord = Data("{\"v\":\"é€🚀\"}\n".utf8)
        for cut in 0...finalRecord.count {
            let options = testOptions()
            defer { try? FileManager.default.removeItem(at: options.resolvedDirectory) }
            try FileManager.default.createDirectory(at: options.resolvedDirectory, withIntermediateDirectories: true)
            let path = options.resolvedDirectory.appendingPathComponent("pending-00000000000000000001.ndjson")
            try (prefix + finalRecord.prefix(cut)).write(to: path)
            let expected = cut == finalRecord.count ? prefix + finalRecord : prefix
            let queue = try DiskQueue(options: options)
            defer { queue.close() }
            XCTAssertEqual(queue.byteCount, expected.count, "Cut at UTF-8 byte \(cut)")
            if expected.isEmpty {
                XCTAssertEqual(queue.count, 0)
                XCTAssertNil(queue.newestID)
                XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
            } else {
                XCTAssertEqual(queue.count, 1)
                XCTAssertEqual(try queue.read(1).body, expected)
                XCTAssertEqual(try Data(contentsOf: path), expected)
            }
            XCTAssertEqual(try queue.reserveID(), 2)
        }
    }
}
