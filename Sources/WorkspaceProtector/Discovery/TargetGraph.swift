import Foundation

/// Edges refer to module names after Xcode and SwiftPM resolve target
/// identities. A module must identify exactly one owned build target.
struct DiscoveredTarget: Encodable {
    enum Role: String, Encodable { case protected, buildDependency, referenceClient, excludedTest, excludedUnrelated }

    let container: String
    let name: String
    let kind: String
    let module: String
    let platform: String?
    var role: Role
    let sources: [String]
    let dependencies: [String]
    let externalProducts: [String]
    let products: [String]
    let scheme: String?
    var archivableApplication: String?
}

struct TargetGraph {
    let layout: WorkspaceLayout
    let settings: [String: TargetSettings]
    let policy: ReleasePolicy
    let options: DiscoveryOptions

    func resolve(in stage: StagedRelease, schemes: Set<String>) throws -> [DiscoveredTarget] {
        let files = stage.swiftFiles.map { stage.relativePath($0) }.sorted()
        let shared = try sharedSchemes(in: stage)
        let packages = try packageProducts()
        var targets: [DiscoveredTarget] = []
        for target in layout.nativeTargets {
            let candidates = shared[target.blueprint, default: []].intersection(schemes)
            let scheme = scheme(preferred: target.name, candidates: candidates, available: schemes)
            let resolved = try nativeTarget(target, files: files, packages: packages, scheme: scheme)
            targets.append(resolved)
        }
        for package in layout.packages {
            for target in package.targets {
                let resolved = try packageTarget(target, in: package, packages: packages, schemes: schemes)
                targets.append(resolved)
            }
        }
        let ordered = targets.sorted { ($0.container, $0.name) < ($1.container, $1.name) }
        return ordered
    }

    private func nativeTarget(_ target: ProjectTarget, files: [String], packages: [String: [String]],
                              scheme: String?) throws -> DiscoveredTarget {
        guard let product = settings[target.blueprint] else { throw Failure("Missing settings for \(target.name).") }
        let isTest = ["com.apple.product-type.bundle.unit-test", "com.apple.product-type.bundle.ui-testing"].contains(target.type)
        let role: DiscoveredTarget.Role = isTest ? .excludedTest : .protected
        let native = try nativeDependencies(of: target)
        let local = target.packageProducts.flatMap { packages[$0] ?? [] }
        let dependencies = native.map(\.module) + local
        let external = target.packageProducts.subtracting(packages.keys)
        let products = role == .protected ? try linkedProducts(of: target, product: product) : []
        let discovered = DiscoveredTarget(container: target.project, name: target.name, kind: target.type, module: product.module,
                                          platform: product.platform, role: role, sources: files.filter(target.includes),
                                          dependencies: Set(dependencies).sorted(),
                                          externalProducts: external.sorted(), products: products, scheme: scheme,
                                          archivableApplication: product.archivableApplication)
        return discovered
    }

    private func nativeDependencies(of target: ProjectTarget) throws -> [TargetSettings] {
        var dependencies: [TargetSettings] = []
        for id in target.dependencies.sorted() {
            guard let dependency = settings[id] else { throw Failure("Unknown dependency \(id) of \(target.name).") }
            dependencies.append(dependency)
        }
        for name in target.linkedProducts.sorted() {
            dependencies.append(try producer(of: name, for: target))
        }
        return dependencies
    }

    private func producer(of name: String, for target: ProjectTarget) throws -> TargetSettings {
        let matches = layout.nativeTargets.filter { $0.product == name || settings[$0.blueprint]?.productName == name }
        guard matches.count == 1, let producer = matches.first, let settings = settings[producer.blueprint] else {
            throw Failure("Expected one workspace producer of \(name) linked by \(target.name). Found \(matches.count).")
        }
        return settings
    }

    private func linkedProducts(of target: ProjectTarget, product: TargetSettings) throws -> [String] {
        guard let executable = product.executable, !executable.isEmpty else {
            if product.isStaticLibrary { return [] }
            throw Failure("No inspectable executable for \(target.project) / \(target.name).")
        }
        var products = ["\(product.directory)/\(executable)"]
        for (name, destination) in target.copies {
            let dependency = try producer(of: name, for: target)
            products.append(try product.embeddedProduct(dependency, destination: destination))
        }
        return products.sorted()
    }

