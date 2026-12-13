import IndexStore
import SwiftSyntax

/// Some compiler records identify the wrapped property at the byte after `$` or `_`.
/// Others identify a synthesized declaration at the start of the whole identifier.
struct ProjectedReference {
    let tokenSite: SourceSite
    let propertyName: String
    let prefix: String

    var propertyStart: SourceSite { SourceSite(file: tokenSite.file, line: tokenSite.line, column: tokenSite.column + 1) }

    init?(token: TokenSyntax, site: SourceSite) {
        guard token.parent?.as(DeclReferenceExprSyntax.self)?.baseName == token,
              let first = token.text.first, first == "$" || first == "_", token.text.count > 1 else { return nil }
        tokenSite = site
        prefix = String(first)
        propertyName = String(token.text.dropFirst())
    }
}

/// Swift synthesizes backing storage and projected values in the same declaring type as the wrapped property.
struct PropertyProjections {
    private var ownerByProperty: [String: String] = [:]
    private var generatedByOwner: [String: [String: Set<String>]] = [:]
    private(set) var prefixesByProperty: [String: [SourceSite: String]] = [:]

    mutating func record(_ reference: ProjectedReference, property: String) {
        prefixesByProperty[property, default: [:]][reference.tokenSite] = reference.prefix
    }

    mutating func collect(_ occurrence: borrowing IndexStoreOccurrence, at site: SourceSite, source: SourceCatalog) {
        let symbol = occurrence.symbol
        guard [.instanceProperty, .staticProperty, .classProperty].contains(symbol.kind) else { return }
        let name = symbol.name.string
        let generated = occurrence.roles.contains(.implicit) || source.regeneratedSites.contains(site)
        if generated && !name.hasPrefix("_") && !name.hasPrefix("$") { return }
        occurrence.relations.forEach { relation in
            if relation.roles.contains(.childOf) {
                let owner = relation.symbol.usr.string
                ownerByProperty[symbol.usr.string] = owner
                if generated { generatedByOwner[owner, default: [:]][name, default: []].insert(symbol.usr.string) }
            }
            return .continue
        }
    }

    func identities(for name: String, of property: IndexedDeclaration) -> Set<String> {
        guard let owner = ownerByProperty[property.usr] else { return [] }
        let identities = generatedByOwner[owner]?[name] ?? []
        return identities
    }

    /// Every bound use must be accounted for even when the index omitted a synthesized
    /// definition. A directly indexed base or a property of another type is conclusive.
    func accountsFor(_ usr: String, at site: SourceSite, candidate: IndexedDeclaration) -> Bool {
        if prefixesByProperty[usr]?[site] != nil { return true }
        guard let owner = ownerByProperty[usr], let candidateOwner = ownerByProperty[candidate.usr] else { return false }
        return owner != candidateOwner
    }
}
