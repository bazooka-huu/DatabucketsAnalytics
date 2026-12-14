// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DatabucketsAnalytics",
    platforms: [.iOS(.v13), .macOS(.v12)],
    products: [.library(name: "DatabucketsAnalytics", targets: ["DatabucketsAnalytics"])],
    targets: [
        .target(name: "DatabucketsAnalytics", resources: [.copy("Resources/PrivacyInfo.xcprivacy")]),
        .testTarget(name: "DatabucketsAnalyticsTests", dependencies: ["DatabucketsAnalytics"])
    ]
)
