import Foundation

public struct ClientSnapshot: Sendable {
    public var userPseudoID: String?
    public var deviceModel: String?
    public var country = "__"
    public var firstOpenTimestamp: Int64 = 0
    public var sessionID: String?
    public var sessionNumber: Int64 = 0
    public var isDisabled = false
    public var lastError: String?
}

private struct Backoff {
    var at: TimeInterval = 0
    var delay: TimeInterval
    let initial: TimeInterval
    let maximum: TimeInterval
    init(_ options: EventOptions) { delay = options.initialRetryDelay; initial = delay; maximum = options.maxRetryDelay }
    mutating func fail(_ now: TimeInterval) { at = now + delay; delay = min(maximum, delay * 2) }
    mutating func reset() { at = 0; delay = initial }
}

/// Owns mutable analytics state. Every entry point runs on SerialWorker.queue.
final class EventProcessor {
    let options: EventOptions
    let store: DiskQueue
    private let transport: EventTransport
    private let clock: () -> EventTime
    private let deliver: (@escaping () -> Void) -> Void
    private let publish: (ClientSnapshot) -> Void
    private(set) var properties: [String: JSONValue] = [:]
    private(set) var session = SessionState()
    private let firstOpen: Int64
    private let installDay: JSONValue
    private var firstOpenPending = false
    private var startup: EventTime?
    private var memory = Data()
    private var memoryID: UInt64?
    private var memoryCount = 0
    private var memorySince: TimeInterval = 0
    private var active: Batch?
    private var outcome: TransportOutcome?
    private var retryFromMemory = false
    private var suspended: Bool
    private var disabled = false
    private var disableMarkerPending = false
    private var closed = false
    private var engagementAt: Int64
    private var sessionDirty = false
    private var checkpointAt: TimeInterval = 0
    private var country = "__"
    private var countryReadPending = false
    private var pendingCountry: String?
    private var pendingDevice: [String: JSONValue]?
    private var lastError: String?
    private var deliveryBackoff: Backoff
    private var persistenceBackoff: Backoff
    private var metadataBackoff: Backoff
    private var sessionBackoff: Backoff
    private var forceFlush = false

    init(options: EventOptions, store: DiskQueue, transport: EventTransport, initialTime: EventTime,
         installationTime: Int64, metadata: [String: JSONValue], legacy: LegacyState,
         suspended: Bool, clock: @escaping () -> EventTime,
         deliver: @escaping (@escaping () -> Void) -> Void, publish: @escaping (ClientSnapshot) -> Void) throws {
        self.options = options; self.store = store; self.transport = transport
        self.clock = clock; self.deliver = deliver; self.publish = publish; self.suspended = suspended
        engagementAt = Self.monotonicMilliseconds(initialTime)
        firstOpen = store.firstOpen?.timestamp ?? legacy.firstOpen ?? installationTime
        installDay = Self.dateNumber(firstOpen)
        deliveryBackoff = Backoff(options); persistenceBackoff = Backoff(options)
        metadataBackoff = Backoff(options); sessionBackoff = Backoff(options)
        disabled = store.exists("sdk-disabled")
        if disabled { transport.setSuspended(true); report(SDKError.disabled); return }

        if let data = try store.readMetadata("user-properties.json", limit: options.maxUserPropertiesBytes) { properties = try JSONFields.decode(data) }
        if let old = properties.removeValue(forKey: "device.language"), properties["device.user_default_language"] == nil {
            properties["device.user_default_language"] = old.string.map(JSONValue.string) ?? .null
        }
        properties.merge(options.initialUserProperties) { _, new in new }
        if properties["user_pseudo_id"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            properties["user_pseudo_id"] = .string(legacy.userID ?? "db-" + UUID().uuidString.lowercased())
        }
        do {
            if let data = try store.readMetadata("country-code.txt", limit: 64), let code = String(data: data, encoding: .ascii), URLSessionTransport.validCountry(code) {
                country = code
            }
        } catch { countryReadPending = true; lastError = error.localizedDescription }
        properties["geo.country"] = .string(country)
        properties["country"] = properties["country"] ?? "__"
        applyProtected(to: &properties)
        try saveProperties(properties)
        // Optional platform metadata cannot prevent startup or replace the last durable property snapshot.
        do { try setProperties(metadata) }
        catch { pendingDevice = metadata; report(error); metadataBackoff.fail(initialTime.monotonic) }
        if let data = try store.readMetadata("session.json", limit: JSONFields.maximumBytes * 6 + 4096) {
            session = try JSONDecoder().decode(SessionState.self, from: data)
            try session.validate()
            if let id = session.pendingID, let event = session.pendingEvent {
                try store.validateCommitted(Batch(id: id, body: Data(event.utf8)))
                try store.reservePast(id)
                store.protectedIDs.insert(id)
            }
        } else if legacy.sessionNumber > 0 {
            session = SessionState(id: sessionUserID + ":legacy", number: legacy.sessionNumber)
            try store.writeMetadata(session, name: "session.json")
        }
        if store.firstOpen == nil, let timestamp = legacy.firstOpen { try store.createFirstOpen(timestamp: timestamp, payload: nil) }
        firstOpenPending = store.firstOpen == nil
        startup = initialTime
        do { try initializeEvents(); sessionBackoff.reset() }
        catch { report(error); sessionBackoff.fail(initialTime.monotonic) }
        updateSnapshot()
    }

