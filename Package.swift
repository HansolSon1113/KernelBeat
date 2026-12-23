// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "KernelBeat",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "KBProtocol", targets: ["KBProtocol"]),
        .executable(name: "kbeatd", targets: ["kbeatd"]),
        .executable(name: "kbeat", targets: ["kbeat"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.12.1"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk", from: "1.0.0"),
    ],
    targets: [
        .target(name: "KBProtocol"),
        .target(
            name: "KBCore",
            dependencies: ["KBProtocol", .product(name: "GRDB", package: "GRDB.swift")],
            resources: [.embedInCode("Resources/kb_runtime.py"), .embedInCode("Resources/colab_adapter.py")]
        ),
        .executableTarget(name: "kbeatd", dependencies: ["KBCore"]),
        .executableTarget(
            name: "kbeat",
            dependencies: ["KBProtocol", .product(name: "MCP", package: "swift-sdk")]
        ),
        .testTarget(name: "KBCoreTests", dependencies: ["KBCore"]),
    ]
)
