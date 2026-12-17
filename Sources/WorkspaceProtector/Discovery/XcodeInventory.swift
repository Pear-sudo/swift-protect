import Foundation

/// Discovery and compilation share package pins, destination and configuration.
struct XcodeWorkspace {
    let stage: StagedRelease
    let policy: ReleasePolicy
    let cache: WorkspaceCache

    var bundle: URL { stage.source.appendingPathComponent(policy.workspace) }

    private var resolvedPackages: URL {
        let workspace = bundle.pathExtension == "xcodeproj" ? bundle.appendingPathComponent("project.xcworkspace") : bundle
        return workspace.appendingPathComponent("xcshareddata/swiftpm/Package.resolved")
    }

    private var workspaceArguments: [String] {
        let packages = policy.packageCache ?? cache.packages
        var arguments = [bundle.pathExtension == "xcodeproj" ? "-project" : "-workspace", bundle.path,
                         "-clonedSourcePackagesDirPath", packages.path]
        let explicitCache = policy.packageCache != nil
        if explicitCache || FileManager.default.fileExists(atPath: resolvedPackages.path) {
            arguments.append("-disableAutomaticPackageResolution")
        }
        if explicitCache || cache.hasResolved(resolvedPackages) {
            arguments.append("-skipPackageUpdates")
        }
        return arguments
    }

    func arguments(for scheme: String, destination: String, derived: URL) -> [String] {
        let selection = destination == "automatic" ? [] : ["-destination", destination]
        let arguments = workspaceArguments + selection + ["-scheme", scheme, "-configuration", policy.configuration,
                                                         "-derivedDataPath", derived.path]
        return arguments
    }

    func schemeNames() throws -> Set<String> {
        struct Listing: Decodable {
            struct Workspace: Decodable { let schemes: [String] }
            let workspace: Workspace?
            let project: Workspace?
        }
        let output = try Command.run("xcodebuild", workspaceArguments + ["-list", "-json"], in: stage.source, capture: true)
        let listing = try JSONDecoder().decode(Listing.self, from: output)
        if policy.packageCache == nil { try cache.recordResolution(resolvedPackages) }
        let names = Set(listing.workspace?.schemes ?? listing.project?.schemes ?? [])
        return names
    }

    /// A normal scheme omits dependencies from -showBuildSettings. Give
    /// each native target its own entry in a temporary metadata-only scheme.
    func settings(for targets: [ProjectTarget]) throws -> [String: TargetSettings] {
        guard !targets.isEmpty else { return [:] }
        let name = "Discovery-\(UUID().uuidString)"
        let directory = bundle.appendingPathComponent("xcshareddata/xcschemes")
        let file = directory.appendingPathComponent(name + ".xcscheme")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let scheme = inventoryScheme(targets)
        try scheme.write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }

        let derived = stage.output.appendingPathComponent("DiscoveryBuild")
        let args = arguments(for: name, destination: policy.destination, derived: derived) + BuildSigning.disabled.overrides
        let output = try Command.run("xcodebuild", args + ["-showBuildSettings", "-json"], in: stage.source, capture: true)
        let settings = try TargetSettings.read(output, targets: targets, source: stage.source)
        return settings
    }

    private func inventoryScheme(_ targets: [ProjectTarget]) -> Data {
        let scheme = XMLElement(name: "Scheme")
        scheme.setAttributesWith(["version": "1.7"])
        let build = XMLElement(name: "BuildAction")
        build.setAttributesWith(["parallelizeBuildables": "YES", "buildImplicitDependencies": "YES"])
        let entries = XMLElement(name: "BuildActionEntries")
        let depth = policy.workspace.split(separator: "/").count - 1
        for target in targets {
            let entry = XMLElement(name: "BuildActionEntry")
            entry.setAttributesWith(["buildForRunning": "YES", "buildForProfiling": "YES", "buildForArchiving": "YES",
                                     "buildForTesting": "YES", "buildForAnalyzing": "YES"])
            let reference = XMLElement(name: "BuildableReference")
            let location = "container:" + String(repeating: "../", count: depth) + target.project
            reference.setAttributesWith(["BuildableIdentifier": "primary", "BlueprintIdentifier": target.blueprint,
                                         "BuildableName": target.product, "BlueprintName": target.name, "ReferencedContainer": location])
            entry.addChild(reference)
            entries.addChild(entry)
        }
        build.addChild(entries)
        scheme.addChild(build)
        let data = XMLDocument(rootElement: scheme).xmlData
        return data
    }
}

