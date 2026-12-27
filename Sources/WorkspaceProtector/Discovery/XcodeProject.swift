import Foundation

/// Only the project model knows about targets absent from all build schemes.
/// The build settings query supplies the actual Swift module and executable later.
struct ProjectTarget {
    let project: String
    let blueprint: String
    let name: String
    let type: String
    let product: String
    var dependencies = Set<String>()
    var linkedProducts = Set<String>()
    var packageProducts = Set<String>()
    var copies: [String: String] = [:]
    var sources = Set<String>()
    var synchronizedFolders = Set<String>()
    var membershipExceptions = Set<String>()

    func includes(_ path: String) -> Bool {
        if sources.contains(path) { return true }
        let synchronized = synchronizedFolders.contains { path.hasPrefix($0 + "/") }
        let exception = membershipExceptions.contains { path == $0 || path.hasPrefix($0 + "/") }
        return synchronized != exception
    }
}

struct XcodeProject {
    private typealias Object = [String: Any]
    private let path: String
    private let directory: URL
    private let objects: [String: Object]
    private var paths: [String: URL] = [:]
    private var synchronizedGroups: [String: URL] = [:]
    private var visited = Set<String>()

    /// Project SDKs are hints for the first build-settings query. The actual
    /// target platform and paths still come from the evaluated Xcode settings.
    static func platform(in url: URL, configuration: String) throws -> String? {
        let (_, objects, project) = try readObjects(in: url)
        guard let list = project["buildConfigurationList"] as? String,
              let identifiers = objects[list]?["buildConfigurations"] as? [String] else { return nil }
        let configurations = identifiers.compactMap { objects[$0] }
        let available = configurations.compactMap { $0["name"] as? String }.sorted()
        guard let selected = configurations.first(where: { $0["name"] as? String == configuration }) else {
            throw Failure("\(url.lastPathComponent) has no \(configuration) configuration. Available: \(available.joined(separator: ", ")).")
        }
        let settings = selected["buildSettings"] as? Object
        switch settings?["SDKROOT"] as? String {
        case "iphoneos": return "iOS"
        case "macosx": return "macOS"
        case "appletvos": return "tvOS"
        case "watchos": return "watchOS"
        case "xros": return "visionOS"
        default: return nil
        }
    }

    static func collect(_ url: URL, into sources: inout WorkspaceSources) throws -> [ProjectTarget] {
        let (project, _, root) = try read(url, into: &sources)
        guard let targets = root["targets"] as? [String] else { throw Failure("Missing targets in \(url.path).") }
        try project.collectPackages(in: root, into: &sources)
        try sources.includeTestPlans(in: url, relativeTo: project.directory)
        let inventory = try targets.map { try project.target($0, sources: sources) }
        return inventory
    }

    private static func read(_ url: URL, into sources: inout WorkspaceSources) throws -> (Self, Object, Object) {
        let (contents, objects, root) = try readObjects(in: url)
        guard let group = root["mainGroup"] as? String else { throw Failure("Missing main group.") }
        let directory = url.deletingLastPathComponent()
        let path = try sources.relativePath(url)
        var project = Self(path: path, directory: directory, objects: objects)
        try project.collectGroup(group, parent: directory, into: &sources)
        return (project, contents, root)
    }

    private static func readObjects(in url: URL) throws -> (Object, [String: Object], Object) {
        let file = url.appendingPathComponent("project.pbxproj")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
        guard let contents = plist as? Object, let id = contents["rootObject"] as? String,
              let objects = contents["objects"] as? [String: Object], let root = objects[id],
              (root["projectDirPath"] as? String ?? "").isEmpty else {
            throw Failure("Unsupported or malformed project at \(file.path).")
        }

        return (contents, objects, root)
    }

    private func object(_ id: String) throws -> Object {
        guard let object = objects[id] else { throw Failure("Missing project object \(id) in \(path).") }
        return object
    }

