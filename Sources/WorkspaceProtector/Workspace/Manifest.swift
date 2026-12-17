import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct BuildSelection: Codable, Equatable {
    let schemes: [String]
    let destination: String
}

/// Compatibility with inventories that described unprotected consumers. New releases exclude tests.
struct ReferenceClients: Codable {
    let modules: Set<String>
    let configuration: String
    let builds: [BuildSelection]

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(modules.sorted(), forKey: .modules)
        try fields.encode(configuration, forKey: .configuration)
        try fields.encode(builds, forKey: .builds)
    }
}

struct ReleasePolicy: Decodable {
    let workspace: String
    let nonProductDirectories: [String]?
    var packageCache: URL?
    enum BinaryCheck: String, Decodable { case originalSpellings, linkedIdentities }
    let binaryCheck: BinaryCheck?
    enum LiteralNames: String, Decodable { case conservative, annotatedContracts }
    let literalNames: LiteralNames?
    var sourceTextMacros: Set<String>?
    let macroGeneratedNames: [String: Set<String>]?
    var protectedLogging: LoggingPolicy?
    var protectedStrings: StringPolicy?
    let semanticAudit: AuditPolicy?
    let concealSourceFilenames: Bool?
    let configuration: String
    let destination: String
    let preserve: Set<String>

    func validate() throws {
        guard workspace.hasSuffix(".xcworkspace") || workspace.hasSuffix(".xcodeproj") else { throw Failure("Expected an Xcode workspace or project.") }
        guard !configuration.isEmpty, !destination.isEmpty else { throw Failure("Specify a configuration and destination.") }
        try Self.validatePaths([workspace] + (nonProductDirectories ?? []))
        try protectedLogging?.validate()
        try protectedStrings?.validate()
    }

    static func validatePaths(_ paths: [String]) throws {
        for path in paths {
            let components = path.components(separatedBy: "/")
            guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw Failure("Expected a relative path inside the release root: \(path)")
            }
        }
    }
}

/// The build actions, owned modules and products discovered in Xcode.
struct BuildPlan: Encodable {
    let builds: [BuildSelection]
    let archives: [ApplicationArchive]
    let modules: [String]
    let products: [String]

    func validate(for policy: ReleasePolicy) throws {
        guard !builds.isEmpty, builds.allSatisfy({ !$0.schemes.isEmpty && !$0.destination.isEmpty }),
              !modules.isEmpty, !products.isEmpty else {
            throw Failure("Specify at least one build scheme, owned Swift module and binary product.")
        }
        if let outputs = policy.macroGeneratedNames, !outputs.isEmpty {
            guard policy.binaryCheck == .linkedIdentities, policy.literalNames == .annotatedContracts,
                  outputs.keys.allSatisfy(modules.contains) else {
                throw Failure("Generated names require owned plug-ins, annotated contracts and linked identity checks.")
            }
        }
        try ReleasePolicy.validatePaths(products)
    }
}

struct DiscoveryOptions {
    enum TestTargets: String, Decodable { case exclude }
    var testTargets: TestTargets? = .exclude
    let packageDestination: String?
    let additionalInputs: [String]?
    let schemeOverrides: [String: String]?
    var selectedScheme: String?

    func validate() throws {
        try ReleasePolicy.validatePaths(additionalInputs ?? [])
    }
}

extension URL {
    var canonical: URL { standardizedFileURL.resolvingSymlinksInPath() }
    func isInside(_ directory: URL) -> Bool {
        let prefix = directory.canonical.pathComponents
        let components = canonical.pathComponents
        return components.count > prefix.count && components.starts(with: prefix)
    }
}
