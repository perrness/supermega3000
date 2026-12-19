// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AgentWorkspace",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.3.0"),
        .package(url: "https://github.com/Lakr233/libghostty-spm.git", exact: "2.2.2026121401"),
    ],
    targets: [
        .target(name: "AgentWorkspaceUpdate"),
        .executableTarget(name: "AgentWorkspaceUpdateInstaller", dependencies: ["AgentWorkspaceUpdate"]),
        .executableTarget(
            name: "AgentWorkspace",
            dependencies: [
                "Yams",
                "AgentWorkspaceUpdate",
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
            ],
            resources: [
                .copy("Resources/AppIcon.icns"),
                .copy("Resources/Shell"),
                .copy("Resources/Themes"),
                .copy("Resources/tmux.conf"),
                .copy("Resources/Workflows"),
            ]
        ),
        .testTarget(name: "AgentWorkspaceTests", dependencies: ["AgentWorkspace"]),
        .testTarget(name: "AgentWorkspaceUpdateTests", dependencies: ["AgentWorkspaceUpdate"]),
    ]
)
