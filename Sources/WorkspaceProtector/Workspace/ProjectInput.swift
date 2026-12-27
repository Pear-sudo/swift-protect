import Foundation

/// A workspace can refer to sibling projects. Preserve their relative paths
/// without copying the unrelated contents of the common parent directory.
struct ProjectInput {
    let root: URL
    let policy: ReleasePolicy
    let discovery: DiscoveryOptions
    let verificationSigning: BuildSigning
    let config: URL?

    static func resolve(_ input: URL, options: CommandOptions) throws -> Self {
        let project = input.canonical
        guard ["xcworkspace", "xcodeproj"].contains(project.pathExtension) else {
            throw Failure("Provide an .xcworkspace or .xcodeproj path.")
        }
        let root = try options.file("--source-root")?.canonical ?? WorkspaceSources.commonRoot(of: project)
        guard project.isInside(root), root.path != "/" else {
            throw Failure("Choose a --source-root containing the project and its dependencies.")
        }
        let workspace = project.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
        let config = options.file("--config") ?? adjacentConfig(for: project)
        let overrides = try config.map(ProjectOverrides.read) ?? ProjectOverrides()
        let configuration = options.value("--configuration") ?? "Release"
        let platform = try resolvePlatform(project, configuration: configuration, options: options)
        var policy = try overrides.policy(workspace: workspace, configuration: configuration, destination: platform)
        let environmentCache = ProcessInfo.processInfo.environment["PROTECT_PACKAGE_CACHE"]
        policy.packageCache = options.file("--package-cache")?.canonical ?? environmentCache.map { URL(fileURLWithPath: $0).canonical }
        let discovery = DiscoveryOptions(packageDestination: hostDestination, additionalInputs: overrides.additionalInputs,
                                         schemeOverrides: overrides.schemeOverrides, selectedScheme: options.value("--scheme"))
        try discovery.validate()
        let selection = Self(root: root, policy: policy, discovery: discovery,
                             verificationSigning: options.has("--no-sign") ? .disabled : .project, config: config)
        return selection
    }

    private static func adjacentConfig(for project: URL) -> URL? {
        let file = project.deletingLastPathComponent().appendingPathComponent(".swift-protect.json")
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    private static func resolvePlatform(_ project: URL, configuration: String, options: CommandOptions) throws -> String {
        let projects = try WorkspaceSources.projectReferences(in: project)
        let platforms = try Set(projects.compactMap { try XcodeProject.platform(in: $0, configuration: configuration) })
        if let destination = options.value("--destination") {
            guard options.value("--platform") == nil else { throw Failure("Choose either --destination or --platform.") }
            return destination
        }
        if let platform = options.value("--platform") { return "generic/platform=" + platform }
        // Xcode chooses the platform when there is no unique project SDK.
        guard platforms.count == 1, let platform = platforms.first else { return "automatic" }
        return "generic/platform=" + platform
    }

    private static var hostDestination: String {
        #if arch(arm64)
        return "platform=macOS,arch=arm64"
        #else
        return "platform=macOS,arch=x86_64"
        #endif
    }
}

/// Optional, persistent exceptions. A partial policy never clears unrelated defaults.
struct ProjectOverrides: Decodable {
    var additionalInputs: [String]?
    var nonProductDirectories: [String]?
    var schemeOverrides: [String: String]?
    var preserve: Set<String>?
    var protectedStrings: StringOverrides?
    var protectedLogging: LoggingPolicy?
    var semanticAudit: AuditPolicy?
    var sourceTextMacros: Set<String>?
    var macroGeneratedNames: [String: Set<String>]?

    struct StringOverrides: Decodable {
        let arguments: [String: Set<String>]?
        let diagnosticLabels: Set<String>?
        let diagnosticFunctions: Set<String>?
        let migrationFunctions: Set<String>?
        let onDemandDirectories: Set<String>?
        let markerImplementation: String?
    }

    static func read(_ file: URL) throws -> Self {
        let data = try Data(contentsOf: file)
        let settings = try JSONDecoder().decode(Self.self, from: data)
        guard let keys = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("Expected an object in \(file.path).")
        }
        try check(keys, allowed: ["additionalInputs", "nonProductDirectories", "schemeOverrides", "preserve",
                                  "protectedStrings", "protectedLogging", "semanticAudit", "sourceTextMacros", "macroGeneratedNames"])
        if let strings = keys["protectedStrings"] as? [String: Any] {
            try check(strings, allowed: ["arguments", "diagnosticLabels", "diagnosticFunctions", "migrationFunctions",
                                         "onDemandDirectories", "markerImplementation"])
        }
        if let logging = keys["protectedLogging"] as? [String: Any] {
            try check(logging, allowed: ["loggerImplementation", "messageImplementation", "levelAliases", "disallowedCalls"])
        }
        if let audit = keys["semanticAudit"] as? [String: Any] { try settings.semanticAudit?.validate(keys: Set(audit.keys)) }
        return settings
    }

    private static func check(_ settings: [String: Any], allowed: Set<String>) throws {
        let unknown = Set(settings.keys).subtracting(allowed)
        guard unknown.isEmpty else { throw Failure("Unknown protection options: \(unknown.sorted()).") }
    }

    func policy(workspace: String, configuration: String, destination: String) throws -> ReleasePolicy {
        let strings = StringPolicy(sql: true, diagnostics: true, arguments: protectedStrings?.arguments,
                                   diagnosticLabels: protectedStrings?.diagnosticLabels,
                                   diagnosticFunctions: protectedStrings?.diagnosticFunctions,
                                   migrationFunctions: protectedStrings?.migrationFunctions,
                                   onDemandDirectories: protectedStrings?.onDemandDirectories,
                                   markerImplementation: protectedStrings?.markerImplementation)
        let policy = ReleasePolicy(workspace: workspace, nonProductDirectories: nonProductDirectories,
                                   binaryCheck: .linkedIdentities, literalNames: .annotatedContracts,
                                   sourceTextMacros: sourceTextMacros,
                                   macroGeneratedNames: macroGeneratedNames, protectedLogging: protectedLogging,
                                   protectedStrings: strings, semanticAudit: semanticAudit ?? AuditPolicy(),
                                   concealSourceFilenames: true, configuration: configuration, destination: destination,
                                   preserve: preserve ?? [])
        try policy.validate()
        return policy
    }
}
