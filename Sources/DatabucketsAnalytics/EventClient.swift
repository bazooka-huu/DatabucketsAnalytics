import Foundation

/// Thread-safe asynchronous API. Create on the main thread to capture UIKit metadata.
public final class EventClient: @unchecked Sendable {
    public let ready = SDKOperation()
    public let completion = SDKOperation()
    public let options: EventOptions
    private let worker: SerialWorker
    private let transport: EventTransport
    private let clock: () -> EventTime
    private let snapshotLock = NSLock()
    private var cached = ClientSnapshot()
    private var processor: EventProcessor?
    private var startupFailure: Error?
    private var unreportedFailure: Error?
    private var timer: DispatchSourceTimer?
    private let lifecycleLock = NSLock()
    private var lifecycleVersion: UInt64 = 0
    private var closing = false

    public var snapshot: ClientSnapshot { snapshotLock.withLock { cached } }
    public var lastError: String? { snapshot.lastError }

    public convenience init(options: EventOptions, initiallySuspended: Bool = false) throws {
        #if canImport(UIKit)
        guard Thread.isMainThread else { throw SDKError.invalidInput("Create EventClient on the main thread") }
        #endif
        let options = try options.validated()
        let metadata = try DeviceProperties.capture()
        try self.init(options: options, transport: URLSessionTransport(options: options), metadata: metadata,
                      initiallySuspended: initiallySuspended)
    }

    init(options: EventOptions, transport: EventTransport, metadata: [String: JSONValue],
         clock: @escaping () -> EventTime = EventTime.now, installationTime: (() -> Int64)? = nil,
         legacy: (() -> LegacyState)? = nil, initiallySuspended: Bool = false, automaticTimer: Bool = true) throws {
        self.options = try options.validated()
        self.transport = transport
        self.clock = clock
        worker = SerialWorker(options: self.options)
        let time = clock()
        transport.setSuspended(initiallySuspended)
        worker.queue.async { [self] in
            do {
                // Lookup cannot create Documents and occurs before storage directory creation.
                let installed: Int64
                if FileManager.default.fileExists(atPath: options.resolvedDirectory.appendingPathComponent("first-open.json").path) { installed = -1 }
                else { installed = installationTime?() ?? DeviceProperties.installationTime(now: time.utc) }
                let store = try DiskQueue(options: self.options)
                do {
                    processor = try EventProcessor(options: self.options, store: store, transport: transport,
                                                   initialTime: time, installationTime: installed, metadata: metadata,
                                                   legacy: legacy?() ?? LegacyState.read(), suspended: initiallySuspended, clock: clock,
                                                   deliver: { [weak self] body in self?.worker.queue.async { body() } },
                                                   publish: { [weak self] value in self?.snapshotLock.withLock { self?.cached = value } })
                } catch { store.close(); throw error }
                if automaticTimer { startTimer() }
                ready.resolve(.success(()))
            } catch {
                startupFailure = error
                snapshotLock.withLock { cached.lastError = error.localizedDescription }
                ready.resolve(.failure(error))
                close()
            }
        }
    }

