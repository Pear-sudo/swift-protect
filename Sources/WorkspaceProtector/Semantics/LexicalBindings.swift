import SwiftSyntax

/// Some accessors are compiled as synthesized functions with no indexed body.
/// Resolve only direct lexical bindings. A written compiler binding wins.
struct LexicalBindings {
    private var subscriptParameters: [SourceSite: SourceSite] = [:]
    private var observerMembers: [SourceSite: SourceSite] = [:]
    private var errorTypes: [SourceSite: String] = [:]
    private(set) var implicitParameters: Set<SourceSite> = []

    mutating func collect(_ token: TokenSyntax, at site: SourceSite, locations: SourceLocationConverter) {
        if token.tokenKind == .keyword(.subscript), let subscriptDecl = token.parent?.as(SubscriptDeclSyntax.self),
           let block = subscriptDecl.accessorBlock {
            let parameters = subscriptDecl.parameterClause.parameters.map { $0.secondName ?? $0.firstName }
            Self.collectUses(in: Syntax(block), of: parameters, file: site.file, locations: locations, into: &subscriptParameters)
        }
        if let accessor = token.parent?.as(AccessorDeclSyntax.self), accessor.accessorSpecifier == token,
           let body = accessor.body {
            collectAccessor(accessor, body: body, file: site.file, locations: locations)
        }
        if token.text == "error", ReferenceForm.of(token) == .unqualified {
            var ancestor = token.parent
            while let node = ancestor, !node.is(CatchClauseSyntax.self) { ancestor = node.parent }
            if ancestor?.as(CatchClauseSyntax.self)?.catchItems.isEmpty == true { implicitParameters.insert(site) }
        }
        if let type = token.parent?.as(IdentifierTypeSyntax.self), type.name == token,
           type.parent?.is(ThrowsClauseSyntax.self) == true {
            errorTypes[site] = token.text
        }
    }

    private mutating func collectAccessor(_ accessor: AccessorDeclSyntax, body: CodeBlockSyntax, file: String,
                                          locations: SourceLocationConverter) {
        let kind = accessor.accessorSpecifier.text
        if accessor.parameters == nil, ["set", "willSet", "didSet"].contains(kind) {
            let parameter = kind == "didSet" ? "oldValue" : "newValue"
            for token in body.tokens(viewMode: .sourceAccurate) where token.text == parameter {
                if ReferenceForm.of(token) == .unqualified || token.parent?.is(IdentifierPatternSyntax.self) == true {
                    implicitParameters.insert(Self.site(token, file: file, locations: locations))
                }
            }
        }
        guard ["didSet", "willSet"].contains(kind) else { return }
        var ancestor = accessor.parent
        while let scope = ancestor, !scope.is(MemberBlockSyntax.self) { ancestor = scope.parent }
        guard let members = ancestor?.as(MemberBlockSyntax.self)?.members else { return }
        let names = members.compactMap { member -> TokenSyntax? in
            if let method = member.decl.as(FunctionDeclSyntax.self) { return method.name }
            guard let variable = member.decl.as(VariableDeclSyntax.self), variable.bindings.count == 1 else { return nil }
            return variable.bindings.first?.pattern.as(IdentifierPatternSyntax.self)?.identifier
        }
        Self.collectUses(in: Syntax(body), of: names, file: file, locations: locations, into: &observerMembers)
    }

    private static func collectUses(in body: Syntax, of names: [TokenSyntax], file: String,
                                    locations: SourceLocationConverter, into bindings: inout [SourceSite: SourceSite]) {
        let candidates = Dictionary(grouping: names, by: \.text)
        let tokens = body.tokens(viewMode: .sourceAccurate).filter { candidates[$0.text] != nil }
        let shadowed = Set(tokens.filter { DeclarationPolicy.name(at: $0) != nil }.map(\.text))
        for token in tokens where !shadowed.contains(token.text) {
            guard let choices = candidates[token.text], choices.count == 1, let name = choices.first,
                  let form = ReferenceForm.of(token), form == .unqualified || form == .explicitSelf else { continue }
            let use = site(token, file: file, locations: locations)
            bindings[use] = site(name, file: file, locations: locations)
        }
    }

    private static func site(_ token: TokenSyntax, file: String, locations: SourceLocationConverter) -> SourceSite {
        let position = locations.location(for: token.positionAfterSkippingLeadingTrivia)
        let site = SourceSite(file: file, line: position.line, column: position.column)
        return site
    }

    func bind(in evidence: inout SemanticEvidence, source: SourceCatalog) {
        for (use, definition) in subscriptParameters.merging(observerMembers, uniquingKeysWith: { parameter, _ in parameter }) {
            guard let identities = evidence.bindings[definition], !identities.isEmpty,
                  identities.allSatisfy({ evidence.declarations[$0]?.definition == definition }) else { continue }
            Self.bind(use, to: identities, in: &evidence)
        }
        bindErrorTypes(in: &evidence, source: source)
    }

    private func bindErrorTypes(in evidence: inout SemanticEvidence, source: SourceCatalog) {
        let types = evidence.declarations.values.filter { ["struct", "class", "enum", "genericParameter", "typealias"].contains($0.kind) }
        let byName = Dictionary(grouping: types, by: \.spelling)
        for (use, spelling) in errorTypes where evidence.bindings[use] == nil {
            let candidates = byName[spelling, default: []].filter { declaration in
                if declaration.kind == "genericParameter" {
                    return declaration.definition.file == use.file && source.callableScopes[declaration.definition]?.contains(use) == true
                }
                return !source.fileScopedDeclarations.contains(declaration.definition) || declaration.definition.file == use.file
            }
            if candidates.count == 1, let type = candidates.first { Self.bind(use, to: [type.usr], in: &evidence) }
        }
    }

    private static func bind(_ site: SourceSite, to identities: Set<String>, in evidence: inout SemanticEvidence) {
        guard evidence.bindings[site] == nil, evidence.modulesByPath[site.file] != nil else { return }
        evidence.bindings[site] = identities
        for usr in identities { evidence.sites[usr, default: []].insert(site) }
    }
}
