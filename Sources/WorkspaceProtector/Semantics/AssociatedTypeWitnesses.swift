import IndexStore

/// Decides which declarations must share a name with an associated type.
struct AssociatedTypeWitnesses {
    private var inference = AssociatedTypeInference()
    private var protocolsByType: [String: Set<String>] = [:]
    private var requirementsByProtocol: [String: Set<String>] = [:]
    private var parametersByType: [String: Set<String>] = [:]

    mutating func collect(_ occurrence: borrowing IndexStoreOccurrence, at site: SourceSite,
                          record: String, source: SourceCatalog) {
        if source.strictCandidates == nil {
            inference.collect(occurrence, at: site, record: record, source: source)
        }
        let symbol = occurrence.symbol
        if symbol.kind == .protocol {
            occurrence.relations.forEach { relation in
                if relation.roles.contains(.baseOf) {
                    protocolsByType[relation.symbol.usr.string, default: []].insert(symbol.usr.string)
                }
                return .continue
            }
        }
        guard occurrence.roles.contains(.definition),
              symbol.subKind == .swiftAssociatedtype || symbol.subKind == .swiftGenericTypeParam else { return }

        occurrence.relations.forEach { relation in
            guard relation.roles.contains(.childOf) else { return .continue }
            let owner = relation.symbol.usr.string
            if symbol.subKind == .swiftAssociatedtype {
                requirementsByProtocol[owner, default: []].insert(symbol.usr.string)
            } else {
                parametersByType[owner, default: []].insert(symbol.usr.string)
            }
            return .continue
        }
    }

    func link(in evidence: inout SemanticEvidence, source: SourceCatalog) throws {
        // Swift can omit the relationship when a generic parameter satisfies
        // an associated type by name.
        for (owner, parameters) in parametersByType {
            for requirement in requirements(of: owner) {
                guard let name = evidence.declarations[requirement]?.spelling else { continue }
                for parameter in parameters where evidence.declarations[parameter]?.spelling == name {
                    evidence.relationships[requirement, default: []].insert(parameter)
                    evidence.relationships[parameter, default: []].insert(requirement)
                }
            }
        }
        guard source.strictCandidates == nil else { return }
        bindInheritedNames(in: &evidence, source: source)
        try inference.allowIndependentNames(in: &evidence)
    }

    /// References to a primary associated type inherited by a refining protocol
    /// or inferred on a concrete conformer can lack an index occurrence.
    private func bindInheritedNames(in evidence: inout SemanticEvidence, source: SourceCatalog) {
        for requirement in Set(requirementsByProtocol.values.joined()) {
            guard let name = evidence.declarations[requirement]?.spelling else { continue }
            for site in source.possibleReferences[name] ?? [] where evidence.bindings[site] == nil {
                let qualifier = source.primaryAssociatedTypes[site] ?? source.qualifiedTypes[site] ?? source.explicitBases[site]
                guard let qualifier, let owners = evidence.bindings[qualifier], !owners.isEmpty else { continue }
                let inherited = owners.flatMap { requirements(of: $0) }
                let matching = inherited.filter { evidence.declarations[$0]?.spelling == name }
                guard matching.count == owners.count, Set(matching) == [requirement] else { continue }
                evidence.bindings[site] = [requirement]
                evidence.sites[requirement, default: []].insert(site)
            }
        }
    }

    private func requirements(of type: String) -> Set<String> {
        var pending = protocolsByType[type] ?? []
        var visited: Set<String> = []
        var requirements: Set<String> = []
        while let conformingProtocol = pending.popFirst() {
            if !visited.insert(conformingProtocol).inserted { continue }
            requirements.formUnion(requirementsByProtocol[conformingProtocol] ?? [])
            pending.formUnion(protocolsByType[conformingProtocol] ?? [])
        }
        return requirements
    }
}
