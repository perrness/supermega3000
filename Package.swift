// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentWorkspace",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.3.0")
    ],
    targets: [
        .executableTarget(
            name: "AgentWorkspace",
            dependencies: ["Yams"],
            resources: [
                .copy("Resources/Terminal"),
                .copy("Resources/Themes"),
                .copy("Resources/tmux.conf"),
                .copy("Resources/Workflows"),
            ]
        ),
        .testTarget(name: "AgentWorkspaceTests", dependencies: ["AgentWorkspace"]),
    ]
)
