import Foundation

/// Submission, acceptance, persistence, and delivery are separate completion points.
/// Observers run asynchronously on the requested queue, never on the storage worker.
public final class SDKOperation: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var observers: [(DispatchQueue, (Result<Void, Error>) -> Void)] = []
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    public var isCompleted: Bool { lock.withLock { result != nil } }

    public func observe(on queue: DispatchQueue = .main, _ callback: @escaping (Result<Void, Error>) -> Void) {
        let completed = lock.withLock { () -> Result<Void, Error>? in
            if let result { return result }
            observers.append((queue, callback))
            return nil
        }
        if let completed { queue.async { callback(completed) } }
    }

    public var value: Void {
        get async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let completed = lock.withLock { () -> Result<Void, Error>? in
                        // Check under the same lock used by cancellation, so cancellation
                        // before registration cannot leave a continuation waiting forever.
                        if Task.isCancelled { return .failure(CancellationError()) }
                        if let result { return result }
                        waiters[id] = continuation
                        return nil
                    }
                    if let completed { continuation.resume(with: completed) }
                }
            } onCancel: {
                let waiter = self.lock.withLock { self.waiters.removeValue(forKey: id) }
                waiter?.resume(throwing: CancellationError())
            }
        }
    }

    func resolve(_ result: Result<Void, Error>) {
        var continuations: [CheckedContinuation<Void, Error>] = []
        let callbacks = lock.withLock { () -> [(DispatchQueue, (Result<Void, Error>) -> Void)] in
            guard self.result == nil else { return [] }
            self.result = result
            let callbacks = observers
            observers.removeAll()
            continuations = Array(waiters.values)
            waiters.removeAll()
            return callbacks
        }
        for continuation in continuations { continuation.resume(with: result) }
        for (queue, callback) in callbacks { queue.async { callback(result) } }
    }
}

extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock(); defer { unlock() }
        return try body()
    }
}
