// swift-tools-version: 5.10
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "Qonversion",
    platforms: [
        .iOS(.v15), .watchOS(.v8), .macOS(.v12), .tvOS(.v15), .visionOS(.v1)
    ],
    products: [
        .library(
            name: "Qonversion",
            targets: ["Qonversion", "QonversionIDFA"]),
        .library(
            name: "QonversionNoIdfa",
            targets: ["Qonversion"]),
    ],
    targets: [
        .target(
            name: "Qonversion",
            path: "Sources",
            exclude: ["QonversionIDFA"],
            resources: [
                .copy("PrivacyInfo.xcprivacy")
            ],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]),
        .target(
            name: "QonversionIDFA",
            path: "Sources/QonversionIDFA"),
        .testTarget(
            name: "QonversionUnitTests",
            dependencies: ["Qonversion"],
            path: "Tests/QonversionUnitTests",
            resources: [
                .copy("Resources/Qonversion.storekit")
            ]),
        // Talks to a REAL backend over a real socket; every test skips itself
        // unless QON_CONTRACT_BASE_URL points at one, so an ordinary
        // `swift test` stays offline.
        .testTarget(
            name: "QonversionContractTests",
            dependencies: ["Qonversion"],
            path: "Tests/QonversionContractTests"),
    ]
)
