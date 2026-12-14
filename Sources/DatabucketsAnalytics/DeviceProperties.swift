import Foundation
import CoreFoundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Darwin)
import Darwin
#endif

struct EventTime: Sendable {
    var utc: Int64
    var monotonic: TimeInterval
    static func now() -> EventTime {
        EventTime(utc: Int64(Date().timeIntervalSince1970 * 1000), monotonic: Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000)
    }
}

enum DeviceProperties {
    /// UIKit values are captured on the main thread; no device lookup occurs in getters.
    static func capture(bundleInfo: [String: Any]? = Bundle.main.infoDictionary,
                        languages: [String] = Locale.preferredLanguages) throws -> [String: JSONValue] {
        #if canImport(UIKit)
        guard Thread.isMainThread else { throw SDKError.invalidInput("Capture UIKit metadata on the main thread") }
        #endif
        var fields: [String: JSONValue] = [
            "app_id": (bundleInfo?["CFBundleIdentifier"] as? String).map(JSONValue.string) ?? .null,
            "app_version": (bundleInfo?["CFBundleShortVersionString"] as? String).map(JSONValue.string) ?? .null,
            "device.user_default_language": languages.first.map { .string($0.lowercased().replacingOccurrences(of: "_", with: "-")) } ?? .null,
            "device.time_zone_offset_seconds": .integer(Int64(TimeZone.current.secondsFromGMT()))
        ]
        #if canImport(UIKit)
        let device = UIDevice.current
        var info = utsname()
        let machineCapacity = MemoryLayout.size(ofValue: info.machine)
        let machine = uname(&info) == 0 ? withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: machineCapacity) { String(validatingUTF8: $0) }
        } : nil
        let model = machine ?? device.model
        fields["device.category"] = .string(device.userInterfaceIdiom == .pad ? "tablet" : "mobile")
        fields["device.mobile_brand_name"] = "Apple"
        fields["device.mobile_model_name"] = .string(model)
        fields["device.mobile_marketing_name"] = .string(model)
        fields["device.mobile_os_hardware_model"] = .string(model)
        fields["device.operating_system"] = "iOS"
        fields["device.operating_system_version"] = .string("iOS \(device.systemVersion)")
        #endif
        return fields
    }

    /// Read the existing Documents directory before creating SDK storage. Unknown stays unknown.
    static func installationTime(now: Int64) -> Int64 {
        #if os(iOS)
        return installationTime(now: now, documents: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        #else
        return -1
        #endif
    }

    static func installationTime(now: Int64, documents: URL?) -> Int64 {
        guard let url = documents,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attrs[.creationDate] as? Date else { return -1 }
        let milliseconds = date.timeIntervalSince1970 * 1000
        guard milliseconds.isFinite, milliseconds > 0, milliseconds <= Double(now) else { return -1 }
        let installed = Int64(milliseconds)
        return installed < now - 172_800_000 ? installed : now
    }
}

struct LegacyState {
    var userID: String?
    var sessionNumber: Int64 = 0
    var firstOpen: Int64?

    static func read(defaults: UserDefaults = .standard) -> LegacyState {
        var state = LegacyState()
        if let id = defaults.object(forKey: "com.databuckets.user_pseudo_id") as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { state.userID = id }
        state.sessionNumber = positiveInteger(defaults.object(forKey: "com.databuckets.session_number")) ?? 0
        for key in ["com.databuckets.first_seen_ms", "com.databuckets.rt2_anchor_ms"] {
            if let timestamp = positiveInteger(defaults.object(forKey: key)), timestamp <= 253402300799999 {
                state.firstOpen = timestamp; break
            }
        }
        return state
    }

    private static func positiveInteger(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let integer = Int64(number.stringValue), integer > 0, integer < Int64.max else { return nil }
        return integer
    }
}
