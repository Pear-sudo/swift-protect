import IndexStore

struct MemberwiseInitializers {
    private var synthesizedByType: [String: Set<String>] = [:]
    private var ownersByInitializer: [String: Set<String>] = [:]
    private var propertiesByType: [String: [String: Set<String>]] = [:]
    private var typesByProperty: [String: Set<String>] = [:]
    private var requiredLabelsByType: [String: Set<String>] = [:]

    mutating func recordDeclaration(_ occurrence: borrowing IndexStoreOccurrence, at site: SourceSite, source: SourceCatalog) {
        let symbol = occurrence.symbol
        let isInitializer = symbol.kind == .constructor
        guard isInitializer || source.declarations[site] == .storedMemberwiseParameter else { return }
        if isInitializer && !occurrence.roles.contains(.implicit) && !source.regeneratedSites.contains(site) { return }
        occurrence.relations.forEach { relation in
            if relation.roles.contains(.childOf), relation.symbol.kind == .struct {
                let owner = relation.symbol.usr.string
                if isInitializer {
                    synthesizedByType[owner, default: []].insert(symbol.usr.string)
                    ownersByInitializer[symbol.usr.string, default: []].insert(owner)
                    if occurrence.roles.contains(.overrideOf), let start = symbol.name.string.firstIndex(of: "(") {
                        let signature = symbol.name.string[start...].dropFirst().dropLast()
                        requiredLabelsByType[owner, default: []].formUnion(signature.split(separator: ":").map(String.init))
                    }
                } else if symbol.kind == .instanceProperty {
                    typesByProperty[symbol.usr.string, default: []].insert(owner)
                    propertiesByType[owner, default: [:]][symbol.name.string, default: []].insert(symbol.usr.string)
                }
            }
            return .continue
        }
    }

    func property(named name: String, initializedBy targets: Set<CompiledCalls.Target>) -> String? {
        guard targets.count == 1, case let .initializer(usr) = targets.first,
              let owners = ownersByInitializer[usr], owners.count == 1, let owner = owners.first,
              let candidates = propertiesByType[owner]?[name], candidates.count == 1 else { return nil }
        return candidates.first
    }

    /// A protocol initializer implemented by memberwise synthesis ties its
    /// label to every conformer's stored property. Resolve the entire group
    /// before allowing any of those properties to change.
    func linkRequiredLabels(in evidence: inout SemanticEvidence, source: SourceCatalog) {
        let synthesized = Set(ownersByInitializer.keys)
        evidence.implicitWitnesses.formUnion(synthesized)
        for signature in evidence.keywordSignatures.values where signature.kind == "constructor" {
            guard let witnesses = evidence.relationships[signature.usr], !witnesses.isEmpty,
                  witnesses.isSubset(of: synthesized) else { continue }
            let groups = source.calls.editableArguments(of: [signature], evidence: evidence)
            for group in groups where group.count == 1 {
                guard let argument = group.first, argument.label.sharesParameterName,
                      let parameters = evidence.bindings[argument.label.definition], parameters.count == 1,
                      let parameter = parameters.first, evidence.declarations[parameter]?.kind == "parameter" else { continue }

                let fields = witnesses.compactMap { property(named: argument.label.name, initializedBy: [.initializer($0)]) }
                guard fields.count == witnesses.count, fields.allSatisfy({ evidence.declarations[$0] != nil }),
                      argument.uses.allSatisfy({ (evidence.bindings[$0] ?? []).isSubset(of: fields) }) else { continue }
                for field in fields {
                    evidence.relationships[parameter, default: []].insert(field)
                    evidence.relationships[field, default: []].insert(parameter)
                    evidence.linkedInitializerFields.insert(field)
                }
            }
        }
    }

    func suppliesRequiredLabel(_ property: IndexedDeclaration) -> Bool {
        let required = typesByProperty[property.usr]?.contains { requiredLabelsByType[$0]?.contains(property.spelling) == true }
        return required == true
    }

    func couldInitialize(property: String, targets: Set<CompiledCalls.Target>?) -> Bool {
        guard let meanings = targets else { return true }
        for case .initializer(let usr) in meanings {
            guard let owners = typesByProperty[property] else { return true }
            for owner in owners {
                guard let initializers = synthesizedByType[owner] else { return true }
                if initializers.contains(usr) { return true }
            }
        }
        return false
    }
}
