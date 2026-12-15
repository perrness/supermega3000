// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentWorkspace",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "AgentWorkspace",
            resources: [
                .copy("Resources/Terminal"),
                .copy("Resources/tmux.conf"),
            ]
        ),
        .testTarget(name: "AgentWorkspaceTests", dependencies: ["AgentWorkspace"]),
    ]
)
