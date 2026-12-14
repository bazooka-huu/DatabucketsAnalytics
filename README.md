# Databuckets iOS SDK

A native Swift analytics SDK that sends bounded NDJSON batches to the HTTPS `/push` API. Targets **iOS 13+**, uses a **Swift 5.9** package manifest, and is validated with **Xcode 16.4**. There are no third-party dependencies. The macOS target exists to run the storage, processor, and networking tests; device metadata and lifecycle integration target iOS.

## Changes in 1.0.2

Device model, language, operating system version, event local time, and variant and segment helpers follow Unity SDK 4.0.4 on iOS. Events report `sdk_ver = "1.0.2"` and `sdk_ver_num = 102`.

## Changes in 1.0.1

`retention_day` counts UTC calendar-day boundaries from first open instead of complete elapsed 24-hour periods. `retention_hour` and `retention_minute` count complete elapsed hours and minutes.

See [CHANGELOG.md](CHANGELOG.md) for release notes.

## Install

If you received a ZIP, extract it first. In Xcode, use **File → Add Package Dependencies → Add Local** and select the extracted SDK directory containing `Package.swift`. Add the `DatabucketsAnalytics` product to your application target. Keep the SDK directory alongside your app so the local package remains available to your team and CI. A repository checkout can be added in the same way.

Open `Package.swift` to browse and build the SDK. `Examples/SwiftUIExample.swift` is a complete small integration example you can add to a new iOS app.

## Start and record

Initialize on the main thread, usually in your app delegate. Recording and property updates are thread-safe. The default tracker observes the application lifecycle and sends automatically.

```swift
import DatabucketsAnalytics

let client = try DatabucketsTracker.initialize(
    endpoint: URL(string: "https://events.example.com/push")!,
    apiKey: "YOUR_API_KEY",
    initialUserProperties: ["plan": "free"]
)

try DatabucketsTracker.record("level_completed", fields: [
    "level": 12,
    "score": 9500,
    "won": true,
    "items": ["coin", "key"]
])

try DatabucketsTracker.setUserProperties(["plan": "premium"])
try DatabucketsTracker.addVariants(["onboarding-b"])
try DatabucketsTracker.addSegments(["returning-player"])
```

Fields use `JSONValue`, a recursive Swift value type. Strings, numbers, booleans, nulls, arrays, and objects support literal syntax. For variables, use cases such as `.string(playerName)`, `.integer(Int64(score))`, `.double(price)`, and `.object(nestedFields)`. Inputs are copied by value and validated before admission. Nonfinite numbers, more than 1,024 top-level fields, nesting deeper than 32 levels, and oversized input are rejected synchronously.

The API key must be nonblank printable ASCII. The endpoint must have HTTPS, a host, exactly `/push` as its path, and no user information or fragment. Other query parameters are preserved; `resolve_country=true` is added exactly once. API keys are not written to SDK storage or logs.

## Know what completed

Operations expose both Swift concurrency and callback interfaces:

```swift
Task {
    do {
        try await client.ready.value
        try await client.track("checkout", fields: ["value": 12.50]).value
        try await client.persist().value
    } catch {
        print("Analytics operation failed:", error)
    }
}

try client.persist().observe { result in
    // Runs asynchronously on the main queue by default.
    if case .failure(let error) = result { print(error) }
}
```

| Signal | Meaning |
| --- | --- |
| `track` / `record` returns | Input capture and bounded FIFO submission succeeded. |
| `ready.value` succeeds | Storage, identity, properties, and startup initialization completed. A full queue can defer automatic startup events; check `lastError`. |
| Track operation succeeds | The processor accepted the event. Main-thread foreground events may remain in memory. Callback-thread or suspended events have been saved. |
| `persist().value` succeeds | Earlier accepted, unattempted events were saved, subject to disk eviction. An earlier unreported operation failure is reported once by this barrier. |
| `flush()` operation succeeds | Delivery was requested. Suspension and backoff still apply. It does not await HTTP. |
| HTTP 2xx | That batch is retired; there is no per-event delivery receipt. |
| `completion.value` completes | Shutdown drained accepted commands and released storage ownership. Failure reports initialization, queued-operation, lifecycle, or final persistence errors. |