    func report(_ error: Error) { lastError = error.localizedDescription; updateSnapshot() }

    // Property updates may explicitly clear an identity; session naming follows Unity's empty prefix in that case.
    private var sessionUserID: String { properties["user_pseudo_id"]?.string ?? "" }

    private func updateSnapshot() {
        publish(ClientSnapshot(userPseudoID: properties["user_pseudo_id"]?.string,
                               deviceModel: properties["device.mobile_model_name"]?.string,
                               country: country, firstOpenTimestamp: store.firstOpen?.timestamp ?? 0,
                               sessionID: session.number > 0 ? session.id : nil, sessionNumber: session.number,
                               isDisabled: disabled, lastError: lastError))
    }

    private func applyProtected(to values: inout [String: JSONValue]) {
        values["sdk_ver"] = .string(SDKInfo.version)
        values["sdk_ver_num"] = .integer(Int64(SDKInfo.versionNumber))
        values["platform"] = "ios"
        values["app_platform"] = "ios"
        values["install_day"] = installDay
        values.removeValue(forKey: "session_id")
        values.removeValue(forKey: "session_number")
    }

    private func saveProperties(_ values: [String: JSONValue]) throws {
        let data = try JSONFields.capture(values, limit: options.maxUserPropertiesBytes)
        try store.atomicWrite(data, name: "user-properties.json")
    }

    func setProperties(_ values: [String: JSONValue]) throws {
        guard !disabled else { return }
        var next = properties.merging(values) { _, new in new }
        applyProtected(to: &next)
        guard next != properties else { return }
        try saveProperties(next)
        properties = next
        updateSnapshot()
    }

    func modifyArray(key: String, values: [String], removing: Bool) throws {
        let stored = properties[key] ?? .null
        guard stored == .null || stored.array != nil else { throw SDKError.invalidInput("\(key) must be a string array or null") }
        var current = try (stored.array ?? []).map { value -> String in
            guard let string = value.string else { throw SDKError.invalidInput("\(key) must contain only strings") }
            return string
        }
        let previousCount = current.count
        // Match Unity's ordinal equality, including distinct Unicode spellings of the same text.
        if removing {
            let removed = Set(values.map { Data($0.utf8) })
            current.removeAll { removed.contains(Data($0.utf8)) }
        } else {
            var seen = Set(current.map { Data($0.utf8) })
            current.append(contentsOf: values.filter { seen.insert(Data($0.utf8)).inserted })
        }
        guard current.count != previousCount else { return }
        try setProperties([key: current.isEmpty ? .null : .array(current.map(JSONValue.string))])
    }

