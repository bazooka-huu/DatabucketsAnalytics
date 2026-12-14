# Databuckets Event Tracker — iOS SDK

[English](README_FOR_CUSTOMER.MD) | [Tiếng Việt](README_FOR_CUSTOMER.vi.MD)

SDK Swift native để gửi event từ ứng dụng iOS lên Databuckets.

## Cài đặt

Yêu cầu:

- iOS 13+
- Xcode 15+ (Swift 5.9+)
- Databuckets API key và ingestion URL

Giải nén file ZIP của SDK. Trong Xcode, chọn **File → Add Package Dependencies… → Add Local…**, sau đó chọn thư mục đã giải nén có chứa `Package.swift`.

Thêm product `DatabucketsAnalytics` vào app target.

## Bắt đầu nhanh

Khởi tạo SDK một lần khi app được mở. Việc khởi tạo phải chạy trên main thread.

Với SwiftUI app:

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

`initialUserProperties` là tham số không bắt buộc. Các properties này được lưu lại và thêm vào những event về sau. Có thể dùng nó để truyền thông tin đã biết về user, chẳng hạn customer ID hoặc subscription plan, ngay khi khởi tạo SDK.

Gửi event ở bất kỳ đâu sau khi SDK đã được khởi tạo:

```swift
try DatabucketsTracker.record("app_opened")
```

SDK tự động lưu và gửi các event đã nhận. App không cần gọi `persist()` hoặc `flush()`.

## Gửi Event

Thêm custom field bằng `fields`:

```swift
let productID = "sku_123"
let price = 19.99

try DatabucketsTracker.record("product_viewed", fields: [
    "product_id": .string(productID),
    "product_price": .double(price),
    "tags": ["ios", "premium"]
])
```

Các value được hỗ trợ gồm string, số hữu hạn, boolean, `null`, array và object lồng nhau. Có thể viết trực tiếp các literal value:

```swift
try DatabucketsTracker.record("level_completed", fields: [
    "level": 12,
    "score": 9500,
    "won": true,
    "reward": nil
])
```

`record()` thread-safe và không thực hiện disk hoặc network I/O trên thread gọi hàm. Hàm sẽ throw nếu SDK chưa được khởi tạo hoặc input không thể được tiếp nhận.

Không sử dụng các field tự động thu thập bên dưới làm custom field.

## User Identity

SDK tự sinh và lưu một user ID theo format `db-<UUID>`.

Truyền custom ID khi khởi tạo:

```swift
try DatabucketsTracker.initialize(
    endpoint: URL(string: "YOUR_INGESTION_URL")!,
    apiKey: "YOUR_API_KEY",
    initialUserProperties: ["user_pseudo_id": "player_123"]
)
```

Hoặc cập nhật sau:

```swift
try DatabucketsTracker.setUserProperties([
    "user_pseudo_id": "player_123"
])

let userID = DatabucketsTracker.getUserPseudoID()
```

## User Properties

Truyền user properties qua `initialUserProperties` khi khởi tạo SDK như ví dụ bên trên. Cập nhật hoặc thêm properties sau đó bằng `setUserProperties()`:

```swift
try DatabucketsTracker.setUserProperties([
    "subscription_plan": "pro",
    "interests": ["gaming", "music"]
])
```

Quản lý realtime variants và segments:

```swift
try DatabucketsTracker.addVariants(["experiment-a"])
try DatabucketsTracker.removeVariants(["experiment-a"])

try DatabucketsTracker.addSegments(["paid"])
try DatabucketsTracker.removeSegments(["paid"])
```

Các value là duy nhất và phân biệt chữ hoa/thường.

## Fields tự động thu thập

### Core

| Field | Giá trị |
|---|---|
| `_ts` | Thời điểm event được track, dạng Unix milliseconds |
| `event_name` | Tên event |
| `user_pseudo_id` | User ID tự sinh hoặc custom |
| `sdk_ver`, `sdk_ver_num` | Version SDK (`1.0.2`, `102`) |
| `platform`, `app_platform` | `"ios"` |
| `session_id`, `session_number` | Định danh và số thứ tự session hiện tại |
| `engagement_time_msec` | Thời gian foreground engagement, tính bằng milliseconds |

### Time và Retention

| Field | Giá trị |
|---|---|
| `install_day`, `event_date` | Ngày dạng `YYYYMMDD` theo UTC |
| `retention_day` | Số lần qua mốc 00:00 UTC kể từ installation anchor |
| `retention_hour`, `retention_minute` | Số giờ và phút trọn vẹn đã qua từ installation anchor |
| `event_local_day_of_week` | Thứ tại local time, ví dụ `1 - Monday` |
| `event_local_hour`, `event_local_hour_minute` | Thời gian event theo local time |

### App và Device

| Field | Ví dụ |
|---|---|
| `app_id` | Bundle identifier của app |
| `app_version` | Version của app |
| `device.category` | `"mobile"` hoặc `"tablet"` |
| `device.mobile_brand_name` | `"Apple"` |
| `device.mobile_model_name` | Device model identifier |
| `device.operating_system` | `"iOS"` |
| `device.operating_system_version` | Phiên bản iOS |
| `device.user_default_language` | `"vi-vn"` |
| `device.time_zone_offset_seconds` | `25200` |

Metadata không lấy được sẽ có giá trị JSON `null`.

### Country

| Field | Giá trị |
|---|---|
| `country` | Country property do khách hàng cung cấp, mặc định là `"__"` |
| `geo.country` | Country của installation được Databuckets resolve |

Đọc country của installation:

```swift
let country = DatabucketsTracker.getCountry()
```

Kết quả là `"__"` cho tới khi country sẵn sàng.

## Event tự động

SDK tự động track các event về app lifecycle và session:

- `first_open`
- `session_start`
- `session_end`
- `app_focus_start`
- `app_focus_end`

## Privacy

Package đã bao gồm Apple privacy manifest. App vẫn cần khai báo các custom data được gửi qua event fields và user properties.