Callbacks on `SDKOperation` run asynchronously on the chosen queue. `await` does not block the main thread. Cancelling an awaiting Swift task promptly throws `CancellationError` for that waiter; it does not retract an already submitted analytics operation or cancel other observers. Completion and cancellation racing each other resolve each waiter once. `lastError` is the last observed diagnostic and remains available after later successes. If a persistence barrier itself fails, an earlier unreported operation error remains available to a later successful persistence attempt or shutdown.

`client.close()` and `DatabucketsTracker.close()` return promptly. Await `completion.value` before replacing a client for the same directory. Repeated initialization with the same endpoint, key, and directory returns the active client; initial properties are not reapplied. Change properties explicitly on the running client.

If the last client reference is released, implicit shutdown also resolves a retained `completion` operation after draining work and releasing storage. Earlier operation errors and final persistence failures are reported through that result.

## Configuration

```swift
var options = EventOptions(
    endpoint: URL(string: "https://events.example.com/push")!,
    apiKey: "YOUR_API_KEY"
)
options.maxBatchEvents = 50
options.flushInterval = 2
options.initialUserProperties = ["release_channel": "production"]
let client = try DatabucketsTracker.initialize(options: options)
```

| Option | Default | Constraint |
| --- | ---: | --- |
| `maxBatchEvents` | 100 | Positive |
| `maxBatchBytes` | 256 KiB | 3 bytes–1 MiB, includes metadata and newline |
| `maxDiskBytes` | 64 MiB | At least `maxBatchBytes` |
| `maxDiskFiles` | 4,096 | 1–65,536 |
| `maxUserPropertiesBytes` | 64 KiB | 2 bytes–1 MiB |
| `maxPendingOperations` | 1,024 | Positive; includes executing work |
| `maxPendingBytes` | 4 MiB | At least `maxBatchBytes` |
| `flushInterval` | 1 second | 0.001–86,400 seconds |
| `initialRetryDelay` | 2 seconds | 0.001–86,400 seconds |
| `maxRetryDelay` | 60 seconds | 0.001–86,400 seconds; at least initial delay |
| `requestTimeout` | 15 seconds | 0.001–86,400 seconds |
| `storageDirectory` | Endpoint-specific Application Support directory | File URL, one live owner |

Options are copied at construction. Directory leases include an in-process registry and an OS file lock. The default storage directory is excluded from backup; on iOS it uses protection available after first unlock. Quotas count pending and sending payloads. New batches evict oldest pending batches when necessary; in-flight batches and unresolved session outboxes are protected. Automatic session and focus events share this quota and can evict older caller events, especially with very small limits. A saved retry cannot evict newer data to make room for itself.

## Event fields and sessions

The wire schema follows the Unity SDK: `_ts`, `event_name`, `user_pseudo_id`, `sdk_ver`, `sdk_ver_num`, `platform`, `app_platform`, `session_id`, `session_number`, `engagement_time_msec`, `event_date`, `install_day`, `retention_day`, `retention_hour`, `retention_minute`, `event_local_day_of_week`, `event_local_hour`, and `event_local_hour_minute`.

`retention_day` counts UTC calendar-day boundaries from first open: `event_timestamp_ms / 86_400_000 - first_open_ms / 86_400_000`, using integer division. For example, first open at 23:30 UTC and an event at 00:00 UTC the following day gives `retention_day = 1`, `retention_hour = 0`, and `retention_minute = 30`. Hours and minutes count complete elapsed units; `install_day` is the first-open UTC date in `YYYYMMDD` format. Retention values are zero for events before a known first-open timestamp and null when that timestamp is unknown.

Saved user properties override ordinary event fields, including a custom `event_name`. SDK version, platform, session, and derived timing fields remain SDK-owned. Automatic events always retain their SDK-owned names. Unset `realtime_variants`, `realtime_segments`, and `realtime_personalizations` are JSON null. Variant and segment helpers keep distinct strings in insertion order; removals and changes persist atomically.

Sessions expire after 30 minutes without activity. Initialization starts or continues a session. Expired sessions emit `session_end` before the next `session_start`. Suspending or closing an expired session does not start another; new accepted activity or a resume does. Oversized events are rejected before changing sessions or consuming engagement. Foreground transitions emit `app_focus_end` and `app_focus_start`. Engagement uses a monotonic clock and excludes background time. Timing and metadata are captured once; retries keep exact bytes. The session state and its boundary outbox are saved together, so an interrupted boundary commit can finish on restart without duplicating the event.

