import Foundation

extension WorkspaceDiscovery {
    /// Compare physical locations. Foundation and Xcode can spell the same
    /// temporary directory with either /private/tmp or /tmp.
    func validateIndex(_ providers: Set<CompilationRecords.Provider>, in stage: StagedRelease,
                       required role: DiscoveredTarget.Role, derivedData: URL? = nil) throws {
        let prefix = stage.source.canonical.path + "/"
        let output = (derivedData ?? stage.output).canonical.path + "/"
        let owned = Dictionary(uniqueKeysWithValues: targets.map { ($0.module, $0) })
        var indexed: [String: Set<String>] = [:]
        for provider in providers {
            guard provider.path.hasPrefix(prefix) else {
                // Xcode emits generated Swift under DerivedData. An owned
                // target reading directly from the checkout would escape edits.
                if owned[provider.module] != nil, !provider.path.hasPrefix(output) {
                    throw Failure("Module \(provider.module) compiled Swift outside the release: \(provider.path)")
                }
                continue
            }
            let file = String(provider.path.dropFirst(prefix.count))
            guard let target = owned[provider.module],
                  target.role == .protected || target.role == .referenceClient || target.role == .buildDependency else {
                throw Failure("Unexpected module \(provider.module) compiled staged source \(file).")
            }
            indexed[provider.module, default: []].insert(file)
        }

        for target in targets {
            let actual = indexed[target.module, default: []]
            let expected = Set(target.sources)
            if let extra = actual.subtracting(expected).sorted().first {
                throw Failure("Unexpected Swift source in \(target.module): \(extra). Check target membership.")
            }
            if target.role == role, let missing = expected.subtracting(actual).sorted().first {
                throw Failure("No compiler record for \(target.module) / \(missing). Check scheme, destination and source exclusions.")
            }
        }
    }

    func validateProducts(in directory: URL) throws {
        for path in plan.products {
            let binary = directory.appendingPathComponent(path)
            let properties = try? binary.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard binary.isInside(directory), properties?.isRegularFile == true, (properties?.fileSize ?? 0) > 0 else {
                throw Failure("Missing or invalid discovered product \(path).")
            }
        }
    }
}