    func refreshDevice(_ metadata: [String: JSONValue]) {
        pendingDevice = metadata
        metadataBackoff.reset()
        refreshMetadata(clock().monotonic)
    }

    private func refreshMetadata(_ now: TimeInterval) {
        guard now >= metadataBackoff.at, countryReadPending || pendingCountry != nil || pendingDevice != nil else { return }
        do {
            if countryReadPending {
                if let data = try store.readMetadata("country-code.txt", limit: 64), let code = String(data: data, encoding: .ascii), URLSessionTransport.validCountry(code) {
                    try setProperties(["geo.country": .string(code)])
                    country = code
                    pendingCountry = nil
                }
                countryReadPending = false
            }
            if let code = pendingCountry {
                // Cache the first response before publishing it; retry the same code if a write fails.
                try store.atomicWrite(Data(code.utf8), name: "country-code.txt")
                try setProperties(["geo.country": .string(code)])
                country = code
                pendingCountry = nil
            }
            if let metadata = pendingDevice { try setProperties(metadata); pendingDevice = nil }
            metadataBackoff.reset()
            updateSnapshot()
        } catch { report(error); metadataBackoff.fail(now) }
    }

    private func initializeSession() throws {
        if let time = startup {
            try ensureSession(time)
            startup = nil
        }
    }

    private func initializeEvents() throws {
        try initializeSession()
        if firstOpenPending {
            if firstOpen == -1 { try store.createFirstOpen(timestamp: -1, payload: nil) }
            else {
                let line = try eventLine(name: "first_open", fields: ["first_open_timestamp": .integer(firstOpen)],
                                         timestamp: firstOpen, engagement: 0, automatic: true)
                try store.createFirstOpen(timestamp: firstOpen, payload: line)
            }
            firstOpenPending = false
        }
    }

    private func completeOutbox() throws {
        guard let id = session.pendingID, let event = session.pendingEvent else { return }
        store.protectedIDs.insert(id)
        try store.save(Batch(id: id, body: Data(event.utf8)))
        var cleared = session
        cleared.pendingID = nil; cleared.pendingEvent = nil
        try store.writeMetadata(cleared, name: "session.json")
        session = cleared
        store.protectedIDs.remove(id)
    }

    private func boundary(_ next: SessionState, time: EventTime, engagement: Int64) throws {
        try persistMemory()
        var next = next
        let line = try eventLine(name: next.active ? "session_start" : "session_end", fields: [:],
                                 timestamp: time.utc, engagement: engagement, automatic: true, state: next)
        next.pendingID = try store.reserveID()
        next.pendingEvent = String(data: line, encoding: .utf8)!
        try store.writeMetadata(next, name: "session.json")
        session = next
        sessionDirty = false
        engagementAt = max(engagementAt, Self.monotonicMilliseconds(time))
        try completeOutbox()
        updateSnapshot()
    }

    private func expireSession(_ time: EventTime) throws {
        try completeOutbox()
        if session.active, time.utc >= session.lastActivity, time.utc - session.lastActivity >= SessionState.timeout {
            var next = session
            next.active = false
            let end = EventTime(utc: session.lastActivity + SessionState.timeout, monotonic: time.monotonic)
            try boundary(next, time: end, engagement: min(SessionState.timeout, engagement(time)))
        }
    }

    private func ensureSession(_ time: EventTime) throws {
        try expireSession(time)
        if !session.active {
            guard session.number < Int64.max else { throw SDKError.storage("Session counter exhausted") }
            let next = SessionState(id: sessionUserID + ":\(time.utc)",
                                    number: session.number + 1, lastActivity: time.utc, active: true)
            try boundary(next, time: time, engagement: 0)
        }
    }

