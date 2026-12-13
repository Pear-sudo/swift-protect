// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "WorkspaceProtector",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "swift-protect", targets: ["WorkspaceProtector"])],
    dependencies: [
        .package(url: "https://github.com/swiftlang/indexstore-db.git",
                 revision: "64aa0b26913249c4e7c21d351a215fba02702003"),
        .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "604.0.0"),
    ],
    targets: [
        .executableTarget(name: "WorkspaceProtector", dependencies: [
            .product(name: "IndexStore", package: "indexstore-db"),
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftParser", package: "swift-syntax"),
        ]),
        .testTarget(name: "WorkspaceProtectorTests", dependencies: ["WorkspaceProtector"]),
    ]
)
