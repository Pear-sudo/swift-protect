import Foundation

struct WorkspaceDiscovery: Encodable {
    let workspace: String
    let configuration: String
    let projects: [String]
    let packages: [String]
    let inputs: [String]
    let targets: [DiscoveredTarget]
    let plan: BuildPlan
    let nonProductFiles: [String]
    let referenceClients: ReferenceClients?

    static func discover(_ layout: WorkspaceLayout, workspace: XcodeWorkspace,
                         options: DiscoveryOptions) throws -> Self {
        let schemes = try workspace.schemeNames()
        try validateSchemes(schemes, options: options)
        let settings = try workspace.settings(for: layout.nativeTargets)
        var sources = layout.sources
        let supportingFiles = try settings.values.flatMap { try $0.supportingFiles() }
        try sources.stageSupportingFiles(supportingFiles, in: workspace.stage, derivedData: workspace.cache.discoveryBuild)
        let policy = workspace.policy
        let graph = TargetGraph(layout: layout, settings: settings, policy: policy, options: options)
        var targets = try graph.resolve(in: workspace.stage, schemes: schemes)
        let plan = try makePlan(for: targets, policy: policy, options: options)
        let required = Set(plan.modules)
        for index in targets.indices where targets[index].role == .protected && !required.contains(targets[index].module) {
            targets[index].role = .excludedUnrelated
        }
        let projects = try layout.sources.projects.map(layout.sources.relativePath)
        let manifests = Set(layout.packages.flatMap(\.manifestFiles))
        let unbuilt = try excludedFiles(targets, stage: workspace.stage, policy: policy, manifests: manifests)
        let report = Self(workspace: policy.workspace, configuration: policy.configuration, projects: projects.sorted(),
                          packages: layout.packages.map(\.manifest).sorted(),
                          inputs: sources.inputs.sorted(), targets: targets, plan: plan,
                          nonProductFiles: unbuilt, referenceClients: nil)
        return report
    }

    private static func validateSchemes(_ schemes: Set<String>, options: DiscoveryOptions) throws {
        var requested = Set((options.schemeOverrides ?? [:]).values)
        if let scheme = options.selectedScheme { requested.insert(scheme) }
        let unknown = requested.subtracting(schemes)
        guard unknown.isEmpty else { throw Failure("Xcode did not list the configured schemes: \(unknown.sorted()).") }
    }

    static func makePlan(for targets: [DiscoveredTarget], policy: ReleasePolicy, options: DiscoveryOptions) throws -> BuildPlan {
        let owned = try requiredTargets(in: targets, options: options)
        let dependencies = Set(owned.flatMap(\.dependencies))
        let roots = owned.filter { !dependencies.contains($0.module) }
        try validateOverrides(options.schemeOverrides ?? [:], targets: targets, dependencies: dependencies)

        let actions = try selections(for: roots, policy: policy, options: options)
        let products = owned.flatMap(\.products).sorted()
        if let duplicate = Dictionary(grouping: products, by: { $0 }).first(where: { $0.value.count > 1 }) {
            throw Failure("Multiple targets produce \(duplicate.key).")
        }
        let plan = BuildPlan(builds: actions.builds, archives: actions.archives, modules: owned.map(\.module).sorted(), products: products)
        try plan.validate(for: policy)
        return plan
    }

    /// Follow edges toward dependencies only. Another client of a library
    /// used by an app does not participate in that app's release.
    private static func requiredTargets(in targets: [DiscoveredTarget], options: DiscoveryOptions) throws -> [DiscoveredTarget] {
        let groups = Dictionary(grouping: targets, by: \.module)
        if let duplicate = groups.first(where: { $0.value.count > 1 }) {
            throw Failure("Multiple workspace targets define module \(duplicate.key). Use unique module names.")
        }

        let candidates = targets.filter { $0.role == .protected }
        let products = try selectedProducts(in: candidates, options: options)
        var visiting = Set<String>()
        var required = Set<String>()

        func visit(_ module: String) throws {
            if required.contains(module) { return }
            if groups[module]?.first?.role == .buildDependency { return }
            guard visiting.insert(module).inserted else { throw Failure("Cyclic target dependency at \(module).") }
            guard let target = groups[module]?.first, target.role == .protected else {
                throw Failure("Protected targets depend on unprotected module \(module).")
            }
            guard !target.sources.isEmpty else {
                throw Failure("No Swift sources found for \(target.container) / \(target.name). Cannot determine protection.")
            }
            for dependency in target.dependencies { try visit(dependency) }
            visiting.remove(module)
            required.insert(module)
        }

        for product in products { try visit(product.module) }
        let selected = candidates.filter { required.contains($0.module) }
        return selected
    }