    private func engagement(_ time: EventTime) -> Int64 {
        guard !suspended, session.active else { return 0 }
        return max(0, Self.monotonicMilliseconds(time) - engagementAt)
    }

    private static func monotonicMilliseconds(_ time: EventTime) -> Int64 {
        // Quantize the absolute clock, preserving fractional intervals across rapid events.
        Int64(max(0, min(Double(Int64.max / 2), floor(time.monotonic * 1000))))
    }

    func track(name: String, fields: [String: JSONValue], time: EventTime, persistImmediately: Bool) throws {
        guard !disabled else { return }
        try initializeSession()
        // Validate the fully enriched event before committing any session transition.
        // Optional first-open publication may retry without blocking ordinary activity.
        let needsSession = !session.active || (time.utc >= session.lastActivity && time.utc - session.lastActivity >= SessionState.timeout)
        var target = session
        if needsSession {
            guard session.number < Int64.max else { throw SDKError.storage("Session counter exhausted") }
            target = SessionState(id: sessionUserID + ":\(time.utc)",
                                  number: session.number + 1, lastActivity: time.utc, active: true)
        }
        let line = try eventLine(name: name, fields: fields, timestamp: time.utc,
                                 engagement: needsSession ? 0 : engagement(time), automatic: false, state: target)
        try ensureSession(time)
        try accept(line, time: time, persistImmediately: persistImmediately || suspended)
        engagementAt = max(engagementAt, Self.monotonicMilliseconds(time))
        session.lastActivity = max(session.lastActivity, time.utc)
        sessionDirty = true
        updateSnapshot()
    }

    private func accept(_ line: Data, time: EventTime, persistImmediately: Bool) throws {
        if persistImmediately {
            try persistMemory()
            try store.save(Batch(id: store.reserveID(), body: line))
        } else {
            if !memory.isEmpty && (memory.count + line.count > options.maxBatchBytes || memoryCount >= options.maxBatchEvents) { try persistMemory() }
            if memory.isEmpty { memoryID = try store.reserveID(); memorySince = time.monotonic }
            memory.append(line)
            memoryCount += 1
        }
    }

    func setSuspended(_ value: Bool, time: EventTime, metadata: [String: JSONValue]?) throws {
        guard !disabled, suspended != value else { return }
        if let metadata { refreshDevice(metadata) }
        try initializeSession()
        if value { try expireSession(time) }
        else { try ensureSession(time) }
        let line = try eventLine(name: value ? "app_focus_end" : "app_focus_start", fields: [:], timestamp: time.utc,
                                 engagement: value ? engagement(time) : 0, automatic: true)
        try accept(line, time: time, persistImmediately: true)
        suspended = value
        if session.active {
            session.lastActivity = max(session.lastActivity, time.utc)
            sessionDirty = true
        }
        engagementAt = max(engagementAt, Self.monotonicMilliseconds(time))
        if !value { forceFlush = true }
        try persist()
    }

