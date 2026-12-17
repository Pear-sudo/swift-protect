import Foundation

/// The physical files needed to open a private copy of a workspace. Paths
/// keep their layout relative to the checkout, including sibling projects.
struct WorkspaceSources {
    let root: URL
    private var references = Set<String>()
    private(set) var projects = Set<URL>()
    private(set) var packages = Set<URL>()

    init(root: URL) { self.root = root.canonical }

    /// Retain only the outermost inputs, independent of reference order.
    /// A project can list thousands of individual files in a single group.
    var inputs: Set<String> {
        let roots = references.filter { path in
            for separator in path.indices where path[separator] == "/" {
                if references.contains(String(path[..<separator])) { return false }
            }
            return true
        }
        return roots
    }

    mutating func collect(workspace: String, additionalInputs: [String]) throws {
        let bundle = try include(root.appendingPathComponent(workspace))
        for path in additionalInputs { try include(root.appendingPathComponent(path)) }

        if bundle.pathExtension == "xcodeproj" {
            projects.insert(bundle)
            return
        }
        for reference in try Self.references(in: bundle) { try includeReference(reference) }
    }

    static func commonRoot(of bundle: URL) throws -> URL {
        var root = bundle.deletingLastPathComponent()
        for reference in try references(in: bundle) {
            while root.path != "/", !reference.isInside(root) {
                root = root.deletingLastPathComponent()
            }
        }
        return root
    }

    static func projectReferences(in bundle: URL) throws -> [URL] {
        let projects = try references(in: bundle).filter { $0.pathExtension == "xcodeproj" }
        return projects
    }

    private static func references(in bundle: URL) throws -> [URL] {
        if bundle.pathExtension == "xcodeproj" { return [bundle] }
        let directory = bundle.deletingLastPathComponent()
        let contents = bundle.appendingPathComponent("contents.xcworkspacedata")
        let document = try xml(at: contents)
        guard let workspace = document.rootElement(), workspace.name == "Workspace" else {
            throw Failure("Invalid workspace at \(contents.path)")
        }
        let files = try references(in: workspace, group: directory, container: directory)
        return files
    }

    private static func references(in element: XMLElement, group: URL, container: URL) throws -> [URL] {
        var paths: [URL] = []
        for case let child as XMLElement in element.children ?? [] {
            guard let location = child.attribute(forName: "location")?.stringValue else {
                throw Failure("Missing workspace location for \(child.name ?? "reference").")
            }
            let path = try resolve(location, group: group, container: container)
            switch child.name {
            case "Group": paths += try references(in: child, group: path, container: container)
            case "FileRef": paths.append(path)
            default: throw Failure("Unsupported workspace element at \(location).")
            }
        }
        return paths
    }

    static func resolve(_ location: String, group: URL, container: URL) throws -> URL {
        let parts = location.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, ["group", "container"].contains(parts[0]), !parts[1].hasPrefix("/") else {
            throw Failure("Use a relocatable group: or container: reference in the workspace: \(location)")
        }
        let base = parts[0] == "group" ? group : container
        let url = base.appendingPathComponent(String(parts[1])).standardized
        return url
    }

    static func xml(at url: URL) throws -> XMLDocument {
        let document = try XMLDocument(contentsOf: url, options: [.nodeLoadExternalEntitiesNever])
        return document
    }

    mutating func includeTestPlans(in bundle: URL, relativeTo directory: URL) throws {
        let schemes = bundle.appendingPathComponent("xcshareddata/xcschemes")
        guard FileManager.default.fileExists(atPath: schemes.path) else { return }
        for file in try FileManager.default.contentsOfDirectory(at: schemes, includingPropertiesForKeys: nil)
            where file.pathExtension == "xcscheme" {
            let document = try Self.xml(at: file)
            for node in try document.nodes(forXPath: "//TestPlanReference/@reference") {
                guard let location = node.stringValue else { continue }
                let path = try Self.resolve(location, group: directory, container: directory)
                try include(path)
            }
        }
    }

    mutating func includeReference(_ path: URL) throws {
        let url = try checked(path)
        if url.pathExtension == "xcworkspace" {
            throw Failure("Unsupported nested workspace at \(url.path). Reference its projects directly.")
        } else if url.pathExtension == "xcodeproj" {
            projects.insert(try include(url))
        } else if url.lastPathComponent == "Package.swift" {
            try includePackage(url.deletingLastPathComponent())
        } else if FileManager.default.fileExists(atPath: url.appendingPathComponent("Package.swift").path) {
            try includePackage(url)
        } else {
            try include(url)
        }
    }

    mutating func includePackage(_ directory: URL) throws {
        let manifest = try include(directory.appendingPathComponent("Package.swift"))
        packages.insert(manifest.deletingLastPathComponent())
    }

    mutating func stageSupportingFiles(_ files: [URL], in stage: StagedRelease, derivedData: URL) throws {
        let manager = FileManager.default
        for file in files {
            guard file.isInside(stage.source) else {
                if file.isInside(derivedData) { continue } // Generated by the build.
                throw Failure("Build setting refers outside the staged checkout: \(file.path)")
            }
            if manager.fileExists(atPath: file.path) { continue }

            let original = try include(root.appendingPathComponent(stage.relativePath(file)))
            guard original.pathExtension != "swift", try original.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw Failure("Expected a supporting file at \(original.path).")
            }
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(at: original, to: file)
        }
    }

    /// Reject aliases that would leave the checkout or point back to the
    /// developer's original sources after staging.
    func checked(_ path: URL) throws -> URL {
        let written = path.standardized
        let url = written.canonical
        guard url.isInside(root), written.path == url.path || Self.isPhysicalPath(written.path) else {
            throw Failure("Workspace input must stay inside the source root without symlinks: \(path.path)")
        }
        let relative = url.pathComponents.dropFirst(root.pathComponents.count)
        guard Set(relative).isDisjoint(with: [".git", ".build", ".release-keys", WorkspaceCache.folderName, "xcuserdata", "DerivedData"]) else {
            throw Failure("Refusing private or generated workspace input: \(url.path)")
        }
        return url
    }

    /// SwiftPM can return the physical spelling of a checkout in a macOS
    /// temporary directory, while Foundation shortens its system prefix.
    private static func isPhysicalPath(_ path: String) -> Bool {
        guard let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        let unchanged = String(cString: resolved) == path
        return unchanged
    }

    func relativePath(_ path: URL) throws -> String {
        let url = try checked(path)
        let relative = url.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
        return relative
    }

    @discardableResult
    mutating func include(_ path: URL) throws -> URL {
        let url = try checked(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw Failure("Missing workspace input: \(url.path)")
        }
        let relative = try relativePath(url)
        references.insert(relative)
        return url
    }
}
