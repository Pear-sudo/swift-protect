import Foundation

enum Command {
    /// Inherit diagnostics. Drain captured stdout before waiting for the child.
    @discardableResult
    static func run(_ tool: String, _ arguments: [String], in directory: URL? = nil,
                    input: URL? = nil, capture: Bool = false) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = [tool] + arguments
        process.currentDirectoryURL = directory
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "PROTECT_MAPPING_KEY")
        environment.removeValue(forKey: "PROTECT_SEED")
        process.environment = environment
        let pipe = capture ? Pipe() : nil
        if let pipe { process.standardOutput = pipe }
        let handle = try input.map { try FileHandle(forReadingFrom: $0) }
        defer { try? handle?.close() }
        if let handle { process.standardInput = handle }
        try process.run()
        let output = pipe?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure("\(tool) \(arguments.first ?? "") failed (\(process.terminationStatus)).") }
        return output
    }
}

/// Inherit each target's signing settings unless the build must skip signing.
enum BuildSigning {
    case project, disabled

    var overrides: [String] {
        switch self {
        case .project: return []
        case .disabled: return ["CODE_SIGNING_ALLOWED=NO"]
        }
    }
}

struct WorkspaceBuild {
    let cache: WorkspaceCache
    let policy: ReleasePolicy
    let contracts: SourceContracts
    let discovery: WorkspaceDiscovery
    let stage: StagedRelease
    var plan: BuildPlan { discovery.plan }
    var indexProducts: BuildProducts { BuildProducts(derivedData: cache.indexBuild, release: stage.output) }

    static func prepare(_ project: ProjectInput, output: ReleaseDestination) throws -> Self {
        let options = project.discovery
        let layout = try WorkspaceLayout.read(root: project.root, workspace: project.policy.workspace,
                                              additionalInputs: options.additionalInputs ?? [])
        let inputs = layout.sources.inputs.sorted()
        let selected = inputs.map { project.root.appendingPathComponent($0) }
        let directory = try output.reserve(outside: selected)
        let cache = try WorkspaceCache.acquire(for: project, beside: directory, outside: selected)
        let stage = try StagedRelease.create(from: project.root, inputs: inputs, source: cache.original, output: directory)
        let workspace = XcodeWorkspace(stage: stage, policy: project.policy, cache: cache)
        let report = try WorkspaceDiscovery.discover(layout, workspace: workspace, options: options)

        let production = stage.excludingSkippedTargets(in: report)
        let contracts = try SourceContracts.read(in: production, productionSources: report.productionSources)
        let policy = try contracts.applying(to: project.policy)
        let build = Self(cache: cache, policy: policy, contracts: contracts, discovery: report, stage: production)
        return build
    }

    static func preview(_ project: ProjectInput) throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let build = try prepare(project, output: .exact(directory.appendingPathComponent("Preview")))
        let result = try build.discovery.encoded()
        return result
    }

    func nonProductSources() -> Set<String> {
        let paths = Set(discovery.nonProductFiles.map { stage.source.appendingPathComponent($0).canonical.path })
        return paths
    }

    func buildIndex(for catalog: SourceCatalog) async throws -> CompilerIndex {
        let inputs = try IndexInputs.capture(for: self, catalog: catalog)
        let changed = try inputs.prepare(cache)
        let derived = indexProducts.derivedData
        let settings = indexSettings(for: cache.indexStore) + BuildSigning.disabled.overrides
        let start = Date()
        try runSchemes(from: stage, in: indexProducts, settings: settings)
        try catalog.requireUnchangedSources()
        let records = try await CompilationRecords.read(store: cache.indexStore, changedSources: changed, startedAt: start)
        try discovery.validateIndex(records.providers, in: stage, required: .protected, derivedData: derived)
        try discovery.validateProducts(in: derived.appendingPathComponent("Build/Products"))
        try inputs.markIndexed(in: cache)
        let index = CompilerIndex(records: records)
        return index
    }

    /// Wait until filename membership has been checked against the original
    /// project references. Only the staging copy is ever modified.
    func removeExcludedSources(from copy: StagedRelease) throws {
        let packageSources = Set(discovery.targets.filter {
            $0.role == .excludedUnrelated && $0.container.hasSuffix("Package.swift")
        }.flatMap(\.sources))
        for path in discovery.excludedTargetSources {
            let file = copy.source.appendingPathComponent(path)
            guard file.isInside(copy.source) else { throw Failure("Invalid excluded source path \(path).") }
            // SwiftPM requires the targets of declared products to contain
            // sources even if no selected scheme builds those products.
            if packageSources.contains(path) {
                try Data().write(to: file, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    func buildProtectedProducts(from copy: StagedRelease, signing: BuildSigning) throws -> BuildProducts {
        // A normal macOS build can leave the linker's debug map in the executable.
        // Apply Xcode's distribution stripping after producing the private dSYM.
        let settings = ["COMPILER_INDEX_STORE_ENABLE=NO", "DEBUG_INFORMATION_FORMAT=dwarf-with-dsym",
                        "DEPLOYMENT_POSTPROCESSING=YES", "STRIP_INSTALLED_PRODUCT=YES"]
        let products = BuildProducts(derivedData: cache.verifiedBuild, release: stage.output, archives: plan.archives)
        try runSchemes(from: copy, in: products, settings: settings + signing.overrides)
        return products
    }

    private func indexSettings(for store: URL) -> [String] {
        let settings = ["COMPILER_INDEX_STORE_ENABLE=YES", "INDEX_DATA_STORE_DIR=\(store.path)",
                        "SWIFT_COMPILATION_MODE=singlefile",
                        "OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -index-include-locals"]
        return settings
    }

    private func runSchemes(from stage: StagedRelease, in products: BuildProducts, settings: [String]) throws {
        let workspace = XcodeWorkspace(stage: stage, policy: policy, cache: cache)
        for selection in plan.builds {
            for scheme in selection.schemes {
                let arguments = workspace.arguments(for: scheme, destination: selection.destination, derived: products.derivedData)
                let archive = products.archives.first { $0.scheme == scheme && $0.destination == selection.destination }
                try runXcode(arguments + settings, in: stage, scheme: scheme, derived: products.derivedData, archive: archive)
            }
        }
    }

    private func runXcode(_ arguments: [String], in stage: StagedRelease, scheme: String, derived: URL,
                          archive: ApplicationArchive?) throws {
        var command = ["-quiet"] + arguments
        if let archive {
            let path = stage.output.appendingPathComponent(archive.filename)
            // Archive recreates its intermediate products even with stable
            // DerivedData. Let Xcode replay work for identical compiler inputs.
            command += ["-archivePath", path.path, "COMPILATION_CACHE_ENABLE_CACHING=YES"]
        }
        let action = archive == nil ? "build" : "archive"
        print("\(action) \(scheme) [\(derived.lastPathComponent)]")
        try Command.run("xcodebuild", command + [action], in: stage.source)
        try archive?.validateOutput(in: stage.output)
    }
}