struct TargetSettings {
    let module: String
    let platform: String
    let directory: String
    let executable: String?
    private let settings: [String: String]
    var productName: String? { settings["FULL_PRODUCT_NAME"] }
    var isStaticLibrary: Bool { settings["MACH_O_TYPE"] == "staticlib" }

    /// Only installable app targets produce an application archive. Use the
    /// evaluated platform so a destination specified by device ID works too.
    var archivableApplication: String? {
        guard settings["PRODUCT_TYPE"] == "com.apple.product-type.application",
              settings["SKIP_INSTALL"] != "YES",
              settings["PLATFORM_NAME"]?.hasSuffix("simulator") == false,
              let productName, productName.hasSuffix(".app") else { return nil }
        let application = directory + "/" + productName
        return application
    }

    /// These files can be required by Xcode without appearing in a project
    /// group. Use the evaluated setting so configuration overrides take effect.
    func supportingFiles() throws -> [URL] {
        guard let path = settings["PROJECT_DIR"] else { throw Failure("Missing project directory for \(module).") }
        let project = URL(fileURLWithPath: path, isDirectory: true)
        let keys = ["INFOPLIST_FILE", "CODE_SIGN_ENTITLEMENTS", "SWIFT_OBJC_BRIDGING_HEADER",
                    "GCC_PREFIX_HEADER", "MODULEMAP_FILE"]
        let files = keys.compactMap { key -> URL? in
            guard let value = settings[key], !value.isEmpty else { return nil }
            let url = URL(fileURLWithPath: value, relativeTo: project).absoluteURL.standardized
            return url
        }
        return files
    }

    private struct Entry: Decodable {
        let target: String
        let buildSettings: [String: String]
    }

    static func read(_ output: Data, targets: [ProjectTarget], source: URL) throws -> [String: Self] {
        let entries = try JSONDecoder().decode([Entry].self, from: output)
        var result: [String: Self] = [:]
        for target in targets {
            let project = source.appendingPathComponent(target.project).canonical.path
            let matches = entries.filter { entry in
                guard entry.target == target.name, let file = entry.buildSettings["PROJECT_FILE_PATH"] else { return false }
                return URL(fileURLWithPath: file).canonical.path == project
            }
            guard matches.count == 1, let entry = matches.first, result[target.blueprint] == nil else {
                throw Failure("Expected unique Xcode settings for \(target.project) / \(target.name). Found \(matches.count).")
            }
            result[target.blueprint] = try resolve(entry)
        }
        return result
    }

    private static func resolve(_ entry: Entry) throws -> Self {
        let settings = entry.buildSettings
        guard let module = settings["PRODUCT_MODULE_NAME"], !module.isEmpty,
              let platform = settings["PLATFORM_DISPLAY_NAME"], !platform.isEmpty,
              let directory = settings["TARGET_BUILD_DIR"], let products = settings["BUILD_DIR"] else {
            throw Failure("Incomplete product settings for \(entry.target).")
        }
        let folder = URL(fileURLWithPath: directory).canonical
        let root = URL(fileURLWithPath: products).canonical
        guard folder.isInside(root) else { throw Failure("Product outside Build/Products for \(entry.target): \(directory)") }
        let relative = folder.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
        let binary = settings["MACH_O_TYPE"] == "staticlib" ? nil : settings["EXECUTABLE_PATH"]
        let result = Self(module: module, platform: platform, directory: relative, executable: binary, settings: settings)
        return result
    }

    func embeddedProduct(_ product: Self, destination: String) throws -> String {
        let folders = ["10": "FRAMEWORKS_FOLDER_PATH", "13": "PLUGINS_FOLDER_PATH"]
        guard let key = folders[destination], let folder = settings[key], let executable = product.executable else {
            throw Failure("Cannot resolve embedded product \(product.module) in \(module), copy destination \(destination).")
        }
        let path = "\(directory)/\(folder)/\(executable)"
        return path
    }
}
