# Databuckets Event Tracker — iOS SDK

[English](README_FOR_CUSTOMER.MD) | [Tiếng Việt](README_FOR_CUSTOMER.vi.MD)

Native Swift SDK for sending events from iOS apps to Databuckets.

## Installation

Requirements:

- iOS 13+
- Xcode 15+ (Swift 5.9+)
- A Databuckets API key and ingestion URL

Extract the SDK ZIP. In Xcode, select **File → Add Package Dependencies… → Add Local…**, then choose the extracted folder containing `Package.swift`.

Add the `DatabucketsAnalytics` product to your app target.

## Quick Start

Initialize the SDK once when the app launches. Initialization must run on the main thread.

For a SwiftUI app:

```swift
import SwiftUI
import UIKit
import DatabucketsAnalytics

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        do {
            try DatabucketsTracker.initialize(
                endpoint: URL(string: "YOUR_INGESTION_URL")!,
                apiKey: "YOUR_API_KEY",
                initialUserProperties: [
                    "user_pseudo_id": "player_123",
                    "subscription_plan": "free"
                ]
            )
        } catch {
            print("Databuckets initialization failed:", error)
        }

        return true
    }
}

@main
struct MyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
```

`initialUserProperties` is optional. These properties are persisted and added to future events. Use it to provide known user data, such as a customer ID or subscription plan, during initialization.

Send an event from anywhere after initialization:

```swift
try DatabucketsTracker.record("app_opened")
```

The SDK automatically stores and sends accepted events. Your app does not need to call `persist()` or `flush()`.

## Track Events

Add custom fields with `fields`:

```swift
let productID = "sku_123"
let price = 19.99

try DatabucketsTracker.record("product_viewed", fields: [
    "product_id": .string(productID),
    "product_price": .double(price),
    "tags": ["ios", "premium"]
])
```

Supported values are strings, finite numbers, booleans, `null`, arrays, and nested objects. Literal values can be written directly:

```swift
try DatabucketsTracker.record("level_completed", fields: [
    "level": 12,
    "score": 9500,
    "won": true,
    "reward": nil
])
```

`record()` is thread-safe and does not perform disk or network I/O on the calling thread. It throws when the SDK has not been initialized or the input cannot be accepted.

Treat the auto-collected field names below as reserved.

## User Identity

The SDK automatically generates and persists a user ID in the format `db-<UUID>`.

Provide your own ID during initialization:

```swift
try DatabucketsTracker.initialize(
    endpoint: URL(string: "YOUR_INGESTION_URL")!,
    apiKey: "YOUR_API_KEY",
    initialUserProperties: ["user_pseudo_id": "player_123"]
)
```

Or update it later:

```swift
try DatabucketsTracker.setUserProperties([
    "user_pseudo_id": "player_123"
])

let userID = DatabucketsTracker.getUserPseudoID()
```

## User Properties

Pass user properties through `initialUserProperties` when initializing the SDK, as shown above. Update or add properties later with `setUserProperties()`:

```swift
try DatabucketsTracker.setUserProperties([
    "subscription_plan": "pro",
    "interests": ["gaming", "music"]
])
```

Manage realtime variants and segments:

```swift
try DatabucketsTracker.addVariants(["experiment-a"])
try DatabucketsTracker.removeVariants(["experiment-a"])

try DatabucketsTracker.addSegments(["paid"])
try DatabucketsTracker.removeSegments(["paid"])
```

Values are unique and case-sensitive.

## Auto-Collected Fields

### Core

| Field | Value |
|---|---|
| `_ts` | Event timestamp in Unix milliseconds |
| `event_name` | Event name |
| `user_pseudo_id` | Generated or custom user ID |
| `sdk_ver`, `sdk_ver_num` | SDK version (`1.0.2`, `102`) |
| `platform`, `app_platform` | `"ios"` |
| `session_id`, `session_number` | Current session identity and sequence number |
| `engagement_time_msec` | Foreground engagement time in milliseconds |

### Time and Retention

| Field | Value |
|---|---|
| `install_day`, `event_date` | Date as `YYYYMMDD` in UTC |
| `retention_day` | UTC calendar-day boundaries since the installation anchor |
| `retention_hour`, `retention_minute` | Complete elapsed hours and minutes since the installation anchor |
| `event_local_day_of_week` | Local weekday, such as `1 - Monday` |
| `event_local_hour`, `event_local_hour_minute` | Local event time |

### App and Device

| Field | Example value |
|---|---|
| `app_id` | App bundle identifier |
| `app_version` | App version |
| `device.category` | `"mobile"` or `"tablet"` |
| `device.mobile_brand_name` | `"Apple"` |
| `device.mobile_model_name` | Device model identifier |
| `device.operating_system` | `"iOS"` |
| `device.operating_system_version` | iOS version |
| `device.user_default_language` | `"en-us"` |
| `device.time_zone_offset_seconds` | `25200` |

Unavailable metadata is sent as JSON `null`.

### Country

| Field | Value |
|---|---|
| `country` | Customer-defined country property, or `"__"` by default |
| `geo.country` | Installation country resolved by Databuckets |

Read the resolved installation country:

```swift
let country = DatabucketsTracker.getCountry()
```

The result is `"__"` until a country is available.

## Automatic Events

The SDK automatically tracks app lifecycle and session events:

- `first_open`
- `session_start`
- `session_end`
- `app_focus_start`
- `app_focus_end`

## Privacy

The package includes an Apple privacy manifest. Your app must still disclose the custom data it sends through event fields and user properties.
