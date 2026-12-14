// Add this file to a new iOS 14+ SwiftUI app and add the local DatabucketsAnalytics package.
// Replace the endpoint and key with your app's configuration before running.
import SwiftUI
import DatabucketsAnalytics

final class AnalyticsAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        do {
            let client = try DatabucketsTracker.initialize(
                endpoint: URL(string: "https://events.example.com/push")!,
                apiKey: "YOUR_API_KEY",
                initialUserProperties: ["plan": "free"]
            )
            client.ready.observe { result in
                if case .failure(let error) = result { print("Analytics initialization failed:", error) }
            }
        } catch { print("Analytics configuration failed:", error) }
        return true
    }
}

@main
struct AnalyticsExampleApp: App {
    @UIApplicationDelegateAdaptor(AnalyticsAppDelegate.self) private var delegate
    @State private var status = "Ready to record"

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 20) {
                Text("Databuckets Analytics")
                Text(status)
                Button("Complete level") {
                    do {
                        try DatabucketsTracker.record("level_completed", fields: ["level": 1, "score": 9500])
                        try DatabucketsTracker.persist().observe { result in
                            switch result {
                            case .success: status = "Event saved"
                            case .failure(let error): status = error.localizedDescription
                            }
                        }
                    } catch { status = error.localizedDescription }
                }
            }.padding()
        }
    }
}