    private mutating func collectGroup(_ id: String, parent: URL, into sources: inout WorkspaceSources) throws {
        guard visited.insert(id).inserted else { throw Failure("Ambiguous project group membership for \(id) in \(path).") }
        let item = try object(id)
        let tree = item["sourceTree"] as? String ?? "<group>"
        if ["SDKROOT", "DEVELOPER_DIR", "BUILT_PRODUCTS_DIR", "TOOLCHAIN_DIR", "PLATFORM_DIR"].contains(tree) { return }
        let component = item["path"] as? String ?? ""
        guard ["<group>", "SOURCE_ROOT"].contains(tree), !component.hasPrefix("/"), !component.contains("$(") else {
            throw Failure("Unsupported project reference \(tree):\(component) in \(path).")
        }
        let base = tree == "SOURCE_ROOT" ? directory : parent
        let url = component.isEmpty ? base : base.appendingPathComponent(component).standardized
        switch item["isa"] as? String {
        case "PBXGroup", "PBXVariantGroup", "XCVersionGroup":
            for child in item["children"] as? [String] ?? [] {
                try collectGroup(child, parent: url, into: &sources)
            }
        case "PBXFileSystemSynchronizedRootGroup", "PBXFileReference":
            guard !component.isEmpty else { throw Failure("Missing file path for \(id) in \(path).") }
            if component == ".gitignore" { return }
            try sources.includeReference(url)
            paths[id] = url
            if item["isa"] as? String == "PBXFileSystemSynchronizedRootGroup" {
                synchronizedGroups[id] = url
            }
        default:
            throw Failure("Unsupported group entry \(id) in \(path).")
        }
    }

    private func collectPackages(in project: Object, into sources: inout WorkspaceSources) throws {
        for reference in project["packageReferences"] as? [String] ?? [] {
            let package = try object(reference)
            if package["isa"] as? String == "XCRemoteSwiftPackageReference" { continue }
            guard let relative = package["relativePath"] as? String, !relative.hasPrefix("/") else {
                throw Failure("Use a relative local package path for \(reference) in \(path).")
            }
            try sources.includePackage(directory.appendingPathComponent(relative))
        }
    }

    private func target(_ id: String, sources: WorkspaceSources) throws -> ProjectTarget {
        let item = try object(id)
        let name = item["name"] as? String ?? id
        guard item["isa"] as? String == "PBXNativeTarget", let type = item["productType"] as? String,
              let reference = item["productReference"] as? String, let product = try object(reference)["path"] as? String else {
            throw Failure("Cannot determine protection for \(path) target \(name). Expected a native target with a product.")
        }
        var target = ProjectTarget(project: path, blueprint: id, name: name, type: type, product: product)
        try collectDependencies(of: item, into: &target)
        try collectPhases(of: item, into: &target, sources: sources)
        try collectMembership(of: item, into: &target, sources: sources)
        return target
    }

    private func collectDependencies(of item: Object, into target: inout ProjectTarget) throws {
        for id in item["dependencies"] as? [String] ?? [] {
            let dependency = try object(id)
            if let local = dependency["target"] as? String {
                target.dependencies.insert(local)
            } else if let proxy = dependency["targetProxy"] as? String,
                      let remote = try object(proxy)["remoteGlobalIDString"] as? String {
                target.dependencies.insert(remote)
            } else if let product = dependency["productRef"] as? String {
                try collectPackageProduct(product, into: &target)
            } else {
                throw Failure("Unresolved dependency \(id) on \(target.name) in \(path).")
            }
        }
        for id in item["packageProductDependencies"] as? [String] ?? [] {
            try collectPackageProduct(id, into: &target)
        }
    }

    private func collectPackageProduct(_ id: String, into target: inout ProjectTarget) throws {
        let product = try object(id)
        guard let name = product["productName"] as? String else {
            throw Failure("Unknown package product \(id) in \(path).")
        }
        target.packageProducts.insert(name)
    }

    private func collectPhases(of item: Object, into target: inout ProjectTarget, sources: WorkspaceSources) throws {
        for id in item["buildPhases"] as? [String] ?? [] {
            let phase = try object(id)
            let kind = phase["isa"] as? String
            for file in phase["files"] as? [String] ?? [] {
                let buildFile = try object(file)
                if let product = buildFile["productRef"] as? String {
                    try collectPackageProduct(product, into: &target)
                }
                guard let reference = buildFile["fileRef"] as? String else { continue }
                let ref = try object(reference)
                if kind == "PBXSourcesBuildPhase", let url = paths[reference], url.pathExtension == "swift" {
                    target.sources.insert(try sources.relativePath(url))
                }
                guard ref["sourceTree"] as? String == "BUILT_PRODUCTS_DIR", let name = ref["path"] as? String else { continue }
                target.linkedProducts.insert(name)
                if kind == "PBXCopyFilesBuildPhase" {
                    guard let destination = phase["dstSubfolderSpec"] as? String,
                          (phase["dstPath"] as? String ?? "").isEmpty else {
                        throw Failure("Unsupported copy destination for \(name) in \(target.name).")
                    }
                    target.copies[name] = destination
                }
            }
        }
    }