    deinit {
        timer?.cancel()
        let processor = self.processor
        let transport = self.transport
        let completion = self.completion
        let priorFailure = startupFailure ?? unreportedFailure
        worker.close {
            transport.close()
            var failure = priorFailure
            do { try processor?.close() } catch { if failure == nil { failure = error } }
            if let failure { completion.resolve(.failure(failure)) }
            else { completion.resolve(.success(())) }
        }
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: worker.queue)
        timer.schedule(deadline: .now() + min(options.flushInterval, 0.25), repeating: min(options.flushInterval, 0.25))
        timer.setEventHandler { [weak self] in self?.processor?.tick() }
        self.timer = timer
        timer.resume()
    }

    @discardableResult
    public func track(_ name: String, fields: [String: JSONValue] = [:]) throws -> SDKOperation {
        let time = clock()
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SDKError.invalidInput("Event name cannot be blank") }
        var captured = fields
        captured["event_name"] = .string(name)
        let data = try JSONFields.capture(captured, limit: options.maxBatchBytes)
        let immediate = !Thread.isMainThread
        return try submit(bytes: data.count) { processor in
            try processor.track(name: name, fields: captured, time: time, persistImmediately: immediate)
            processor.tick()
        }
    }

    @discardableResult
    public func setUserProperties(_ fields: [String: JSONValue]) throws -> SDKOperation {
        let data = try JSONFields.capture(fields, limit: options.maxUserPropertiesBytes)
        return try submit(bytes: data.count) { try $0.setProperties(fields) }
    }

    @discardableResult
    public func addVariants(_ values: [String]) throws -> SDKOperation { try arrayChange("realtime_variants", values, false) }
    @discardableResult
    public func removeVariants(_ values: [String]) throws -> SDKOperation { try arrayChange("realtime_variants", values, true) }
    @discardableResult
    public func addSegments(_ values: [String]) throws -> SDKOperation { try arrayChange("realtime_segments", values, false) }
    @discardableResult
    public func removeSegments(_ values: [String]) throws -> SDKOperation { try arrayChange("realtime_segments", values, true) }

    private func arrayChange(_ key: String, _ values: [String], _ removing: Bool) throws -> SDKOperation {
        let data = try JSONFields.capture([key: .array(values.map(JSONValue.string))], limit: options.maxUserPropertiesBytes)
        return try submit(bytes: data.count) { try $0.modifyArray(key: key, values: values, removing: removing) }
    }

    /// Confirms earlier accepted, unattempted events have been saved, subject to queue eviction.
    @discardableResult
    public func persist() throws -> SDKOperation {
        try submit(barrier: true) { [self] processor in
            let previous = unreportedFailure
            try processor.persist()
            // A disk failure reports itself first; retain the earlier error until a
            // later barrier or shutdown can actually report it.
            unreportedFailure = nil
            if let previous { throw previous }
        }
    }

    /// Requests delivery while respecting suspension and retry backoff; does not await the server.
    @discardableResult
    public func flush() throws -> SDKOperation { try submit { $0.flush() } }

    @discardableResult
    public func refreshDeviceProperties() throws -> SDKOperation {
        #if canImport(UIKit)
        guard Thread.isMainThread else { throw SDKError.invalidInput("Refresh device metadata on the main thread") }
        #endif
        let metadata = try DeviceProperties.capture()
        return try submit { $0.refreshDevice(metadata) }
    }

    @discardableResult
    public func setSuspended(_ suspended: Bool) throws -> SDKOperation {
        let time = clock()
        #if canImport(UIKit)
        guard Thread.isMainThread else { throw SDKError.invalidInput("Set lifecycle state on the main thread") }
        #endif
        let metadata = try suspended ? nil : DeviceProperties.capture()
        // Holding this short lock orders the immediate gate with the submitted lifecycle version.
        return try lifecycleLock.withLock {
            guard !closing else { throw SDKError.closed }
            lifecycleVersion &+= 1
            let version = lifecycleVersion
            if suspended { transport.setSuspended(true) }
            do {
                return try submit { [self] processor in
                    do {
                        try processor.setSuspended(suspended, time: time, metadata: metadata)
                        lifecycleLock.withLock {
                            if !suspended, !closing, lifecycleVersion == version { transport.setSuspended(false) }
                        }
                        processor.tick()
                    } catch {
                        // Fail closed when a lifecycle transition cannot be recorded. Accepted work still drains.
                        transport.setSuspended(true)
                        close()
                        throw error
                    }
                }
            } catch {
                transport.setSuspended(true)
                snapshotLock.withLock { cached.lastError = error.localizedDescription }
                // Reserve shutdown immediately; repeated calls cannot bypass the bounded queue.
                closeLocked(admissionFailure: error)
                throw error
            }
        }
    }

    private func submit(bytes: Int = 0, barrier: Bool = false, _ body: @escaping (EventProcessor) throws -> Void) throws -> SDKOperation {
        let operation = SDKOperation()
        try worker.submit(bytes: bytes) { [self] in
            do {
                if let startupFailure { throw startupFailure }
                guard let processor else { throw SDKError.closed }
                try body(processor)
                operation.resolve(.success(()))
            } catch {
                if !barrier, unreportedFailure == nil { unreportedFailure = error }
                processor?.report(error)
                operation.resolve(.failure(error))
            }
        }
        return operation
    }

    /// Returns immediately. Await completion before opening the same storage directory again.
    public func close() {
        lifecycleLock.withLock { closeLocked() }
    }

    private func closeLocked(admissionFailure: Error? = nil) {
        guard !closing else { return }
        closing = true
        lifecycleVersion &+= 1
        transport.setSuspended(true)
        worker.close { [self] in
            timer?.cancel(); timer = nil
            var failure = startupFailure ?? unreportedFailure ?? admissionFailure
            do { try processor?.close() } catch { if failure == nil { failure = error } }
            transport.close()
            if let failure { completion.resolve(.failure(failure)) }
            else { completion.resolve(.success(())) }
        }
    }
}
