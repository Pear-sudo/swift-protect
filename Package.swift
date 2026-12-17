// swift-tools-version: 6.2
import CompilerPluginSupport
import PackageDescription

let package = Package(
    name: "WorkspaceProtector",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "swift-protect", targets: ["WorkspaceProtector"]),
        .library(name: "SwiftProtect", targets: ["SwiftProtect"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/indexstore-db.git",
                 revision: "64aa0b26913249c4e7c21d351a215fba02702003"),
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "603.0.0"..<"605.0.0"),
    ],
    targets: [
        .target(name: "SwiftProtect", dependencies: ["SwiftProtectPlugin"]),
        .macro(name: "SwiftProtectPlugin", dependencies: [
            .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
        ]),
        .executableTarget(name: "WorkspaceProtector", dependencies: [
            .product(name: "IndexStore", package: "indexstore-db"),
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftParser", package: "swift-syntax"),
        ]),
        .testTarget(name: "WorkspaceProtectorTests", dependencies: ["WorkspaceProtector"]),
    ]
)