    private func collectMembership(of item: Object, into target: inout ProjectTarget, sources: WorkspaceSources) throws {
        for id in item["fileSystemSynchronizedGroups"] as? [String] ?? [] {
            guard let folder = synchronizedGroups[id] else { throw Failure("Missing synchronized folder \(id) for \(target.name).") }
            target.synchronizedFolders.insert(try sources.relativePath(folder))
        }
        for (id, folder) in synchronizedGroups {
            let group = try object(id)
            for exception in group["exceptions"] as? [String] ?? [] {
                let rule = try object(exception)
                guard rule["target"] as? String == target.blueprint else { continue }
                for member in rule["membershipExceptions"] as? [String] ?? [] {
                    let entry = try sources.relativePath(folder.appendingPathComponent(member))
                    target.membershipExceptions.insert(entry)
                }
            }
        }
    }
}

extension XcodeProject {
    /// Resolve file references against the original groups before moving files.
    /// A basename alone is ambiguous across targets and local packages.
    static func updateSources(in url: URL, root: URL, plan: SourceFilePlan) throws {
        var sources = WorkspaceSources(root: root)
        let (project, contents, _) = try read(url, into: &sources)
        var updated = project.objects
        project.updateFileReferences(in: &updated, plan: plan)
        project.updateSynchronizedFolders(in: &updated, plan: plan)
        guard !NSDictionary(dictionary: project.objects).isEqual(to: updated) else { return }
        var payload = contents
        payload["objects"] = updated
        let data = try PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0)
        try data.write(to: url.appendingPathComponent("project.pbxproj"), options: .atomic)
    }

    private func updateFileReferences(in updated: inout [String: Object], plan: SourceFilePlan) {
        var removed = Set<String>()
        for (id, file) in paths {
            guard let path = objects[id]?["path"] as? String else { continue }
            guard let replacement = plan.outputReference(to: file, writtenAs: path) else {
                removed.insert(id)
                continue
            }
            if replacement != path {
                updated[id]?["path"] = replacement
                if objects[id]?["name"] as? String == file.lastPathComponent {
                    updated[id]?["name"] = (replacement as NSString).lastPathComponent
                }
            }
        }
        if !removed.isEmpty { removeReferences(removed, from: &updated) }
    }

    /// A group contains file references, while each target's build phase
    /// can have its own build file pointing to the same reference.
    private func removeReferences(_ references: Set<String>, from updated: inout [String: Object]) {
        let buildFiles = Set(objects.compactMap { id, item -> String? in
            guard item["isa"] as? String == "PBXBuildFile", let file = item["fileRef"] as? String,
                  references.contains(file) else { return nil }
            return id
        })
        for (id, item) in objects {
            if let children = item["children"] as? [String] {
                updated[id]?["children"] = children.filter { !references.contains($0) }
            }
            if let files = item["files"] as? [String] {
                updated[id]?["files"] = files.filter { !buildFiles.contains($0) }
            }
        }
        for id in references.union(buildFiles) { updated.removeValue(forKey: id) }
    }

    private func updateSynchronizedFolders(in updated: inout [String: Object], plan: SourceFilePlan) {
        for (id, folder) in synchronizedGroups {
            func outputPath(_ path: String) -> String? {
                let file = folder.appendingPathComponent(path)
                return plan.outputReference(to: file, writtenAs: path)
            }

            let exceptions = objects[id]?["exceptions"] as? [String] ?? []
            for rule in [id] + exceptions {
                guard let settings = objects[rule] else { continue }
                if let members = settings["membershipExceptions"] as? [String] {
                    updated[rule]?["membershipExceptions"] = members.compactMap(outputPath)
                }
                for (key, value) in settings where key == "explicitFileTypes" || key.hasSuffix("ByRelativePath") {
                    guard let entries = value as? Object else { continue }
                    var replacements: Object = [:]
                    for (path, options) in entries {
                        if let destination = outputPath(path) { replacements[destination] = options }
                    }
                    updated[rule]?[key] = replacements
                }
            }
        }
    }
}
