import Foundation

/// SwiftPM evaluates manifests and resolves custom target paths and C99
/// module names. Only filesystem dependencies belong to the local inventory.
struct SwiftPackage {
    struct Target: Decodable {
        let name: String
        let c99name: String
        let moduleType: String
        let type: String
        let path: String
        let sources: [String]?
        let targetDependencies: [String]?
        let productDependencies: [String]?
        let productMemberships: [String]?
    }

    struct Product: Decodable {
        let name: String
        let targets: [String]
        let type: [String: [String]?]
    }

    private struct Dependency: Decodable {
        let type: String
        let path: String?
    }

    private struct Description: Decodable {
        let name: String
        let dependencies: [Dependency]
        let targets: [Target]
        let products: [Product]

        /// The checkout directory can have any name. Require the package's
        /// library, compiler plug-in and executable together before excluding it.
        var isProtector: Bool {
            name == "WorkspaceProtector"
                && products.contains { $0.name == "swift-protect" && $0.type.keys.contains("executable") }
                && products.contains { $0.name == "SwiftProtect" && $0.targets == ["SwiftProtect"] && $0.type.keys.contains("library") }
                && targets.contains { $0.name == "SwiftProtectPlugin" && $0.type == "macro"
                    && $0.productMemberships?.contains("SwiftProtect") == true }
        }
    }

    let manifest: String
    let manifestFiles: Set<String>
    let targets: [Target]
    let products: [Product]
    let files: [String: Set<String>]
    let isBuildDependency: Bool
    let placeholderSources: [String]

    static func collect(_ directory: URL, into sources: inout WorkspaceSources) throws -> Self {
        let description = try describe(directory)
        let manifest = try sources.relativePath(directory.appendingPathComponent("Package.swift"))
        let isProtector = description.isProtector
        let variants = isProtector ? [] : try collectMetadata(in: directory, into: &sources)
        for dependency in description.dependencies where dependency.type == "fileSystem" {
            guard let path = dependency.path else { throw Failure("Missing local package path in \(manifest).") }
            try sources.includePackage(URL(fileURLWithPath: path))
        }

        var files: [String: Set<String>] = [:]
        var targets: [Target] = []
        var placeholders: [String] = []
        for target in description.targets {
            let folder = directory.appendingPathComponent(target.path).standardized
            if isProtector && target.productMemberships?.contains("SwiftProtect") != true {
                let path = try sources.relativePath(folder)
                let placeholder = try placeholderSource(for: target, in: path)
                placeholders.append(placeholder)
                continue
            }
            guard target.moduleType == "SwiftTarget", let names = target.sources else {
                throw Failure("Cannot determine Swift protection for \(manifest) target \(target.name) (\(target.moduleType)).")
            }
            targets.append(target)
            let individualFiles = isProtector || folder.path == directory.path
            if !individualFiles { try sources.include(folder) }
            for name in names where name.hasSuffix(".swift") {
                let file = folder.appendingPathComponent(name)
                if individualFiles { try sources.include(file) }
                files[target.name, default: []].insert(try sources.relativePath(file))
            }
        }
        let products = isProtector ? description.products.filter { $0.name == "SwiftProtect" } : description.products
        let package = Self(manifest: manifest, manifestFiles: variants.union([manifest]), targets: targets,
                           products: products, files: files, isBuildDependency: isProtector, placeholderSources: placeholders)
        return package
    }

    /// SwiftPM validates the paths of all targets in Package.swift, including
    /// those used only by the CLI. Satisfy that check without copying their sources.
    private static func placeholderSource(for target: Target, in directory: String) throws -> String {
        switch target.moduleType {
        case "SwiftTarget": return directory + "/Unused.swift"
        case "ClangTarget": return directory + "/Unused.c"
        default: throw Failure("Unsupported build dependency target \(target.name) (\(target.moduleType)).")
        }
    }

    private static func describe(_ directory: URL) throws -> Description {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let args = ["package", "--package-path", directory.path, "--scratch-path", scratch.path, "describe", "--type", "json"]
        let data = try Command.run("swift", args, capture: true)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let description = try decoder.decode(Description.self, from: data)
        return description
    }

    private static func collectMetadata(in directory: URL, into sources: inout WorkspaceSources) throws -> Set<String> {
        for name in ["Package.resolved", ".swiftpm/xcode/xcshareddata"] {
            let file = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) { try sources.include(file) }
        }
        var variants = Set<String>()
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where file.lastPathComponent.hasPrefix("Package@swift-") && file.pathExtension == "swift" {
            try sources.include(file)
            variants.insert(try sources.relativePath(file))
        }
        return variants
    }
}

struct WorkspaceLayout {
    let sources: WorkspaceSources
    let nativeTargets: [ProjectTarget]
    let packages: [SwiftPackage]

    static func read(root: URL, workspace: String, additionalInputs: [String]) throws -> Self {
        var sources = WorkspaceSources(root: root)
        try sources.collect(workspace: workspace, additionalInputs: additionalInputs)

        var projects = Set<URL>()
        var targets: [ProjectTarget] = []
        while let project = sources.projects.subtracting(projects).min(by: { $0.path < $1.path }) {
            projects.insert(project)
            targets += try XcodeProject.collect(project, into: &sources)
        }

        var visited = Set<URL>()
        var packages: [SwiftPackage] = []
        while let package = sources.packages.subtracting(visited).min(by: { $0.path < $1.path }) {
            visited.insert(package)
            packages.append(try SwiftPackage.collect(package, into: &sources))
        }
        let layout = Self(sources: sources, nativeTargets: targets, packages: packages)
        return layout
    }
}
