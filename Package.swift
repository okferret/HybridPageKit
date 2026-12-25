// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HybridPageKit",
    platforms: [.iOS(.v15), .macCatalyst(.v15)],
    products: [.library(name: "HybridPageKit", targets: ["HybridPageKit"])],
    targets: [
        .target(name: "HybridPageKit"),
        .testTarget(name: "HybridPageKitTests", dependencies: ["HybridPageKit"])
    ]
)
