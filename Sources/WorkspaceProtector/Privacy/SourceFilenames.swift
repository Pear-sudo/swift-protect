import Foundation

/// A file shared across targets moves once. Files with equal basenames in
/// different directories get independent names, including package entry points.
struct SourceFilenames {
    let originalsByAlias: [String: String]
    private let aliasesByPath: [String: String]
    private let inventory: WorkspaceDiscovery
    private let stage: StagedRelease

    static func plan(for build: WorkspaceBuild, ids: DiagnosticIDs) throws -> Self {
        let inventory = build.discovery
        var originals: [String: String] = [:]
        var aliases: [String: String] = [:]
        for path in inventory.productionSources {
            let name = ids.identifier(.file, for: path) + ".swift"
            let file = build.stage.source.appendingPathComponent(path)
            let destination = file.deletingLastPathComponent().appendingPathComponent(name)
            guard originals[name] == nil, !FileManager.default.fileExists(atPath: destination.path) else {
                throw Failure("Conflicting protected filename for \(path).")
            }
            aliases[file.path] = name
            originals[name] = path
        }
        let plan = Self(originalsByAlias: originals, aliasesByPath: aliases, inventory: inventory, stage: build.stage)
        return plan
    }

    func alias(for file: URL) -> String? {
        guard file.lastPathComponent != "main.swift" else { return nil }
        let name = aliasesByPath[file.standardized.path]
        return name
    }

    func apply() throws {
        for path in inventory.projects {
            let bundle = stage.source.appendingPathComponent(path)
            try XcodeProject.renameSources(in: bundle, root: stage.source, filenames: self)
        }

        var replacements: [String: String] = [:]
        for (alias, path) in originalsByAlias {
            let file = stage.source.appendingPathComponent(path)
            if file.lastPathComponent == "main.swift" {
                try concealEntryPoint(file, as: alias)
                continue
            }
            let destination = file.deletingLastPathComponent().appendingPathComponent(alias)
            try FileManager.default.moveItem(at: file, to: destination)
            replacements[path] = stage.relativePath(destination)
        }
        try verifyMembership(after: replacements)
    }

    /// Swift recognizes top-level executable code by the physical name
    /// main.swift. Change its compiler-visible source location independently.
    private func concealEntryPoint(_ file: URL, as alias: String) throws {
        let source = try String(contentsOf: file, encoding: .utf8)
        let directive = "#sourceLocation(file: \"\(alias)\", line: 1)\n"
        guard !source.hasPrefix("#!"), !source.contains("#sourceLocation(") else {
            throw Failure("Cannot remap the source location of \(file.path).")
        }
        try (directive + source).write(to: file, atomically: true, encoding: .utf8)
    }

    /// Re-read the actual staged metadata. A build alone could succeed with a
    /// file silently disappearing from a synchronized folder or package target.
    private func verifyMembership(after changes: [String: String]) throws {
        let layout = try WorkspaceLayout.read(root: stage.source, workspace: inventory.workspace, additionalInputs: [])
        let paths = stage.swiftFiles.map { stage.relativePath($0) }.map { changes[$0] ?? $0 }
        for target in inventory.targets where target.role == .protected {
            let expected = Set(target.sources.map { changes[$0] ?? $0 })
            let actual: Set<String>
            if let native = layout.nativeTargets.first(where: { $0.project == target.container && $0.name == target.name }) {
                actual = Set(paths.filter(native.includes))
            } else if let package = layout.packages.first(where: { $0.manifest == target.container }),
                      package.targets.contains(where: { $0.name == target.name }) {
                actual = package.files[target.name, default: []]
            } else {
                throw Failure("Lost target \(target.name) after renaming source files.")
            }
            guard expected == actual else {
                throw Failure("Source membership changed for \(target.name) after renaming. Check explicit file lists.")
            }
        }
    }
}
