import Foundation

public enum SDKError: Error, LocalizedError, Equatable {
    case invalidInput(String), queueFull, closed, storage(String), disabled, notInitialized
    public var errorDescription: String? {
        switch self {
        case .invalidInput(let text), .storage(let text): return text
        case .queueFull: return "The pending operation queue is full"
        case .closed: return "The analytics client is closed"
        case .disabled: return "Analytics disabled by HTTP 410"
        case .notInitialized: return "Initialize DatabucketsTracker before use"
        }
    }
}

public enum SDKInfo {
    public static let version = "1.0.2"
    public static let versionNumber = 102
}

public struct EventOptions: Sendable {
    public var endpoint: URL
    public var apiKey: String
    public var storageDirectory: URL?
    public var initialUserProperties: [String: JSONValue] = [:]
    public var maxBatchEvents = 100
    public var maxBatchBytes = 256 * 1024
    public var maxDiskBytes = 64 * 1024 * 1024
    public var maxDiskFiles = 4096
    public var maxUserPropertiesBytes = 64 * 1024
    public var maxPendingOperations = 1024
    public var maxPendingBytes = 4 * 1024 * 1024
    public var flushInterval: TimeInterval = 1
    public var initialRetryDelay: TimeInterval = 2
    public var maxRetryDelay: TimeInterval = 60
    public var requestTimeout: TimeInterval = 15

    public init(endpoint: URL, apiKey: String) {
        self.endpoint = endpoint
        self.apiKey = apiKey
    }

    func validated() throws -> EventOptions {
        guard let c = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == "https", !(c.host ?? "").isEmpty,
              c.percentEncodedPath == "/push", c.user == nil, c.password == nil, c.fragment == nil else {
            throw SDKError.invalidInput("Endpoint must be an absolute HTTPS /push URL")
        }
        guard !apiKey.trimmingCharacters(in: .whitespaces).isEmpty,
              apiKey.unicodeScalars.allSatisfy({ (32...126).contains($0.value) }) else {
            throw SDKError.invalidInput("API key must contain printable ASCII and cannot be blank")
        }
        guard maxBatchEvents > 0, (3...JSONFields.maximumBytes).contains(maxBatchBytes),
              maxDiskBytes >= maxBatchBytes, (1...65536).contains(maxDiskFiles),
              (2...JSONFields.maximumBytes).contains(maxUserPropertiesBytes),
              maxPendingOperations > 0, maxPendingBytes >= maxBatchBytes,
              // Avoid sub-nanosecond busy timers and deadlines that become DispatchTime.distantFuture.
              [flushInterval, initialRetryDelay, maxRetryDelay, requestTimeout].allSatisfy({ (0.001...86400).contains($0) }),
              maxRetryDelay >= initialRetryDelay, storageDirectory == nil || storageDirectory!.isFileURL else {
            throw SDKError.invalidInput("Invalid batch, disk, pending work, or timing limits")
        }
        _ = try JSONFields.capture(initialUserProperties, limit: maxUserPropertiesBytes)
        return self
    }

    var requestURL: URL {
        var c = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        var items = (c.queryItems ?? []).filter { $0.name.lowercased() != "resolve_country" }
        items.append(URLQueryItem(name: "resolve_country", value: "true"))
        c.queryItems = items
        return c.url!
    }

    var resolvedDirectory: URL {
        if let storageDirectory { return storageDirectory.standardizedFileURL }
        // Stable FNV-1a partition; credentials are never written into paths.
        let hash = endpoint.absoluteString.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return root.appendingPathComponent("Databuckets/" + String(hash, radix: 16), isDirectory: true)
    }
}