    private func eventLine(name: String, fields: [String: JSONValue], timestamp: Int64, engagement: Int64,
                           automatic: Bool, state: SessionState? = nil) throws -> Data {
        let state = state ?? session
        var event = fields
        event["event_name"] = .string(name)
        event.merge(properties) { _, property in property }
        if automatic { event["event_name"] = .string(name) }
        if name == "first_open", automatic { event["first_open_timestamp"] = .integer(firstOpen) }
        event["session_id"] = .string(state.id)
        event["session_number"] = .integer(state.number)
        event["_ts"] = .integer(timestamp)
        event["engagement_time_msec"] = .integer(engagement)
        event["event_date"] = Self.dateNumber(timestamp)
        event["install_day"] = installDay
        let elapsed = firstOpen > 0 && timestamp > firstOpen ? timestamp - firstOpen : 0
        // Count UTC calendar-day boundaries independently of elapsed hours and minutes.
        let retentionDay = firstOpen > 0 && timestamp > firstOpen ? timestamp / 86_400_000 - firstOpen / 86_400_000 : 0
        event["retention_day"] = firstOpen > 0 ? .integer(retentionDay) : .null
        for (key, unit) in [("retention_hour", Int64(3_600_000)), ("retention_minute", 60_000)] {
            event[key] = firstOpen > 0 ? .integer(elapsed / unit) : .null
        }
        let local = Self.localTime(timestamp, offset: event["device.time_zone_offset_seconds"]?.integer)
        event["event_local_day_of_week"] = .string(local?.weekday ?? "-1 - Unknown")
        event["event_local_hour"] = .integer(local?.hour ?? -1)
        event["event_local_hour_minute"] = .integer(local.map { $0.hour * 100 + $0.minute } ?? -1)
        for key in ["realtime_variants", "realtime_segments", "realtime_personalizations"] {
            event[key] = event[key] ?? .null
        }
        var data = try JSONFields.capture(event, limit: options.maxBatchBytes - 1)
        data.append(10)
        return data
    }

