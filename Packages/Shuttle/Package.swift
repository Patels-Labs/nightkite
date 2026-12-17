// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Shuttle",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [.library(name: "Shuttle", targets: ["Shuttle"])],
    targets: [
        .target(name: "Shuttle"),
        .testTarget(name: "ShuttleTests", dependencies: ["Shuttle"]),
    ]
)
