// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Herd",
    platforms: [.macOS(.v15)],
    targets: [
        .target(
            name: "HerdHelperKit",
            path: "Sources/HerdHelperKit"
        ),
        .target(
            name: "HerdMCPKit",
            path: "Sources/HerdMCPKit"
        ),
        .executableTarget(
            name: "herd-mcp",
            dependencies: ["HerdMCPKit"],
            path: "Sources/HerdMCP"
        ),
        .executableTarget(
            name: "Herd",
            dependencies: ["HerdHelperKit", "HerdMCPKit"],
            path: "Sources/Herd",
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        .executableTarget(
            name: "HerdHelper",
            dependencies: ["HerdHelperKit"],
            path: "Sources/HerdHelper"
        ),
        .testTarget(
            name: "HerdTests",
            dependencies: ["Herd", "HerdHelperKit", "HerdMCPKit", "herd-mcp"],
            path: "Tests/HerdTests"
        ),
    ]
)
