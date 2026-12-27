import Foundation

/// One plan drives physical file changes, Xcode references and the expected
/// target membership. A shared file is moved or removed only once.
struct SourceFilePlan {
    private enum Change {
        case rename(String)
        case remapEntryPoint(String)
        case remove
    }

    private(set) var originalsByAlias: [String: String] = [:]
    private var changes: [String: Change] = [:]
    private let inventory: WorkspaceDiscovery
    private let stage: StagedRelease

    static func plan(for inventory: WorkspaceDiscovery, in stage: StagedRelease,
                     removing configurationFiles: Set<String>, ids: DiagnosticIDs?) throws -> Self {
        var plan = Self(inventory: inventory, stage: stage)
        for path in inventory.productionSources {
            if configurationFiles.contains(path) {
                plan.changes[path] = .remove
            } else if let ids {
                try plan.assignAlias(to: path, ids: ids)
            }
        }
        return plan
    }

    /// Keep the project's relative path to the enclosing folder. A nil
    /// result means the project must also drop the reference.
    func outputReference(to file: URL, writtenAs reference: String) -> String? {
        let sourcePath = stage.relativePath(file.standardized)
        let output = rewrittenPath(reference, for: sourcePath)
        return output
    }

    func apply() throws {
        guard !changes.isEmpty else { return }
        for path in inventory.projects {
            let bundle = stage.source.appendingPathComponent(path)
            try XcodeProject.updateSources(in: bundle, root: stage.source, plan: self)
        }
        for (path, change) in changes {
            let file = stage.source.appendingPathComponent(path)
            try apply(change, to: file)
        }
        try verifyMembership()
    }

    private func apply(_ change: Change, to file: URL) throws {
        switch change {
        case .remove:
            try FileManager.default.removeItem(at: file)
        case .rename(let alias):
            let destination = file.deletingLastPathComponent().appendingPathComponent(alias)
            try FileManager.default.moveItem(at: file, to: destination)
        case .remapEntryPoint(let alias):
            try concealEntryPoint(file, as: alias)
        }
    }

    private mutating func assignAlias(to path: String, ids: DiagnosticIDs) throws {
        let name = ids.identifier(.file, for: path) + ".swift"
        let file = stage.source.appendingPathComponent(path)
        let destination = file.deletingLastPathComponent().appendingPathComponent(name)
        guard originalsByAlias[name] == nil, !FileManager.default.fileExists(atPath: destination.path) else {
            throw Failure("Conflicting protected filename for \(path).")
        }
        originalsByAlias[name] = path
        changes[path] = file.lastPathComponent == "main.swift" ? .remapEntryPoint(name) : .rename(name)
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

    private func rewrittenPath(_ path: String, for sourcePath: String) -> String? {
        switch changes[sourcePath] {
        case .remove: return nil
        case .rename(let alias):
            guard let last = path.lastIndex(of: "/") else { return alias }
            let replacement = String(path[...last]) + alias
            return replacement
        case .remapEntryPoint, nil: return path
        }
    }

    private func outputPaths(for sources: [String]) -> Set<String> {
        let paths = Set(sources.compactMap { rewrittenPath($0, for: $0) })
        return paths
    }

    /// A build can succeed even when an ordinary source silently disappears
    /// from a synchronized folder or package target.
    private func verifyMembership() throws {
        let layout = try WorkspaceLayout.read(root: stage.source, workspace: inventory.workspace, additionalInputs: [])
        let paths = outputPaths(for: stage.swiftFiles.map(stage.relativePath))
        for target in inventory.targets where target.role == .protected {
            let expected = outputPaths(for: target.sources)
            let actual: Set<String>
            if let native = layout.nativeTargets.first(where: { $0.project == target.container && $0.name == target.name }) {
                actual = paths.filter(native.includes)
            } else if let package = layout.packages.first(where: { $0.manifest == target.container }),
                      package.targets.contains(where: { $0.name == target.name }) {
                actual = package.files[target.name, default: []]
            } else {
                throw Failure("Lost target \(target.name) after updating source files.")
            }
            guard expected == actual else {
                throw Failure("Source membership changed for \(target.name) after updating files. Check explicit file lists.")
            }
        }
    }
}
