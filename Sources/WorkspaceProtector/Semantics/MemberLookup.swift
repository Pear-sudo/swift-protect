import SwiftSyntax

struct SourceExtent {
    let lines: ClosedRange<Int>
    let startColumn: Int
    let endColumn: Int

    init(_ syntax: some SyntaxProtocol, locations: SourceLocationConverter) {
        self.init(from: syntax.positionAfterSkippingLeadingTrivia, to: syntax.endPositionBeforeTrailingTrivia, locations: locations)
    }

    /// Include trailing closures without fixing the name of the macro itself.
    init(argumentsOf macro: some FreestandingMacroExpansionSyntax, locations: SourceLocationConverter) {
        self.init(from: macro.macroName.endPositionBeforeTrailingTrivia, to: macro.endPositionBeforeTrailingTrivia, locations: locations)
    }

    private init(from first: AbsolutePosition, to afterLast: AbsolutePosition, locations: SourceLocationConverter) {
        let start = locations.location(for: first)
        let end = locations.location(for: afterLast)
        lines = start.line...end.line
        startColumn = start.column
        endColumn = end.column
    }

    func contains(_ site: SourceSite) -> Bool {
        let within = lines.contains(site.line)
            && (site.line != lines.lowerBound || site.column >= startColumn)
            && (site.line != lines.upperBound || site.column < endColumn)
        return within
    }
}

/// A bare member or `self.member` needs an enclosing receiver. A struct or enum cannot
/// supply an inherited member to an unrelated type. Protocol and constrained extensions
/// can supply members through constraints, so unresolved extension receivers stay open.
struct MemberLookup {
    private enum Receiver {
        case value(String)
        case nominal(String)
        case extended(SourceSite?)
    }

    private struct Scope {
        let receiver: Receiver
        let attributes: [SourceSite]
        let extent: SourceExtent
    }

    private var scopes: [String: [Scope]] = [:]
    private(set) var extensionTargets: Set<SourceSite> = []

    mutating func collect(_ token: TokenSyntax, file: String, locations: SourceLocationConverter) {
        guard let declaration = token.parent?.asProtocol((any DeclGroupSyntax).self) else { return }
        let receiver: Receiver
        if let named = token.parent?.asProtocol((any NamedDeclSyntax).self), named.name == token {
            let valueType = declaration.is(StructDeclSyntax.self) || declaration.is(EnumDeclSyntax.self)
            let name = token.identifier?.name ?? token.text
            receiver = valueType ? .value(name) : .nominal(name)
        } else if let ext = declaration.as(ExtensionDeclSyntax.self), ext.extensionKeyword == token {
            let name = ext.extendedType.as(IdentifierTypeSyntax.self)?.name ?? ext.extendedType.as(MemberTypeSyntax.self)?.name
            let target = name.map { token in
                let location = locations.location(for: token.positionAfterSkippingLeadingTrivia)
                return SourceSite(file: file, line: location.line, column: location.column)
            }
            if let target { extensionTargets.insert(target) }
            receiver = .extended(target)
        } else { return }

        let attributes = declaration.attributes.compactMap { $0.as(AttributeSyntax.self) }.map { attribute in
            let position = locations.location(for: attribute.atSign.positionAfterSkippingLeadingTrivia)
            return SourceSite(file: file, line: position.line, column: position.column)
        }
        let scope = Scope(receiver: receiver, attributes: attributes, extent: SourceExtent(declaration.memberBlock, locations: locations))
        scopes[file, default: []].append(scope)
    }

    func enclosingTypeAttributes(at member: SourceSite) -> [SourceSite] {
        let attributes = scopes[member.file]?.last(where: { $0.extent.contains(member) })?.attributes ?? []
        return attributes
    }

    /// A nested type or generic parameter in another concrete type cannot
    /// supply a qualified lookup such as a model's inferred Identifiable.ID.
    func canSupplyTypeMember(_ candidate: IndexedDeclaration, on receivers: Set<String>, evidence: SemanticEvidence) -> Bool {
        if candidate.kind == "associatedType" { return true }
        if candidate.kind == "genericParameter" { return false }
        let owner = scopes[candidate.definition.file]?.last { $0.extent.contains(candidate.definition) }
        guard let owner else { return false }
        let receiverNames = Set(receivers.compactMap { evidence.declarations[$0]?.spelling })
        switch owner.receiver {
        case .value(let name): return receiverNames.contains(name)
        case .nominal(let name):
            let isProtocol = evidence.declarations.values.contains { $0.kind == "protocol" && $0.spelling == name }
            return isProtocol || receiverNames.contains(name)
        case .extended: return true
        }
    }

    /// Compares only direct value-type members. An extension on an alias requires
    /// compiler evidence of the underlying value type before it can constrain a lookup.
    func canReferWithoutReceiver(to declaration: IndexedDeclaration, at use: SourceSite, evidence: SemanticEvidence) -> Bool {
        guard let owner = scopes[declaration.definition.file]?.last(where: { $0.extent.contains(declaration.definition) }),
              let valueName = valueType(of: owner.receiver, evidence: evidence) else { return true }
        for scope in scopes[use.file] ?? [] where scope.extent.contains(use) {
            switch scope.receiver {
            case .value(let name), .nominal(let name):
                if name == valueName { return true }
            case .extended:
                let name = valueType(of: scope.receiver, evidence: evidence)
                if name == nil || name == valueName { return true }
            }
        }
        return false
    }

    private func valueType(of receiver: Receiver, evidence: SemanticEvidence) -> String? {
        switch receiver {
        case .value(let name): return name
        case .extended(let site?):
            guard let targets = evidence.extensionReceivers[site], targets.count == 1,
                  case .value(let name) = targets.first else { return nil }
            return name
        default: return nil
        }
    }
}