    private func packageProducts() throws -> [String: [String]] {
        var modules: [String: [String]] = [:]
        for package in layout.packages {
            for product in package.products {
                let targets = package.targets.filter { product.targets.contains($0.name) }
                guard targets.count == product.targets.count, modules[product.name] == nil else {
                    throw Failure("Ambiguous or incomplete package product \(product.name) in \(package.manifest).")
                }
                modules[product.name] = targets.map(\.c99name)
            }
        }
        return modules
    }

    private func packageTarget(_ target: SwiftPackage.Target, in package: SwiftPackage,
                               packages: [String: [String]], schemes: Set<String>) throws -> DiscoveredTarget {
        let role: DiscoveredTarget.Role
        if package.isBuildDependency { role = .buildDependency }
        else { role = target.type == "test" ? .excludedTest : .protected }
        let names = target.targetDependencies ?? []
        let local = package.targets.filter { names.contains($0.name) }
        guard local.count == names.count else { throw Failure("Incomplete package dependencies for \(target.name).") }
        let imports = target.productDependencies ?? []
        let dependencies = local.map(\.c99name) + imports.flatMap { packages[$0] ?? [] }
        let external = Set(imports).subtracting(packages.keys)
        let products = package.products.filter { $0.targets.contains(target.name) }
        let binaries = role == .protected ? try packageBinaries(of: target, products: products) : []
        let candidates = Set(products.map(\.name)).intersection(schemes)
        let scheme = scheme(preferred: target.name, candidates: candidates, available: schemes)
        let discovered = DiscoveredTarget(container: package.manifest, name: target.name, kind: target.type,
                                          module: target.c99name, platform: nil, role: role,
                                          sources: package.files[target.name, default: []].sorted(),
                                          dependencies: Set(dependencies).sorted(), externalProducts: external.sorted(),
                                          products: binaries, scheme: scheme)
        return discovered
    }

    private func packageBinaries(of target: SwiftPackage.Target, products: [SwiftPackage.Product]) throws -> [String] {
        switch target.type {
        case "executable", "macro":
            let names = products.filter { $0.type.keys.contains(target.type) }.map(\.name)
            let binaries = (names.isEmpty ? [target.name] : names).map { policy.configuration + "/" + $0 }
            return binaries.sorted()
        case "library":
            if products.contains(where: { ($0.type["library"] ?? nil)?.contains("dynamic") == true }) {
                throw Failure("Cannot infer the linked path of dynamic package target \(target.name). Check its Xcode scheme and library product type.")
            }
            return []
        default:
            throw Failure("Unknown SwiftPM target kind \(target.type) for \(target.name).")
        }
    }

    private func scheme(preferred: String, candidates: Set<String>, available: Set<String>) -> String? {
        if let requested = options.selectedScheme, candidates.contains(requested) { return requested }
        if available.contains(preferred) { return preferred }
        if candidates.count == 1 { return candidates.first }
        let matching = available.filter { $0.caseInsensitiveCompare(preferred) == .orderedSame }
        return matching.count == 1 ? matching.first : nil
    }

    private func sharedSchemes(in stage: StagedRelease) throws -> [String: Set<String>] {
        var schemes: [String: Set<String>] = [:]
        let containers = Set(layout.nativeTargets.map(\.project)).union([policy.workspace])
        for container in containers {
            let directory = stage.source.appendingPathComponent(container + "/xcshareddata/xcschemes")
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                where file.pathExtension == "xcscheme" {
                let xml = try WorkspaceSources.xml(at: file)
                let xpath = "//BuildActionEntry[@buildForRunning='YES']/BuildableReference/@BlueprintIdentifier"
                for node in try xml.nodes(forXPath: xpath) {
                    guard let id = node.stringValue else { continue }
                    schemes[id, default: []].insert(file.deletingPathExtension().lastPathComponent)
                }
            }
        }
        return schemes
    }
}
