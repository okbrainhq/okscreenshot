// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "OKScreenshot",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "OKScreenshot", targets: ["OKScreenshot"])
    ],
    targets: [
        .executableTarget(
            name: "OKScreenshot",
            path: "Sources/OKScreenshot"
        )
    ]
)