    private static func localTime(_ timestamp: Int64, offset: Int64?) -> (weekday: String, hour: Int64, minute: Int64)? {
        // DateTimeOffset supports years 0001 through 9999, both before and after applying the offset.
        let validRange: ClosedRange<Int64> = -62_135_596_800_000...253_402_300_799_999
        guard let offset, (-86_399...86_399).contains(offset), validRange.contains(timestamp) else { return nil }
        let local = timestamp + offset * 1000
        guard validRange.contains(local) else { return nil }
        let date = Date(timeIntervalSince1970: Double(local) / 1000)
        let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard let weekday = parts.weekday, let hour = parts.hour, let minute = parts.minute else { return nil }
        let names = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        return ("\(weekday - 1) - \(names[weekday - 1])", Int64(hour), Int64(minute))
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    static func dateNumber(_ timestamp: Int64) -> JSONValue {
        guard timestamp > 0, timestamp < 253402300800000 else { return .null }
        let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(timestamp) / 1000))
        return .integer(Int64(parts.year! * 10000 + parts.month! * 100 + parts.day!))
    }

    private func persistMemory() throws {
        guard let id = memoryID, !memory.isEmpty else { return }
        try store.save(Batch(id: id, body: memory))
        memory.removeAll(keepingCapacity: true); memoryID = nil; memoryCount = 0
        persistenceBackoff.reset()
    }

    func persist() throws {
        var firstError: Error?
        func attempt(_ action: () throws -> Void) { do { try action() } catch { if firstError == nil { firstError = error }; report(error) } }
        attempt { try completeOutbox() }
        attempt { if sessionDirty { try store.writeMetadata(session, name: "session.json"); sessionDirty = false } }
        attempt { if outcome != nil { try resolveOutcome() } }
        attempt { try persistMemory() }
        attempt { try persistDisablement() }
        if let firstError { throw firstError }
    }

    func flush() { forceFlush = true; tick() }

    func tick() {
        guard !closed else { return }
        let time = clock()
        if time.monotonic >= deliveryBackoff.at, outcome != nil {
            if retryFromMemory, !suspended, !disabled, let batch = active {
                // A confirmed retry of an unsaved batch can use its original bytes without disk.
                // Requiring a free disk slot here would deadlock behind newer queued batches.
                outcome = nil; retryFromMemory = false
                start(batch)
            } else {
                do { try resolveOutcome() }
                catch {
                    report(error)
                    if deliveryBackoff.at <= time.monotonic { deliveryBackoff.fail(time.monotonic) }
                }
            }
        }
        if !disabled {
            refreshMetadata(time.monotonic)
            if time.monotonic >= sessionBackoff.at {
                do { try initializeEvents(); try expireSession(time); sessionBackoff.reset() }
                catch { report(error); sessionBackoff.fail(time.monotonic) }
            }
        }
        let memoryReady = !memory.isEmpty && (forceFlush || suspended || disabled || memoryCount >= options.maxBatchEvents ||
                                               memory.count >= options.maxBatchBytes || time.monotonic - memorySince >= options.flushInterval)
        if !suspended, !disabled, active == nil, time.monotonic >= deliveryBackoff.at {
            do {
                let diskID = store.newestID
                if memoryReady, let id = memoryID, diskID == nil || id > diskID! {
                    let batch = Batch(id: id, body: memory)
                    memory = Data(); memoryID = nil; memoryCount = 0
                    start(batch)
                } else if let id = diskID {
                    let batch = try store.read(id)
                    try store.claim(batch)
                    start(batch)
                }
            } catch { report(error); deliveryBackoff.fail(time.monotonic) }
        }
        // A slow request or network backoff must never postpone a newer memory batch's save deadline.
        if (memoryReady || disableMarkerPending), time.monotonic >= persistenceBackoff.at {
            do {
                try persistMemory()
                try persistDisablement()
                persistenceBackoff.reset()
            } catch { report(error); persistenceBackoff.fail(time.monotonic) }
        }
        if sessionDirty, time.monotonic >= checkpointAt {
            do { try store.writeMetadata(session, name: "session.json"); sessionDirty = false; checkpointAt = time.monotonic + options.flushInterval }
            catch { report(error); checkpointAt = time.monotonic + options.initialRetryDelay }
        }
        forceFlush = false
    }

    private func start(_ batch: Batch) {
        active = batch
        do {
            try transport.send(batch.body) { [weak self] result in
                guard let self else { return }
                self.deliver { [weak self] in
                    guard let self, !self.closed, self.active?.id == batch.id else { return }
                    self.outcome = result
                    self.tick()
                }
            }
        } catch {
            // EventTransport.send throws only before handing a request to the native transport.
            outcome = TransportOutcome(disposition: .retry, error: error.localizedDescription)
        }
    }

    private func resolveOutcome() throws {
        guard let batch = active, let result = outcome else { return }
        if let error = result.error { lastError = error }
        if result.disposition == .disable {
            disabled = true
            disableMarkerPending = true
            transport.setSuspended(true)
            // Set the in-memory gate before any fallible disk operation.
            do { try persistDisablement() } catch { report(error) }
        }
        if result.disposition == .retry {
            do { try store.restore(batch) }
            catch {
                // Persisted sending files still require their durable transition before retry.
                // Repeated persistence barriers must not keep extending this network deadline.
                if !store.isSending(batch.id), !retryFromMemory {
                    retryFromMemory = true
                    deliveryBackoff.fail(clock().monotonic)
                }
                throw error
            }
        }
        else { try store.retire(batch.id) }
        if country == "__", pendingCountry == nil, let code = result.country { pendingCountry = code }
        active = nil; outcome = nil; retryFromMemory = false
        if result.disposition == .retry { deliveryBackoff.fail(clock().monotonic) }
        else { deliveryBackoff.reset() }
        updateSnapshot()
    }

    private func persistDisablement() throws {
        guard disableMarkerPending else { return }
        try store.atomicWrite(Data("HTTP 410\n".utf8), name: "sdk-disabled")
        disableMarkerPending = false
    }

    func close() throws {
        guard !closed else { return }
        defer { closed = true; transport.close(); store.close() }
        var failure: Error?
        if !disabled, !suspended {
            do { try setSuspended(true, time: clock(), metadata: nil) } catch { failure = error; report(error) }
        }
        // An outstanding request is uncertain. Its sending file must never become pending on shutdown.
        if active != nil, outcome == nil { outcome = TransportOutcome(disposition: .retire, error: "Upload cancelled during shutdown") }
        do { try persist() } catch { if failure == nil { failure = error } }
        if let failure { throw failure }
    }
}
