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
        let inventory = try graph.resolve(in: workspace.stage, schemes: schemes)
        let targets = try selectTargets(inventory, options: options)
        let plan = try makePlan(for: targets, policy: policy, options: options)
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

    /// Follow dependencies from the products being released. An executable that
    /// also consumes a library used by an app is not a dependency of the app.
    private static func selectTargets(_ inventory: [DiscoveredTarget], options: DiscoveryOptions) throws -> [DiscoveredTarget] {
        let candidates = inventory.filter { $0.role == .protected }
        let roots: [DiscoveredTarget]
        if let scheme = options.selectedScheme {
            roots = candidates.filter { ($0.scheme == scheme || options.schemeOverrides?[$0.module] == scheme) }
            guard !roots.isEmpty else { throw Failure("No build target found for \(scheme). Check the shared scheme or schemeOverrides.") }
        } else {
            roots = candidates.filter { $0.kind == "com.apple.product-type.application" }
            if roots.isEmpty { return inventory }
        }

        let dependencies = Dictionary(grouping: candidates, by: \.module)
        var required = Set<String>()
        var pending = roots.map(\.module)
        while let module = pending.popLast() {
            if required.insert(module).inserted {
                for target in dependencies[module] ?? [] { pending += target.dependencies }
            }
        }
        var targets = inventory
        for index in targets.indices where targets[index].role == .protected && !required.contains(targets[index].module) {
            targets[index].role = .excludedUnrelated
        }
        return targets
    }

    static func makePlan(for targets: [DiscoveredTarget], policy: ReleasePolicy, options: DiscoveryOptions) throws -> BuildPlan {
        try validateTargets(targets)
        let owned = targets.filter { $0.role == .protected }
        let dependencies = Set(owned.flatMap(\.dependencies))
        let modules = Set(owned.map(\.module))
        let missing = dependencies.subtracting(modules)
        guard missing.isEmpty else { throw Failure("Protected targets depend on unprotected modules: \(missing.sorted()).") }

        let roots = owned.filter { !dependencies.contains($0.module) }
        let skipped = targets.filter { $0.role == .excludedUnrelated }
        let unused = Set(options.schemeOverrides?.keys.map { $0 } ?? []).subtracting((roots + skipped).map(\.module))
        guard unused.isEmpty else { throw Failure("Scheme overrides must name build root modules: \(unused.sorted()).") }
        try validateDependencyOrder(owned)
        let actions = try selections(for: roots, policy: policy, options: options)
        let products = owned.flatMap(\.products).sorted()
        if let duplicate = Dictionary(grouping: products, by: { $0 }).first(where: { $0.value.count > 1 }) {
            throw Failure("Multiple targets produce \(duplicate.key).")
        }
        let plan = BuildPlan(builds: actions.builds, archives: actions.archives, modules: modules.sorted(), products: products)
        try plan.validate(for: policy)
        return plan
    }

    private static func validateTargets(_ targets: [DiscoveredTarget]) throws {
        let groups = Dictionary(grouping: targets, by: \.module)
        for target in targets {
            guard groups[target.module]?.count == 1 else {
                throw Failure("Multiple workspace targets define module \(target.module). Use unique module names.")
            }
            guard target.role != .protected || !target.sources.isEmpty else {
                throw Failure("No Swift sources found for \(target.container) / \(target.name). Cannot determine protection.")
            }
        }
    }

    private static func validateDependencyOrder(_ owned: [DiscoveredTarget]) throws {
        let dependencies = Dictionary(uniqueKeysWithValues: owned.map { ($0.module, $0.dependencies) })
        var visiting = Set<String>()
        var resolved = Set<String>()
        func visit(_ module: String) throws {
            if resolved.contains(module) { return }
            guard visiting.insert(module).inserted else { throw Failure("Cyclic target dependency at \(module).") }
            for dependency in dependencies[module] ?? [] { try visit(dependency) }
            visiting.remove(module)
            resolved.insert(module)
        }
        for target in owned { try visit(target.module) }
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
        let compiled = Set(targets.filter { $0.role == .protected }.flatMap(\.sources))
        let skipped = Set(targets.filter { $0.role != .protected }.flatMap(\.sources))
        let selected = try stage.nonProductFiles(in: policy.nonProductDirectories ?? [])
        if let conflict = selected.intersection(compiled).sorted().first {
            throw Failure("Non-product directory contains a target input: \(conflict)")
        }
        let excluded = skipped.subtracting(compiled).union(selected)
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
