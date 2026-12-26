// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "CameraKit",
    platforms: [.iOS("18.0")],
    products: [.library(name: "CameraKit", targets: ["CameraKit"])],
    targets: [
        .target(name: "CameraKit"),
        .testTarget(name: "CameraKitTests", dependencies: ["CameraKit"])
    ]
)