    private static func selectedProducts(in candidates: [DiscoveredTarget], options: DiscoveryOptions) throws -> [DiscoveredTarget] {
        if let scheme = options.selectedScheme {
            let matches = candidates.filter { $0.scheme == scheme || options.schemeOverrides?[$0.module] == scheme }
            guard !matches.isEmpty else { throw Failure("No build target found for \(scheme). Check the shared scheme or schemeOverrides.") }
            return matches
        }

        let apps = candidates.filter { $0.kind == "com.apple.product-type.application" || $0.archivableApplication != nil }
        return apps.isEmpty ? candidates : apps
    }

    private static func validateOverrides(_ overrides: [String: String], targets: [DiscoveredTarget],
                                          dependencies: Set<String>) throws {
        let candidates = targets.filter { $0.role == .protected && !dependencies.contains($0.module) }
        let unused = Set(overrides.keys).subtracting(candidates.map(\.module))
        guard unused.isEmpty else { throw Failure("Scheme overrides must name build root modules: \(unused.sorted()).") }
    }

    private static func selections(for roots: [DiscoveredTarget], policy: ReleasePolicy,
                                   options: DiscoveryOptions) throws -> (builds: [BuildSelection], archives: [ApplicationArchive]) {
        var byDestination: [String: Set<String>] = [:]
        var archives: [ApplicationArchive] = []
        let overrides = options.schemeOverrides ?? [:]
        for target in roots {
            guard !target.products.isEmpty else {
                throw Failure("No linked product for standalone module \(target.module). Include its consumer in the workspace.")
            }
            guard let scheme = options.selectedScheme ?? overrides[target.module] ?? target.scheme else {
                throw Failure("No unambiguous scheme for \(target.container) / \(target.name). Share a build scheme in Xcode.")
            }
            let destination = destination(for: target, primary: policy.destination, package: options.packageDestination)
            byDestination[destination, default: []].insert(scheme)
            if let app = target.archivableApplication {
                let archive = ApplicationArchive(scheme: scheme, destination: destination, product: app)
                try archive.validate(alongside: archives)
                archives.append(archive)
            }
        }
        let destinations = byDestination.keys.sorted { ($0 != policy.destination ? 1 : 0, $0) < ($1 != policy.destination ? 1 : 0, $1) }
        let builds = destinations.map { BuildSelection(schemes: byDestination[$0, default: []].sorted(), destination: $0) }
        return (builds, archives.sorted { $0.product < $1.product })
    }

    /// Preserve device and architecture choices when Xcode used the requested
    /// platform. Other native roots can resolve a different SDK in one workspace.
    private static func destination(for target: DiscoveredTarget, primary: String, package: String?) -> String {
        guard let platform = target.platform else { return package ?? primary }
        if primary == "automatic" { return "generic/platform=" + platform }
        let components = primary.replacingOccurrences(of: "generic/", with: "").components(separatedBy: ",")
        guard let requested = components.first(where: { $0.hasPrefix("platform=") }),
              requested != "platform=" + platform else { return primary }
        let destination = "generic/platform=" + platform
        return destination
    }

    private static func excludedFiles(_ targets: [DiscoveredTarget], stage: StagedRelease, policy: ReleasePolicy,
                                      manifests: Set<String>) throws -> [String] {
        let files = Set(stage.swiftFiles.map(stage.relativePath))
        let dependencies = Set(targets.filter { $0.role == .buildDependency }.flatMap(\.sources))
        let protected = Set(targets.filter { $0.role == .protected }.flatMap(\.sources))
        if let conflict = dependencies.intersection(protected).sorted().first {
            throw Failure("A protected target also compiles a build dependency source: \(conflict)")
        }
        let compiled = protected.union(dependencies)
        let skipped = Set(targets.flatMap(\.sources)).subtracting(compiled)
        let selected = try stage.nonProductFiles(in: policy.nonProductDirectories ?? [])
        if let conflict = selected.intersection(compiled).sorted().first {
            throw Failure("Non-product directory contains a target input: \(conflict)")
        }
        let excluded = skipped.union(selected)
        let unclassified = files.subtracting(compiled).subtracting(excluded).subtracting(manifests)
        guard unclassified.isEmpty else {
            throw Failure("Unclassified Swift source \(unclassified.sorted()[0]). Check target membership or nonProductDirectories.")
        }
        return excluded.sorted()
    }

    var productionSources: Set<String> {
        let sources = Set(targets.filter { $0.role == .protected }.flatMap(\.sources))
        return sources
    }

    /// Build dependencies stay in the release at their original paths.
    /// Their declarations, annotations and filenames are never rewrite inputs.
    var buildDependencyFiles: Set<String> {
        let dependencies = targets.filter { $0.role == .buildDependency }
        let files = Set(dependencies.flatMap(\.sources)).union(dependencies.map(\.container))
        return files
    }

    var excludedTargetSources: Set<String> {
        let skipped = targets.filter { $0.role != .protected }.flatMap(\.sources)
        let excluded = Set(skipped).intersection(nonProductFiles)
        return excluded
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        return data
    }
}
