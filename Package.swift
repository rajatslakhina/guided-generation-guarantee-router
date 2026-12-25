// swift-tools-version: 6.0
import PackageDescription

// Platforms are exactly the ones CI builds: macOS (swift build + swift test, debug and release)
// and iOS Simulator (xcodebuild). The library has no app or executable target; the runnable demo
// lives in its own repository (guided-generation-guarantee-router-demo-app).
let package = Package(
    name: "GuaranteeRouter",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "GuaranteeRouter", targets: ["GuaranteeRouter"]),
    ],
    targets: [
        .target(name: "GuaranteeRouter"),
        .testTarget(name: "GuaranteeRouterTests", dependencies: ["GuaranteeRouter"]),
    ]
)
