import Foundation

/// Queue accounting includes the executing operation; disk and HTTP never run under the admission lock.
final class SerialWorker: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.databuckets.analytics.storage", qos: .utility)
    private let lock = NSLock()
    private let maxOperations: Int
    private let maxBytes: Int
    private var operations = 0
    private var bytes = 0
    private var accepting = true

    init(options: EventOptions) { maxOperations = options.maxPendingOperations; maxBytes = options.maxPendingBytes }

    func submit(bytes size: Int = 0, _ body: @escaping () -> Void) throws {
        try lock.withLock {
            guard accepting else { throw SDKError.closed }
            guard operations < maxOperations, size <= maxBytes - bytes else { throw SDKError.queueFull }
            operations += 1
            bytes += size
            queue.async {
                defer { self.lock.withLock { self.operations -= 1; self.bytes -= size } }
                body()
            }
        }
    }

    func close(_ body: @escaping () -> Void) {
        lock.withLock {
            guard accepting else { return }
            accepting = false
            // Reserved shutdown slot follows every previously admitted command.
            queue.async { body() }
        }
    }
}
