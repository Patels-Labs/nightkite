// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// The iPhone app's model and screens. It builds for macOS too, so the screens can be rendered and checked against
// the design on a Mac (`swift run PhoneRender`), and the model tested without a phone.
let package = Package(
    name: "Phone",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [.library(name: "Phone", targets: ["Phone"])],
    dependencies: [.package(path: "../Shuttle")],
    targets: [
        .target(name: "Phone", dependencies: ["Shuttle", .product(name: "Kite", package: "Shuttle")]),
        .executableTarget(name: "PhoneRender", dependencies: ["Phone"]),
        .testTarget(name: "PhoneTests", dependencies: ["Phone"]),
    ],
    swiftLanguageModes: [.v6]
)
