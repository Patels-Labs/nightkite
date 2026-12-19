// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

let package = Package(
    name: "Shuttle",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "Shuttle", targets: ["Shuttle"]),
        .library(name: "Kite", targets: ["Kite"]),  // the openings' kite, the same on the Mac and the iPhone
    ],
    targets: [
        .target(name: "Shuttle"),
        .target(name: "Kite"),
        .testTarget(name: "ShuttleTests", dependencies: ["Shuttle"]),
        .testTarget(name: "KiteTests", dependencies: ["Kite"]),
    ]
)
