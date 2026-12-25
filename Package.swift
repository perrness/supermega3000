// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AgentWorkspace",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.4.1"),
        .package(url: "https://github.com/Lakr233/libghostty-spm.git", exact: "2.2.2026121401"),
        .package(url: "https://github.com/tree-sitter/tree-sitter.git", exact: "0.25.10"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-java.git", exact: "0.23.5"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-c-sharp.git", exact: "0.25.0"),
        .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-kotlin.git", exact: "1.1.0"),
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
                .product(name: "TreeSitter", package: "tree-sitter"),
                .product(name: "TreeSitterJava", package: "tree-sitter-java"),
                .product(name: "TreeSitterCSharp", package: "tree-sitter-c-sharp"),
                .product(name: "TreeSitterKotlin", package: "tree-sitter-kotlin"),
            ],
            resources: [
                .copy("Resources/AppIcon.icns"),
                .copy("Resources/PhaseContract"),
                .copy("Resources/Shell"),
                .copy("Resources/Themes"),
                .copy("Resources/tmux.conf"),
                .copy("Resources/Workflows"),
            ]
        ),
        .testTarget(
            name: "AgentWorkspaceTests", dependencies: ["AgentWorkspace"],
            resources: [
                .copy("Fixtures/Codex"), .copy("Fixtures/ProjectAudit"), .copy("Fixtures/Verification"),
                .copy("Fixtures/LibraryUpstream"), .copy("Fixtures/PhaseContract"),
            ]),
        .testTarget(name: "AgentWorkspaceUpdateTests", dependencies: ["AgentWorkspaceUpdate"]),
    ]
)
