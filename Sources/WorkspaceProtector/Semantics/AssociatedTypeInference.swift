import Foundation
import IndexStore
import SwiftSyntax

/// Swift can infer a nested type from a member of the same conformer. The
/// index records both witnesses where the conformance is declared, even if
/// the property or method is implemented in a different file.
struct AssociatedTypeInference {
    fileprivate struct Witness: Hashable {
        let implementation: String
        let requirement: String
    }

    private var membersByType: [Witness: Set<Witness>] = [:]
    private var resultsByMember: [String: Set<String>] = [:]

    /// Every compilation of a conformance must agree on a member that can
    /// establish the associated type. Match implementations by identity.
    mutating func include(_ record: Record) {
        resultsByMember.merge(record.resultsByMember) { $0.union($1) }
        for conformance in record.conformances.values {
            for type in conformance.types {
                membersByType[type, default: conformance.members].formIntersection(conformance.members)
            }
        }
    }

    /// Project protocols and their implementations still rename together.
    /// An external protocol keeps its member name even when Swift can infer
    /// the associated type. Other requirements on the type remain in force.
    func allowIndependentNames(in evidence: inout SemanticEvidence) throws {
        let candidates = candidatesForInference(in: evidence)
        let identities = Set(candidates.keys.map(\.requirement)).union(candidates.values.joined())
        let signatures = try SwiftSymbols.signatures(for: identities)

        for (type, requirements) in candidates {
            guard let associated = signatures[type.requirement],
                  requirements.contains(where: { Self.returns(associated, signature: signatures[$0]) }) else { continue }
            evidence.relationships[type.implementation]?.remove(type.requirement)
            evidence.relationships[type.requirement]?.remove(type.implementation)
        }
    }

    private func candidatesForInference(in evidence: SemanticEvidence) -> [Witness: Set<String>] {
        var candidates: [Witness: Set<String>] = [:]
        for (type, members) in membersByType {
            guard evidence.declarations[type.requirement] == nil,
                  evidence.declarations[type.implementation] != nil,
                  evidence.repeatedDefinitions[type.implementation] == nil else { continue }
            for member in members where resultsByMember[member.implementation] == [type.implementation] {
                guard evidence.declarations[member.implementation] != nil,
                      evidence.repeatedDefinitions[member.implementation] == nil else { continue }
                candidates[type, default: []].insert(member.requirement)
            }
        }
        return candidates
    }

    /// swift-demangle prints Self as A in protocol requirements. For
    /// "Library.Catalog.Item" the requirement must belong to Library.Catalog
    /// and return exactly A.Item. Unknown signature formats keep the link.
    private static func returns(_ associatedType: String, signature: String?) -> Bool {
        guard let signature, let separator = associatedType.lastIndex(of: ".") else { return false }
        let owner = associatedType[...separator]
        let result = "A" + associatedType[separator...]
        let member = signature.hasPrefix("static ") ? signature.dropFirst("static ".count) : signature[...]
        guard member.hasPrefix(owner) else { return false }

        let remainder = member.dropFirst(owner.count)
        let name = remainder.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        guard !name.isEmpty else { return false }
        let declaration = remainder.dropFirst(name.count)
        if declaration == " : " + result { return true }

        let suffix = " -> " + result
        guard declaration.hasPrefix("("), declaration.hasSuffix(suffix) else { return false }
        let parameters = declaration.dropLast(suffix.count)
        return !parameters.contains(" -> ")
    }

    /// Ignore references in getter bodies, function parameters and nested
    /// generic arguments. Only a standalone result type can prove the match.
    static func isDirectResult(_ token: TokenSyntax) -> Bool {
        guard let type = token.parent else { return false }
        if let identifier = type.as(IdentifierTypeSyntax.self) {
            guard identifier.name == token, identifier.genericArgumentClause == nil else { return false }
        } else if let member = type.as(MemberTypeSyntax.self) {
            guard member.name == token, member.genericArgumentClause == nil else { return false }
        } else { return false }

        if let annotation = type.parent?.as(TypeAnnotationSyntax.self) {
            return annotation.parent?.is(PatternBindingSyntax.self) == true
        }
        return type.parent?.is(ReturnClauseSyntax.self) == true
            && type.parent?.parent?.parent?.is(FunctionDeclSyntax.self) == true
    }

    struct Record {
        fileprivate struct Conformance {
            var types = Set<Witness>()
            var members = Set<Witness>()
        }

        fileprivate private(set) var conformances: [String: Conformance] = [:]
        fileprivate private(set) var resultsByMember: [String: Set<String>] = [:]

        mutating func collect(_ occurrence: borrowing IndexStoreOccurrence, at site: SourceSite, source: SourceCatalog) {
            if occurrence.roles.contains(.overrideOf) {
                collectWitness(occurrence)
            } else if occurrence.roles.contains([.reference, .containedBy]), source.directResultTypes.contains(site) {
                occurrence.relations.forEach { relation in
                    if relation.roles.contains(.containedBy) {
                        resultsByMember[relation.symbol.usr.string, default: []].insert(occurrence.symbol.usr.string)
                    }
                    return .continue
                }
            }
        }

        private mutating func collectWitness(_ occurrence: borrowing IndexStoreOccurrence) {
            // A member declared elsewhere appears as an implicit witness
            // inside the declaration or extension introducing the conformance.
            let ownerRole: IndexStoreSymbolRoles
            if occurrence.roles.contains(.definition) { ownerRole = .childOf }
            else if occurrence.roles.contains(.implicit) { ownerRole = .containedBy }
            else { return }

            let owners = occurrence.relations.compactMap { relation in
                relation.roles.contains(ownerRole) ? relation.symbol.usr.string : nil
            }
            guard owners.count == 1, let owner = owners.first else { return }
            let symbol = occurrence.symbol
            occurrence.relations.forEach { relation in
                guard relation.roles.contains(.overrideOf) else { return .continue }
                let witness = Witness(implementation: symbol.usr.string, requirement: relation.symbol.usr.string)
                switch symbol.kind {
                case .struct, .enum, .class:
                    if relation.symbol.subKind == .swiftAssociatedtype {
                        conformances[owner, default: Conformance()].types.insert(witness)
                    }
                case .instanceProperty, .staticProperty, .instanceMethod, .staticMethod:
                    conformances[owner, default: Conformance()].members.insert(witness)
                default: break
                }
                return .continue
            }
        }
    }
}
