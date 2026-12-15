// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MemLane",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MemLaneCore", targets: ["MemLaneCore"]),
        .executable(name: "MemLaneApp", targets: ["MemLaneApp"]),
        .executable(name: "memlane", targets: ["MemLaneCLI"])
    ],
    targets: [
        .target(
            name: "MemLaneCore",
            dependencies: [],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "MemLaneApp",
            dependencies: ["MemLaneCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "MemLaneCLI",
            dependencies: ["MemLaneCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "MemLaneCoreTests",
            dependencies: ["MemLaneCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
