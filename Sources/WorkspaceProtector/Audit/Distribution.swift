import Foundation

/// A release can also build host utilities, detached copies of embedded
/// frameworks and symbol files. Only the payload is part of an app audit.
struct Distribution {
    private let roots: [URL]
    private let ipa: URL?
    let format: String

    init(artifact: URL) throws {
        let artifact = artifact.canonical
        switch artifact.pathExtension {
        case "ipa":
            roots = []
            ipa = artifact
        case "app":
            roots = [artifact]
            ipa = nil
        case "xcarchive":
            let directory = artifact.appendingPathComponent("Products/Applications")
            guard directory.isInside(artifact) else { throw Failure("Invalid archive products path.") }
            let apps = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "app" }.sorted { $0.path < $1.path }
            guard !apps.isEmpty, apps.allSatisfy({ $0.isInside(directory) }) else {
                throw Failure("Expected an app in Products/Applications.")
            }
            roots = apps
            ipa = nil
        default: throw Failure("Specify an .app, .xcarchive or .ipa to audit.")
        }
        format = artifact.pathExtension
    }

    init(plan: BuildPlan, products: URL) throws {
        var apps = Set<URL>()
        var binaries: [URL] = []
        for path in plan.products {
            let file = products.appendingPathComponent(path)
            guard file.isInside(products) else { throw Failure("Invalid product \(path).") }
            binaries.append(file)
            var parent = products
            for component in path.split(separator: "/") {
                parent.appendPathComponent(String(component))
                if parent.pathExtension == "app" {
                    guard parent.isInside(products) else { throw Failure("Invalid bundle \(path).") }
                    apps.insert(parent)
                    break
                }
            }
        }
        roots = apps.isEmpty ? binaries : apps.sorted { $0.path < $1.path }
        ipa = nil
        format = apps.isEmpty ? "products" : "app"
    }

    func visit(_ inspect: (BinaryContents, MachOImage?) throws -> Void) throws {
        var inventory = PayloadInventory()
        func visitFile(_ path: String, _ data: Data) throws {
            let file = BinaryContents(bytes: data, name: path)
            let image = try MachOImage.read(file)
            try inventory.record(file, image: image)
            try inspect(file, image)
        }

        if let ipa {
            try IPAArchive(url: ipa).visit(visitFile)
        } else {
            for root in roots {
                try visitLocal(root, root: root, path: root.lastPathComponent, inspect: visitFile)
            }
        }
        try inventory.validate(requiresApp: format != "products")
    }

    private func visitLocal(_ file: URL, root: URL, path: String,
                            inspect: (String, Data) throws -> Void) throws {
        let attributes = try file.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
        if attributes.isSymbolicLink == true {
            // Versioned macOS bundles link to files that are visited at their real path.
            guard file.isInside(root), FileManager.default.fileExists(atPath: file.path) else {
                throw Failure("Invalid link in distribution at \(path).")
            }
        } else if attributes.isDirectory == true {
            let children = try FileManager.default.contentsOfDirectory(at: file, includingPropertiesForKeys: nil)
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                try visitLocal(child, root: root, path: path + "/" + child.lastPathComponent, inspect: inspect)
            }
        } else if attributes.isRegularFile == true {
            try inspect(path, Data(contentsOf: file, options: .mappedIfSafe))
        } else {
            throw Failure("Unsupported file in distribution at \(path).")
        }
    }
}

/// Reject partial payloads even when they happen to include a loadable framework.
private struct PayloadInventory {
    private var paths = Set<String>()
    private var images = Set<String>()
    private var bundles = Set<String>()
    private var executables: [String: String] = [:]

    mutating func record(_ file: BinaryContents, image: MachOImage?) throws {
        let path = file.name
        guard paths.insert(path).inserted else { throw Failure("Repeated product path \(path).") }
        if image != nil { images.insert(path) }
        let components = path.split(separator: "/")
        for (index, component) in components.dropLast().enumerated()
            where component.hasSuffix(".app") || component.hasSuffix(".appex") || component.hasSuffix(".framework") {
            let bundle = components[...index].joined(separator: "/")
            bundles.insert(bundle)
            guard components.last == "Info.plist" else { continue }
            let suffix = components[(index + 1)...].joined(separator: "/")
            guard suffix == "Info.plist" || suffix == "Contents/Info.plist" ||
                    (suffix.hasPrefix("Versions/") && suffix.hasSuffix("/Resources/Info.plist")) else { continue }
            let plist = try PropertyListSerialization.propertyList(from: file.bytes, format: nil)
            guard let name = (plist as? [String: Any])?["CFBundleExecutable"] as? String,
                  !name.isEmpty, !name.contains("/") else { throw Failure("Missing executable name in \(path).") }
            let parent = suffix == "Contents/Info.plist" ? "Contents/MacOS/" : String(suffix.dropLast("Info.plist".count))
            let directory = suffix.hasPrefix("Versions/") ? String(parent.dropLast("Resources/".count)) : parent
            executables[bundle] = bundle + "/" + directory + name
        }
    }

    func validate(requiresApp: Bool) throws {
        guard !images.isEmpty, !requiresApp || bundles.contains(where: { $0.hasSuffix(".app") }) else {
            throw Failure("No application payload or Mach-O image found.")
        }
        for bundle in bundles.sorted() {
            guard let executable = executables[bundle], images.contains(executable) else {
                throw Failure("Missing bundle metadata or invalid executable for \(bundle).")
            }
        }
    }
}
