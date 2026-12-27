import Foundation

/// One plan drives physical file changes, Xcode references and the expected
/// target membership. A shared file is moved or removed only once.
struct SourceFilePlan {
    enum Change {
        case rename(String)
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

    func change(for file: URL) -> Change? {
        let path = stage.relativePath(file.standardized)
        return changes[path]
    }

    func apply() throws {
        guard !changes.isEmpty || !originalsByAlias.isEmpty else { return }
        for path in inventory.projects {
            let bundle = stage.source.appendingPathComponent(path)
            try XcodeProject.updateSources(in: bundle, root: stage.source, plan: self)
        }
        for (path, change) in changes {
            let file = stage.source.appendingPathComponent(path)
            switch change {
            case .remove:
                try FileManager.default.removeItem(at: file)
            case .rename(let alias):
                let destination = file.deletingLastPathComponent().appendingPathComponent(alias)
                try FileManager.default.moveItem(at: file, to: destination)
            }
        }
        for (alias, path) in originalsByAlias where changes[path] == nil {
            try concealEntryPoint(stage.source.appendingPathComponent(path), as: alias)
        }
        try verifyMembership()
    }

    private mutating func assignAlias(to path: String, ids: DiagnosticIDs) throws {
        let name = ids.identifier(.file, for: path) + ".swift"
        let file = stage.source.appendingPathComponent(path)
        let destination = file.deletingLastPathComponent().appendingPathComponent(name)
        guard originalsByAlias[name] == nil, !FileManager.default.fileExists(atPath: destination.path) else {
            throw Failure("Conflicting protected filename for \(path).")
        }
        originalsByAlias[name] = path
        if file.lastPathComponent != "main.swift" { changes[path] = .rename(name) }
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

    private func outputPath(for path: String) -> String? {
        switch changes[path] {
        case .remove: return nil
        case .rename(let alias):
            let url = stage.source.appendingPathComponent(path).deletingLastPathComponent().appendingPathComponent(alias)
            return stage.relativePath(url)
        case nil: return path
        }
    }

    /// A build can succeed even when an ordinary source silently disappears
    /// from a synchronized folder or package target.
    private func verifyMembership() throws {
        let layout = try WorkspaceLayout.read(root: stage.source, workspace: inventory.workspace, additionalInputs: [])
        let paths = stage.swiftFiles.map(stage.relativePath).compactMap(outputPath)
        for target in inventory.targets where target.role == .protected {
            let expected = Set(target.sources.compactMap(outputPath))
            let actual: Set<String>
            if let native = layout.nativeTargets.first(where: { $0.project == target.container && $0.name == target.name }) {
                actual = Set(paths.filter(native.includes))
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
