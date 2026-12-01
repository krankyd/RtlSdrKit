// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RtlSdrKit",
    platforms: [.macOS(.v13)],
    products: [.library(name: "RtlSdrKit", targets: ["RtlSdrKit"])],
    targets: [
        .target(name: "RtlSdrKit"),
        .testTarget(name: "RtlSdrKitTests", dependencies: ["RtlSdrKit"]),
    ]
)
