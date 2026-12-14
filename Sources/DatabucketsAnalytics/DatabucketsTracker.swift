import Foundation

/// Static convenience facade matching the Unity SDK's DatabucketsTracker role.
public enum DatabucketsTracker {
    private static let lock = NSLock()
    private static var tracker: EventTracker?

    @discardableResult
    public static func initialize(endpoint: URL, apiKey: String,
                                  initialUserProperties: [String: JSONValue] = [:]) throws -> EventClient {
        var options = EventOptions(endpoint: endpoint, apiKey: apiKey)
        options.initialUserProperties = initialUserProperties
        return try initialize(options: options)
    }

    @discardableResult
    public static func initialize(options: EventOptions) throws -> EventClient {
        guard Thread.isMainThread else { throw SDKError.invalidInput("Initialize DatabucketsTracker on the main thread") }
        let options = try options.validated()
        return try lock.withLock {
            if let client = tracker?.client, !client.completion.isCompleted {
                guard client.options.endpoint == options.endpoint, client.options.apiKey == options.apiKey,
                      client.options.resolvedDirectory == options.resolvedDirectory else {
                    throw SDKError.invalidInput("An active tracker already uses a different configuration")
                }
                return client
            }
            let instance = try EventTracker(options: options)
            tracker = instance
            return instance.client
        }
    }

    public static var client: EventClient? { lock.withLock { tracker?.client } }
    public static var snapshot: ClientSnapshot { client?.snapshot ?? ClientSnapshot() }
    public static var ready: SDKOperation? { client?.ready }
    public static var completion: SDKOperation? { client?.completion }
    public static var lastError: String? { client?.lastError }
    public static func getUserPseudoID() -> String? { snapshot.userPseudoID }
    public static func getDeviceModel() -> String? { snapshot.deviceModel }
    public static func getCountry() -> String { snapshot.country }
    public static func getFirstOpenTimestamp() -> Int64 { snapshot.firstOpenTimestamp }

    @discardableResult
    public static func record(_ name: String, fields: [String: JSONValue] = [:]) throws -> SDKOperation {
        try requireClient().track(name, fields: fields)
    }
    @discardableResult
    public static func setUserProperties(_ fields: [String: JSONValue]) throws -> SDKOperation { try requireClient().setUserProperties(fields) }
    @discardableResult
    public static func persist() throws -> SDKOperation { try requireClient().persist() }
    @discardableResult
    public static func flush() throws -> SDKOperation { try requireClient().flush() }
    @discardableResult
    public static func refreshDeviceProperties() throws -> SDKOperation { try requireClient().refreshDeviceProperties() }
    @discardableResult
    public static func addVariants(_ values: [String]) throws -> SDKOperation { try requireClient().addVariants(values) }
    @discardableResult
    public static func removeVariants(_ values: [String]) throws -> SDKOperation { try requireClient().removeVariants(values) }
    @discardableResult
    public static func addSegments(_ values: [String]) throws -> SDKOperation { try requireClient().addSegments(values) }
    @discardableResult
    public static func removeSegments(_ values: [String]) throws -> SDKOperation { try requireClient().removeSegments(values) }

    public static func close() { lock.withLock { tracker?.close() } }

    private static func requireClient() throws -> EventClient {
        guard let client else { throw SDKError.notInitialized }
        return client
    }
}
