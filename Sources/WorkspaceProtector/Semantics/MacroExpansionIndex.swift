import IndexStore

/// The client index identifies the declaration used by an expansion. The
/// plug-in index tells us which identifier literals that expansion can use,
/// including literals kept in shared helpers and stored properties.
struct MacroExpansionIndex {
    private var entryPoints: [String: Set<String>] = [:]
    private var extendedTypes: [String: String] = [:]
    private var dependencies: [String: Set<String>] = [:]
    private var literals: [String: Set<SourceSite>] = [:]

    mutating func collect(_ occurrence: borrowing IndexStoreOccurrence, identifier: SourceSite?) {
        let symbol = occurrence.symbol
        guard symbol.language == .swift else { return }
        if occurrence.roles.contains(.definition) {
            collectDefinition(occurrence)
        } else if occurrence.roles.contains(.reference) {
            collectReference(occurrence, identifier: identifier)
        }
    }

    /// Only methods reachable from an expansion can supply its identifiers.
    /// Helpers can be recursive or shared by several macro types.
    func reachableIdentifiers() -> [String: Set<SourceSite>] {
        var identifiers: [String: Set<SourceSite>] = [:]
        for (owner, methods) in entryPoints {
            var pending = methods
            var visited = Set<String>()
            var sites = Set<SourceSite>()
            while let usr = pending.popFirst() {
                guard visited.insert(usr).inserted else { continue }
                if let tokens = literals[usr] { sites.formUnion(tokens) }
                if let references = dependencies[usr] { pending.formUnion(references) }
            }
            let implementation = extendedTypes[owner] ?? owner
            identifiers[implementation, default: []].formUnion(sites)
        }
        return identifiers
    }

    private mutating func collectDefinition(_ occurrence: borrowing IndexStoreOccurrence) {
        if occurrence.roles.contains(.accessorOf) {
            occurrence.relations.forEach { relation in
                if relation.roles.contains(.accessorOf) {
                    dependencies[relation.symbol.usr.string, default: []].insert(occurrence.symbol.usr.string)
                }
                return .continue
            }
        }
        guard occurrence.symbol.kind == .staticMethod, occurrence.roles.contains(.overrideOf),
              occurrence.symbol.name.string.hasPrefix("expansion(") else { return }
        var owner: String?
        var implementsMacro = false
        occurrence.relations.forEach { relation in
            if relation.roles.contains(.childOf) { owner = relation.symbol.usr.string }
            if relation.roles.contains(.overrideOf), relation.symbol.usr.string.hasPrefix("s:17SwiftSyntaxMacros") {
                implementsMacro = true
            }
            return .continue
        }
        if implementsMacro, let owner {
            entryPoints[owner, default: []].insert(occurrence.symbol.usr.string)
        }
    }

    private mutating func collectReference(_ occurrence: borrowing IndexStoreOccurrence, identifier: SourceSite?) {
        let usr = occurrence.symbol.usr.string
        occurrence.relations.forEach { relation in
            if relation.roles.contains(.extendedBy) {
                // A conformance can put expansion(of:...) in an extension.
                extendedTypes[relation.symbol.usr.string] = usr
            }
            guard !relation.roles.isDisjoint(with: [.containedBy, .calledBy]) else { return .continue }
            let owner = relation.symbol.usr.string
            if let identifier, occurrence.symbol.kind == .staticMethod, usr.hasPrefix("s:11SwiftSyntax") {
                literals[owner, default: []].insert(identifier)
            } else {
                dependencies[owner, default: []].insert(usr)
            }
            return .continue
        }
    }
}
