// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "NotifyKit",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "NotifyKit", targets: ["NotifyKit"])],
    targets: [
        .target(name: "NotifyKit", resources: [.copy("PrivacyInfo.xcprivacy")]),
        .testTarget(name: "NotifyKitTests", dependencies: ["NotifyKit"])
    ],
    swiftLanguageModes: [.v5]
)
