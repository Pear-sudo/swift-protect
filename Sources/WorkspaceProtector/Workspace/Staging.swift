import Foundation

struct StagedRelease {
    let output: URL
    let source: URL
    let swiftFiles: [URL]

    func relativePath(_ file: URL) -> String {
        let path = file.pathComponents.dropFirst(source.pathComponents.count).joined(separator: "/")
        return path
    }

    func excludingSkippedTargets(in report: WorkspaceDiscovery) -> Self {
        let excluded = report.excludedTargetSources.union(report.buildDependencyFiles)
        let included = swiftFiles.filter { !excluded.contains(relativePath($0)) }
        let stage = Self(output: output, source: source, swiftFiles: included)
        return stage
    }

    func nonProductFiles(in directories: [String]) throws -> Set<String> {
        guard !directories.isEmpty else { return [] }
        let files = swiftFiles.map(relativePath)
        var result = Set<String>()
        for directory in directories {
            let selected = files.filter { $0.hasPrefix(directory + "/") }
            guard !selected.isEmpty else { throw Failure("No staged Swift sources in non-product directory \(directory).") }
            result.formUnion(selected)
        }
        return result
    }

    static func create(from layout: WorkspaceLayout, source: URL, output: URL) throws -> Self {
        let fm = FileManager.default
        var files: [URL] = []
        for relativePath in layout.sources.inputs.sorted() {
            let destination = source.appendingPathComponent(relativePath)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let original = layout.sources.root.appendingPathComponent(relativePath)
            try copyEntry(from: original, to: destination, swiftFiles: &files)
        }
        for path in layout.packages.flatMap(\.placeholderSources) {
            let file = source.appendingPathComponent(path)
            guard file.isInside(source) else { throw Failure("Invalid package placeholder: \(path)") }
            let folder = file.deletingLastPathComponent()
            let directory = file.pathExtension == "c" ? folder.appendingPathComponent("include") : folder
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: file, options: .withoutOverwriting)
        }
        let stage = Self(output: output, source: source, swiftFiles: files.sorted { $0.path < $1.path })
        return stage
    }

    /// All compiler locations refer to the baseline. Redirect only the writes
    /// so the next incremental build still sees the unmodified originals.
    func copyForRewriting(to directory: URL) throws -> Self {
        try FileManager.default.copyItem(at: source, to: directory)
        let copies = swiftFiles.map { directory.appendingPathComponent(relativePath($0)) }
        let copy = Self(output: output, source: directory, swiftFiles: copies)
        return copy
    }

    private static let omitted = Set([".git", ".build", ".release-keys", ".swift-protect.json", WorkspaceCache.folderName,
                                      ".swiftpm", "DerivedData", "xcuserdata", ".DS_Store", ".claude"])

    private static func copyEntry(from source: URL, to destination: URL, swiftFiles: inout [URL]) throws {
        let info = try source.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
        guard info.isSymbolicLink != true else { throw Failure("Unsupported source symlink: \(source.path)") }
        if info.isDirectory == true {
            try copyTree(from: source, to: destination, swiftFiles: &swiftFiles)
        } else if info.isRegularFile == true {
            try FileManager.default.copyItem(at: source, to: destination)
            if destination.pathExtension == "swift" { swiftFiles.append(destination) }
        } else {
            throw Failure("Unsupported source entry: \(source.path)")
        }
    }

    private static func copyTree(from directory: URL, to destination: URL, swiftFiles: inout [URL]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let children = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for child in children where !omitted.contains(child.lastPathComponent) {
            let target = destination.appendingPathComponent(child.lastPathComponent)
            try copyEntry(from: child, to: target, swiftFiles: &swiftFiles)
        }
    }
}