`user_pseudo_id` is a persistent `db-<UUID>` unless a valid saved or supplied identity exists. The first-open estimate follows Unity's iOS behavior: read the existing Documents directory creation date before creating SDK directories; use that date when more than two days old, otherwise use startup time. Missing, invalid, or future installation metadata becomes `-1`, with null retention and no `first_open` event. This is a filesystem estimate, not an authoritative installation date. The first-open timestamp and pending payload share an atomic record; retirement retains the timestamp.

The native 3.0.3 iOS keys `com.databuckets.user_pseudo_id`, `com.databuckets.session_number`, `com.databuckets.first_seen_ms`, and `com.databuckets.rt2_anchor_ms` migrate from the app's UserDefaults. A migrated timestamp does not emit another first-open event. This package does not import Unity PlayerPrefs, Unity 2.x cache slots, or existing Unity queue directories; it uses its own versioned Swift storage schema.

Device metadata includes bundle ID/version, device category, language, Apple hardware model, OS/version, and timezone offset. UIKit metadata is captured on the main thread and refreshed on resume. No advertising ID or tracking framework is used. `snapshot` provides cached identity, model, country, first-open timestamp, session information, disablement state, and last error without disk or network work.

Country begins as `__`. A bounded successful response such as `COUNTRY:VN` establishes `geo.country` once and caches it across restarts; later responses do not replace it. Custom `country` values, including explicit JSON null, follow ordinary property precedence and survive restarts. The `__` default applies only when that property is absent.

## Delivery and recovery

Pending disk batches are delivered newest first, with at most one native request. Eligible foreground memory can send directly; newer buffered events still persist on their deadline while another request is running. Persistent batches transition `writing → pending → sending → retired`. Only pending batches replay after restart. Incomplete writing files are removed, unresolved sending files retire, partial trailing NDJSON records are trimmed, and conflicting committed files fail initialization with the conflicting files preserved.

Malformed pending/sending filenames fail initialization before cleanup, preserving the files and reporting the error through `ready` and `completion`. They cannot enter a delivery retry loop against a missing file.

Directory-listing errors also fail initialization before cleanup or repair. Existing files are preserved, and a partial listing cannot be accepted as an empty queue. Recreate the client after storage access recovers and `completion` finishes.

| Outcome | Action |
| --- | --- |
| Successful HTTP 2xx | Retire the batch; optionally cache country. |
| HTTP 503, including incomplete response | Preserve the exact batch, attempt persistence, and retry with exponential backoff. |
| Failure before native start | Preserve the batch and retry. |
| Known connection-setup failure with zero uploaded bytes, including cellular data restrictions, disabled roaming, or a call blocking data | Retry. |
| HTTP 410 | Stop recording/sending and persist `sdk-disabled` for this storage directory. |
| Other status, timeout, connection loss, uncertain cancellation | Retire to avoid an uncertain retransmission. |
| Persisted batch retirement or restore fails | Retry the disk transition before another request; do not resend a retired batch. |
| Confirmed memory retry cannot be saved | Keep its original bytes and retry from memory after backoff, without evicting newer files. |

The URLSession adaptation treats timeout, connection loss, and cancellation as uncertain even if its byte counter is zero. This is deliberately stricter than Unity's connection-error classification. Redirects are rejected and normal certificate validation remains enabled. No jitter, retry limit, expiry, `Retry-After`, or guaranteed eventual delivery is implemented. Continuous new traffic can delay older batches. This policy trades some loss for avoiding uncertain replay; it is not an exactly-once server guarantee.

Lifecycle suspension closes the native start gate immediately and requests a short UIKit background task for persistence. When transitions queue behind slow storage, the task remains until the latest suspension completes, or until shutdown drains accepted work after a suspension failure. The OS can still freeze or terminate execution before the save finishes. A failed lifecycle command closes the client after attempting to preserve accepted work; recreate it after `completion` finishes. Disk failures can lose unsaved memory when the process exits. Atomic writes and `fsync` support process-crash recovery, not a guarantee against power loss or hardware failure.

## Privacy manifest

The package includes a resource-bundled privacy manifest declaring app-container file metadata (`C617.1`), elapsed-time measurement (`35F9.1`), and app-owned UserDefaults migration (`CA92.1`). It describes default analytics collection and does not claim that analytics collects no data. Hosts must account for their custom event fields and server-side use in their app disclosures. See [Apple's required-reason API definitions](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons) and [privacy manifest guidance](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files).
