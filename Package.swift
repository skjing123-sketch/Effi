// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Effi",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "EffiCore", targets: ["EffiCore"]),
        .executable(name: "Effi", targets: ["EffiMac"])
    ],
    targets: [
        .target(name: "EffiCore"),
        .executableTarget(name: "EffiMac", dependencies: ["EffiCore"]),
        .testTarget(name: "EffiCoreTests", dependencies: ["EffiCore"]),
        .testTarget(name: "EffiMacTests", dependencies: ["EffiMac", "EffiCore"])
    ]
)
