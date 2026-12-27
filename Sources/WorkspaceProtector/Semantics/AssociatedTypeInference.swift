import IndexStore
import SwiftSyntax

/// Swift records witnesses where a type declares conformance, even when a
/// property is implemented in another file. Keep each compilation separate
/// until we know which members can establish the associated type in all of them.
struct AssociatedTypeInference {
    private struct ConformanceSite: Hashable {
        let recordName: String
        let owner: String
    }

    private struct Witness: Hashable {
        let implementation: String
        let requirement: String

        func hasUniqueDefinition(in evidence: SemanticEvidence) -> Bool {
            evidence.declarations[implementation] != nil && evidence.repeatedDefinitions[implementation] == nil
        }
    }

    private var typeWitnesses: [ConformanceSite: Set<Witness>] = [:]
    private var memberWitnesses: [ConformanceSite: Set<Witness>] = [:]
    private var resultTypesByMember: [String: Set<String>] = [:]

    mutating func collect(_ occurrence: borrowing IndexStoreOccurrence, at site: SourceSite,
                          record: String, source: SourceCatalog) {
        if occurrence.roles.contains(.overrideOf) {
            collectWitness(occurrence, record: record)
        } else if occurrence.roles.contains([.reference, .containedBy]), source.directResultTypes.contains(site) {
            collectResultType(occurrence)
        }
    }

    /// Project protocols and their implementations still rename together.
    /// A property or method that supplies an external associated type keeps
    /// its name. Only the link between the two types can be removed here.
    func allowIndependentNames(in evidence: inout SemanticEvidence) throws {
        let candidates = candidatesForInference(in: evidence)
        let identities = Set(candidates.keys.map(\.requirement)).union(candidates.values.joined())
        let signatures = try SwiftSymbols.decode(identities)

        for (type, requirements) in candidates {
            guard requirements.contains(where: { signatures.member($0, returns: type.requirement) }) else { continue }
            evidence.relationships[type.implementation]?.remove(type.requirement)
            evidence.relationships[type.requirement]?.remove(type.implementation)
        }
    }

    private mutating func collectWitness(_ occurrence: borrowing IndexStoreOccurrence, record: String) {
        guard let owner = Self.conformanceOwner(of: occurrence) else { return }
        let site = ConformanceSite(recordName: record, owner: owner)
        let symbol = occurrence.symbol
        occurrence.relations.forEach { relation in
            guard relation.roles.contains(.overrideOf) else { return .continue }
            let witness = Witness(implementation: symbol.usr.string, requirement: relation.symbol.usr.string)
            switch symbol.kind {
            case .struct, .enum, .class:
                if relation.symbol.subKind == .swiftAssociatedtype { typeWitnesses[site, default: []].insert(witness) }
            case .instanceProperty, .staticProperty, .instanceMethod, .staticMethod:
                memberWitnesses[site, default: []].insert(witness)
            default: break
            }
            return .continue
        }
    }

    private static func conformanceOwner(of occurrence: borrowing IndexStoreOccurrence) -> String? {
        // A declaration supplied elsewhere appears as an implicit witness
        // inside the type or extension that introduces the conformance.
        let role: IndexStoreSymbolRoles
        if occurrence.roles.contains(.definition) { role = .childOf }
        else if occurrence.roles.contains(.implicit) { role = .containedBy }
        else { return nil }

        let owners = occurrence.relations.compactMap { relation in
            relation.roles.contains(role) ? relation.symbol.usr.string : nil
        }
        return owners.count == 1 ? owners.first : nil
    }

    private mutating func collectResultType(_ occurrence: borrowing IndexStoreOccurrence) {
        // A constructor and its type can share a token. Only the type matters.
        guard [.struct, .enum, .class].contains(occurrence.symbol.kind) else { return }
        occurrence.relations.forEach { relation in
            if relation.roles.contains(.containedBy) {
                resultTypesByMember[relation.symbol.usr.string, default: []].insert(occurrence.symbol.usr.string)
            }
            return .continue
        }
    }

    private func candidatesForInference(in evidence: SemanticEvidence) -> [Witness: Set<String>] {
        var candidates: [Witness: Set<String>] = [:]
        for (site, witnesses) in typeWitnesses {
            for type in witnesses where evidence.declarations[type.requirement] == nil {
                guard type.hasUniqueDefinition(in: evidence) else { continue }
                let requirements = requirementsReturning(type.implementation, at: site, in: evidence)
                candidates[type, default: requirements].formIntersection(requirements)
            }
        }
        return candidates.filter { !$0.value.isEmpty }
    }

    private func requirementsReturning(_ type: String, at site: ConformanceSite, in evidence: SemanticEvidence) -> Set<String> {
        var requirements = Set<String>()
        for member in memberWitnesses[site] ?? [] where resultTypesByMember[member.implementation] == [type] {
            guard member.hasUniqueDefinition(in: evidence) else { continue }
            requirements.insert(member.requirement)
        }
        return requirements
    }

    /// Accept a directly declared type or a direct construction such as
    /// `let entry = Item()`. A mention in the body or a generic argument says
    /// nothing about the result type.
    static func resultType(of token: TokenSyntax) -> TokenSyntax? {
        let type: TypeSyntax?
        if let function = token.parent?.as(FunctionDeclSyntax.self), function.name == token,
           function.parent?.is(MemberBlockItemSyntax.self) == true {
            type = function.signature.returnClause?.type
        } else if let pattern = token.parent?.as(IdentifierPatternSyntax.self),
                  let binding = pattern.parent?.as(PatternBindingSyntax.self),
                  binding.parent?.parent?.parent?.is(MemberBlockItemSyntax.self) == true {
            if binding.typeAnnotation == nil, let call = binding.initializer?.value.as(FunctionCallExprSyntax.self) {
                return call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName
            }
            type = binding.typeAnnotation?.type
        } else { return nil }

        if let simple = type?.as(IdentifierTypeSyntax.self), simple.genericArgumentClause == nil { return simple.name }
        if let qualified = type?.as(MemberTypeSyntax.self), qualified.genericArgumentClause == nil { return qualified.name }
        return nil
    }
}
