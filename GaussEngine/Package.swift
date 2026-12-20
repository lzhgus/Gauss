// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GaussEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GaussEngine", targets: ["GaussEngine"]),
        .executable(name: "gauss", targets: ["GaussCLI"]),
    ],
    targets: [
        .target(
            name: "GaussEngine",
            resources: [.process("Resources")]
        ),
        .executableTarget(
            name: "GaussCLI",
            dependencies: ["GaussEngine"]
        ),
        .testTarget(
            name: "GaussEngineTests",
            dependencies: ["GaussEngine"]
        ),
    ]
)
