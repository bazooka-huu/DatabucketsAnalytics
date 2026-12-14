import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct Batch: Equatable {
    let id: UInt64
    let body: Data
}

struct FirstOpenRecord: Codable {
    enum State: String, Codable { case pending, sending, retired }
    var timestamp: Int64
    var state: State
    var payload: String?
}

/// All methods are confined to the storage worker. Only pending files may replay.
final class DiskQueue {
    private static let registryLock = NSLock()
    private static var owners = Set<String>()
    let directory: URL
    private let options: EventOptions
    private let fm = FileManager.default
    private let io: FileIO
    private var descriptor: Int32 = -1
    private var ownsLease = false
    private var pending: [UInt64: Int] = [:]
    private var sending: [UInt64: Int] = [:]
    private var ordered = OrderedIDs()
    private(set) var byteCount = 0
    private var nextID: UInt64 = 1
    private(set) var firstOpen: FirstOpenRecord?
    var protectedIDs = Set<UInt64>()

    init(options: EventOptions, io: FileIO = FileIO(), enumerate: (URL, @escaping (URL, Error) -> Bool) -> FileManager.DirectoryEnumerator? = {
        FileManager.default.enumerator(at: $0, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants], errorHandler: $1)
    }) throws {
        self.options = options
        self.io = io
        directory = options.resolvedDirectory.resolvingSymlinksInPath()
        let acquired = Self.registryLock.withLock { Self.owners.insert(directory.path).inserted }
        guard acquired else { throw SDKError.storage("Storage directory already has a client") }
        ownsLease = true
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            #if canImport(Darwin)
            var url = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            #endif
            #if os(iOS)
            try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
            #endif
            descriptor = try openRegularFile(path("queue.lock"), flags: O_CREAT | O_RDWR)
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw SDKError.storage("Unable to lock storage directory")
            }
            if let format = try readMetadata("format.json", limit: 128) {
                guard try JSONFields.decode(format)["version"] == 1 else { throw SDKError.storage("Unsupported queue format version") }
            }
            var enumerationFailure: Error?
            let entries = enumerate(directory) { _, error in enumerationFailure = error; return false }
            try recover(entries, failure: { enumerationFailure })
            if !exists("format.json") { try writeMetadata(["version": 1], name: "format.json") }
        } catch { close(); throw error }
    }

    deinit { close() }

    func close() {
        if descriptor >= 0 { _ = flock(descriptor, LOCK_UN); systemClose(descriptor); descriptor = -1 }
        if ownsLease {
            _ = Self.registryLock.withLock { Self.owners.remove(directory.path) }
            ownsLease = false
        }
    }

    private func recover(_ enumerator: FileManager.DirectoryEnumerator?, failure: () -> Error?) throws {
        guard let enumerator else {
            throw SDKError.storage("Cannot enumerate queue directory")
        }
        var pendingURLs: [UInt64: URL] = [:]
        var sendingURLs: [UInt64: URL] = [:]
        var incomplete: [URL] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if name.hasPrefix("writing-") {
                guard incomplete.count < 65536 else { throw SDKError.storage("Too many interrupted writes") }
                incomplete.append(url); continue
            }
            if name.hasPrefix("pending-") || name.hasPrefix("sending-") {
                let id = try Self.parseID(name)
                if name.hasPrefix("pending-") { pendingURLs[id] = url } else { sendingURLs[id] = url }
                guard pendingURLs.count + sendingURLs.count <= 65536 else { throw SDKError.storage("Queue exceeds supported file count") }
            } else if name.hasSuffix(".ndjson") {
                // Unknown send history: preserve for inspection, never replay.
                continue
            }
        }
        // Enumeration can yield an empty or partial list after an I/O error. Never publish
        // that list or clean up storage: unseen batch IDs must remain reserved.
        if let error = failure() { throw SDKError.storage("Cannot enumerate queue directory: \(error.localizedDescription)") }
        guard Set(pendingURLs.keys).isDisjoint(with: sendingURLs.keys) else {
            throw SDKError.storage("Conflicting pending and sending batch copies; files preserved")
        }
        if let data = try readMetadata("first-open.json", limit: JSONFields.maximumBytes * 6 + 4096) {
            let record = try JSONDecoder().decode(FirstOpenRecord.self, from: data)
            guard record.timestamp == -1 || record.timestamp > 0 else { throw SDKError.storage("Invalid first-open timestamp") }
            if record.state != .retired {
                guard record.timestamp > 0, let payload = record.payload else { throw SDKError.storage("Invalid first-open outbox") }
                let body = Data(payload.utf8)
                let fields = try Self.singleEvent(body)
                guard fields["event_name"] == .string("first_open"), fields["_ts"] == .integer(record.timestamp),
                      fields["first_open_timestamp"] == .integer(record.timestamp) else { throw SDKError.storage("Invalid first-open event") }
            }
            firstOpen = record
        }
        // Validate every committed pending record before making any recovery changes.
        var repairs: [UInt64] = []
        for (id, url) in pendingURLs {
            let original = try boundedRead(url, limit: JSONFields.maximumBytes)
            let bytes = try completeBatch(original)
            if !bytes.isEmpty { pending[id] = bytes.count }
            if bytes.isEmpty || bytes.count != original.count { repairs.append(id) }
            nextID = max(nextID, id + 1)
        }
        for id in sendingURLs.keys { nextID = max(nextID, id + 1) }
        guard pending.count + (firstOpen?.state == .pending ? 1 : 0) <= options.maxDiskFiles else {
            throw SDKError.storage("Recovered queue exceeds maxDiskFiles; raise the limit to recover")
        }
        for url in incomplete { try fm.removeItem(at: url) }
        for url in sendingURLs.values { try fm.removeItem(at: url) }
        if let record = firstOpen {
            if record.state == .sending { try retireFirstOpen() }
            else if record.state == .pending { pending[0] = record.payload!.utf8.count }
        }
        for id in repairs {
            let url = pendingURLs[id]!
            let body = try readBatch(url)
            if body.isEmpty { try fm.removeItem(at: url); pending.removeValue(forKey: id) }
            else { try atomicWrite(body, name: filename("pending", id)) }
        }
        ordered = OrderedIDs(Array(pending.keys))
        byteCount = pending.values.reduce(0, +)
    }

    static func parseID(_ name: String) throws -> UInt64 {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "pending" || parts[0] == "sending",
              parts[1].hasSuffix(".ndjson") else { throw SDKError.storage("Invalid batch filename: \(name)") }
        let digits = parts[1].dropLast(7)
        guard digits.count == 20, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let id = UInt64(digits), id > 0, id < UInt64.max else { throw SDKError.storage("Invalid batch ID: \(name)") }
        return id
    }

    func reserveID() throws -> UInt64 {
        guard nextID < UInt64.max - 1 else { throw SDKError.storage("Batch ID space exhausted") }
        let id = nextID
        nextID += 1
        return id
    }

    func reservePast(_ id: UInt64) throws {
        guard id > 0, id < UInt64.max - 1 else { throw SDKError.storage("Invalid reserved ID") }
        nextID = max(nextID, id + 1)
    }

    var count: Int { pending.count + sending.count }
    var newestID: UInt64? { ordered.newest(excluding: protectedIDs) }
    func isSending(_ id: UInt64) -> Bool { sending[id] != nil }

    func validateCommitted(_ batch: Batch) throws {
        if pending[batch.id] != nil, try read(batch.id).body != batch.body {
            throw SDKError.storage("Conflicting committed batch")
        }
    }

    func save(_ batch: Batch) throws {
        if pending[batch.id] != nil {
            try validateCommitted(batch)
            return
        }
        guard batch.id > 0, batch.id < UInt64.max - 1, sending[batch.id] == nil, !batch.body.isEmpty, batch.body.count <= JSONFields.maximumBytes else {
            throw SDKError.storage("Invalid batch save")
        }
        try makeRoom(bytes: batch.body.count, incomingID: batch.id)
        try atomicWrite(batch.body, name: filename("pending", batch.id))
        pending[batch.id] = batch.body.count
        ordered.insert(batch.id)
        byteCount += batch.body.count
    }

    func read(_ id: UInt64) throws -> Batch {
        guard pending[id] != nil else { throw SDKError.storage("Batch is no longer pending") }
        let data: Data
        if id == 0 {
            guard let payload = firstOpen?.payload else { throw SDKError.storage("Missing first-open payload") }
            data = Data(payload.utf8)
        } else { data = try readBatch(path(filename("pending", id))) }
        return Batch(id: id, body: data)
    }

    func claim(_ batch: Batch) throws {
        guard pending[batch.id] != nil else { throw SDKError.storage("Cannot claim missing batch") }
        if batch.id == 0 {
            var record = firstOpen!
            record.state = .sending
            try writeFirstOpen(record)
        } else { try move(from: filename("pending", batch.id), to: filename("sending", batch.id)) }
        sending[batch.id] = pending.removeValue(forKey: batch.id)
        ordered.remove(batch.id)
    }

    func restore(_ batch: Batch) throws {
        if sending[batch.id] != nil {
            if batch.id == 0 {
                var record = firstOpen!
                record.state = .pending
                try writeFirstOpen(record)
            } else { try move(from: filename("sending", batch.id), to: filename("pending", batch.id)) }
            pending[batch.id] = sending.removeValue(forKey: batch.id)
            ordered.insert(batch.id)
        } else { try save(batch) }
    }

    func retire(_ id: UInt64) throws {
        if id == 0 { try retireFirstOpen() }
        else {
            for state in ["sending", "pending"] {
                let url = path(filename(state, id))
                if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            }
        }
        byteCount -= pending.removeValue(forKey: id) ?? 0
        byteCount -= sending.removeValue(forKey: id) ?? 0
        ordered.remove(id)
    }

    func createFirstOpen(timestamp: Int64, payload: Data?) throws {
        guard firstOpen == nil else { return }
        if let payload { try makeRoom(bytes: payload.count, incomingID: 0) }
        try writeFirstOpen(FirstOpenRecord(timestamp: timestamp, state: payload == nil ? .retired : .pending,
                                         payload: payload.flatMap { String(data: $0, encoding: .utf8) }))
        if let payload { pending[0] = payload.count; ordered.insert(0); byteCount += payload.count }
    }

    private func writeFirstOpen(_ record: FirstOpenRecord) throws {
        try atomicWrite(JSONFields.encode(record), name: "first-open.json")
        firstOpen = record
    }

    private func retireFirstOpen() throws {
        guard var record = firstOpen else { return }
        record.state = .retired
        record.payload = nil
        try writeFirstOpen(record)
    }

    private func makeRoom(bytes: Int, incomingID: UInt64) throws {
        guard bytes <= options.maxDiskBytes else { throw SDKError.storage("Batch exceeds disk quota") }
        while count >= options.maxDiskFiles || byteCount > options.maxDiskBytes - bytes {
            guard let oldest = ordered.oldest(before: incomingID, excluding: protectedIDs) else {
                throw SDKError.storage("Disk quota is occupied by protected or newer batches")
            }
            try retire(oldest)
        }
    }

    func readMetadata(_ name: String, limit: Int) throws -> Data? {
        let url = path(name)
        guard fm.fileExists(atPath: url.path) else { return nil }
        return try boundedRead(url, limit: limit)
    }

    func writeMetadata<T: Encodable>(_ value: T, name: String) throws { try atomicWrite(JSONFields.encode(value), name: name) }
    func exists(_ name: String) -> Bool { fm.fileExists(atPath: path(name).path) }
    func path(_ name: String) -> URL { directory.appendingPathComponent(name) }

    private func filename(_ state: String, _ id: UInt64) -> String { String(format: "%@-%020llu.ndjson", state, id) }

    private func readBatch(_ url: URL) throws -> Data {
        try completeBatch(boundedRead(url, limit: JSONFields.maximumBytes))
    }

    private func completeBatch(_ data: Data) throws -> Data {
        guard let end = data.lastIndex(of: 10) else { return Data() }
        let complete = Data(data[...end])
        // A torn final record can end inside a UTF-8 code point. Validate only committed lines.
        guard String(data: complete, encoding: .utf8) != nil else { throw SDKError.storage("Invalid UTF-8 batch") }
        for line in complete.split(separator: 10) { _ = try JSONFields.decode(Data(line)) }
        return complete
    }

    static func singleEvent(_ data: Data) throws -> [String: JSONValue] {
        guard data.count <= JSONFields.maximumBytes, data.last == 10,
              data.dropLast().contains(10) == false else { throw SDKError.storage("Invalid outbox event") }
        return try JSONFields.decode(Data(data.dropLast()))
    }

    private func openRegularFile(_ url: URL, flags: Int32) throws -> Int32 {
        // A corrupt FIFO must not block open(). Reject links and inspect the opened inode,
        // rather than racing a path-based type check. Close-on-exec keeps leases local.
        let fd = open(url.path, flags | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError("open") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            systemClose(fd)
            throw SDKError.storage("Expected a regular storage file: \(url.lastPathComponent)")
        }
        return fd
    }

    private func boundedRead(_ url: URL, limit: Int) throws -> Data {
        // FileHandle.read(upToCount:) requires iOS 13.4; POSIX reads retain iOS 13.0 support.
        let fd = try openRegularFile(url, flags: O_RDONLY)
        defer { systemClose(fd) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(64 * 1024, limit + 1))
        while data.count <= limit {
            let count = buffer.withUnsafeMutableBytes {
                io.read(fd, $0.baseAddress!, min($0.count, limit + 1 - data.count))
            }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw posixError("read") }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= limit else { throw SDKError.storage("Oversized stored file: \(url.lastPathComponent)") }
        return data
    }

    func atomicWrite(_ data: Data, name: String) throws {
        let temporary = path("writing-" + UUID().uuidString)
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError("create") }
        defer { systemClose(fd); try? fm.removeItem(at: temporary) }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = io.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw posixError("write") }
                offset += written
            }
        }
        guard io.sync(fd) == 0 else { throw posixError("fsync") }
        guard io.rename(temporary.path, path(name).path) == 0 else { throw posixError("rename") }
    }

    private func move(from: String, to: String) throws {
        guard !exists(to) else { throw SDKError.storage("Conflicting queue transition") }
        guard io.rename(path(from).path, path(to).path) == 0 else { throw posixError("rename") }
    }

    private func posixError(_ action: String) -> Error { SDKError.storage("\(action) failed: \(String(cString: strerror(errno)))") }
}

private func systemClose(_ fd: Int32) {
    #if canImport(Darwin)
    _ = Darwin.close(fd)
    #else
    _ = Glibc.close(fd)
    #endif
}
