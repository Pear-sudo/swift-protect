// swift-tools-version: 6.2
import CompilerPluginSupport
import PackageDescription

let package = Package(
    name: "WorkspaceProtector",
    // Apps import only the markers. Match SwiftSyntax's deployment targets
    // so the Mac used to run the CLI does not set the app's minimum OS.
    platforms: [.macOS(.v10_15), .iOS(.v13), .tvOS(.v13), .watchOS(.v6), .macCatalyst(.v13)],
    products: [
        .executable(name: "swift-protect", targets: ["WorkspaceProtector"]),
        .library(name: "SwiftProtect", targets: ["SwiftProtect"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "603.0.0"..<"605.0.0"),
    ],
    targets: [
        .target(name: "SwiftProtect", dependencies: ["SwiftProtectPlugin"]),
        .target(name: "SwiftProtectSyntax", dependencies: [
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftParser", package: "swift-syntax"),
        ]),
        .macro(name: "SwiftProtectPlugin", dependencies: [
            "SwiftProtectSyntax",
            .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
        ]),
        // SwiftPM rejects a tagged package if even one product depends on a Git revision.
        // Only the CLI needs the two upstream targets in Vendor/IndexStore.
        .target(name: "IndexStoreCAPI", path: "Vendor/IndexStore/IndexStoreCAPI"),
        .target(
            name: "IndexStore",
            dependencies: ["IndexStoreCAPI"],
            path: "Vendor/IndexStore/IndexStore",
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
                .enableUpcomingFeature("InternalImportsByDefault"),
                .enableUpcomingFeature("MemberImportVisibility"),
                .enableUpcomingFeature("InferIsolatedConformances"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableExperimentalFeature("Lifetimes"),
            ]
        ),
        .executableTarget(name: "WorkspaceProtector", dependencies: [
            "IndexStore",
            "SwiftProtectSyntax",
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftParser", package: "swift-syntax"),
        ]),
        .testTarget(name: "WorkspaceProtectorTests", dependencies: ["WorkspaceProtector"]),
    ]
)
