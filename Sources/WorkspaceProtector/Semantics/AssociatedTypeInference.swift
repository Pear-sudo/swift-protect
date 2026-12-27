import IndexStore
import SwiftSyntax

/// A nested type can stop sharing a protocol's spelling when Swift can infer
/// that type from a member of the same conformer.
struct AssociatedTypeInference {
    private struct Conformance: Hashable {
        let nestedType: String
        let associatedType: String
    }

    private var candidates: [Conformance: Set<String>] = [:]

    /// Each compilation of the same source must supply its own evidence.
    /// Never combine a type in one target with a property in another.
    mutating func include(_ record: Record) {
        for (type, definition) in record.nestedTypes {
            let requirements = record.requirementsReturning(type, on: definition.owner)
            for associatedType in definition.requirements {
                let conformance = Conformance(nestedType: type, associatedType: associatedType)
                candidates[conformance, default: requirements].formIntersection(requirements)
            }
        }
    }

    /// Keep project protocols linked to their implementations. Only an
    /// external requirement can prevent an otherwise eligible group rename.
    func allowIndependentNames(in evidence: inout SemanticEvidence) throws {
        let external = candidates.filter { conformance, requirements in
            !requirements.isEmpty && evidence.declarations[conformance.associatedType] == nil
                && evidence.declarations[conformance.nestedType] != nil
                && evidence.repeatedDefinitions[conformance.nestedType] == nil
        }
        let identities = Set(external.keys.map(\.associatedType)).union(external.values.joined())
        let signatures = try SwiftSymbols.signatures(for: identities)

        for (conformance, requirements) in external {
            guard let associated = signatures[conformance.associatedType],
                  requirements.contains(where: { Self.returns(associated, signature: signatures[$0]) }) else { continue }
            evidence.relationships[conformance.nestedType]?.remove(conformance.associatedType)
            evidence.relationships[conformance.associatedType]?.remove(conformance.nestedType)
        }
    }

    /// swift-demangle prints Self as A in protocol requirements. Match the
    /// whole result and the declaring protocol. For example, a property
    /// "Library.Catalog.entry : A.Item" can establish "Library.Catalog.Item".
    private static func returns(_ associatedType: String, signature: String?) -> Bool {
        guard let signature, let separator = associatedType.lastIndex(of: ".") else { return false }
        let owner = associatedType[...separator]
        let result = "A" + associatedType[separator...]
        let member = signature.hasPrefix("static ") ? signature.dropFirst(7) : signature[...]
        guard member.hasPrefix(owner) else { return false }

        let remainder = member.dropFirst(owner.count)
        for suffix in [" : " + result, "() -> " + result] where remainder.hasSuffix(suffix) {
            let name = remainder.dropLast(suffix.count)
            return !name.isEmpty && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
        }
        return false
    }

    /// The index also marks references inside getter bodies and generic
    /// arguments as contained by a member. Only a direct result qualifies.
    static func isDirectResult(_ token: TokenSyntax) -> Bool {
        guard let type = token.parent?.asProtocol((any TypeSyntaxProtocol).self) else { return false }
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
        fileprivate struct Definition {
            let owner: String
            let requirements: Set<String>
        }

        fileprivate private(set) var nestedTypes: [String: Definition] = [:]
        private var members: [String: Definition] = [:]
        private var returningMembers: [String: Set<String>] = [:]

        mutating func collect(_ occurrence: borrowing IndexStoreOccurrence, at site: SourceSite, source: SourceCatalog) {
            if occurrence.roles.contains([.definition, .overrideOf]), !occurrence.roles.contains(.implicit) {
                collectDefinition(occurrence)
            } else if occurrence.roles.contains([.reference, .containedBy]), source.directResultTypes.contains(site) {
                occurrence.relations.forEach { relation in
                    if relation.roles.contains(.containedBy) {
                        returningMembers[occurrence.symbol.usr.string, default: []].insert(relation.symbol.usr.string)
                    }
                    return .continue
                }
            }
        }

        private mutating func collectDefinition(_ occurrence: borrowing IndexStoreOccurrence) {
            let isType: Bool
            switch occurrence.symbol.kind {
            case .struct, .enum, .class: isType = true
            case .instanceProperty, .staticProperty, .instanceMethod, .staticMethod: isType = false
            default: return
            }

            var owner: String?
            var requirements = Set<String>()
            occurrence.relations.forEach { relation in
                if relation.roles.contains(.childOf) { owner = relation.symbol.usr.string }
                if relation.roles.contains(.overrideOf), isType == (relation.symbol.subKind == .swiftAssociatedtype) {
                    requirements.insert(relation.symbol.usr.string)
                }
                return .continue
            }
            guard let owner, !requirements.isEmpty else { return }
            let definition = Definition(owner: owner, requirements: requirements)
            if isType { nestedTypes[occurrence.symbol.usr.string] = definition }
            else { members[occurrence.symbol.usr.string] = definition }
        }

        fileprivate func requirementsReturning(_ type: String, on owner: String) -> Set<String> {
            var requirements = Set<String>()
            for usr in returningMembers[type] ?? [] {
                guard let member = members[usr], member.owner == owner else { continue }
                requirements.formUnion(member.requirements)
            }
            return requirements
        }
    }
}
