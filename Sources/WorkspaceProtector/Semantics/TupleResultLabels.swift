import SwiftSyntax

/// Swift indexes the value on the left of a tuple projection but gives the
/// label itself no identity. Follow the indexed value back to its tuple type.
struct TupleResultLabels {
    struct Label {
        let name: String
        let definition: SourceSite
        let returns: Set<SourceSite>
    }

    private struct Field {
        let name: String
        let definition: SourceSite
        let owner: SourceSite
    }

    private var fields: [Field] = []
    private var origins: [SourceSite: [SourceSite]] = [:]
    private var literals: [String: Set<SourceSite>] = [:]
    private var standardLibraryProjections: [SourceSite: SourceSite] = [:]
    private var projections: [String: [SourceSite: SourceSite]] = [:]

    mutating func collect(_ token: TokenSyntax, at site: SourceSite, locations: SourceLocationConverter) {
        let parent = token.parent
        if let element = parent?.as(TupleTypeElementSyntax.self), element.firstName == token, token.text != "_",
           let owner = Self.declaringName(of: element) {
            let field = Field(name: token.text, definition: site, owner: Self.site(of: owner, file: site.file, locations: locations))
            fields.append(field)
        }
        if parent?.as(LabeledExprSyntax.self)?.label == token, parent?.parent?.parent?.is(TupleExprSyntax.self) == true {
            literals[token.text, default: []].insert(site)
        }
        if let member = parent?.parent?.as(MemberAccessExprSyntax.self), member.declName.baseName == token,
           let base = member.base {
            let value = base.as(SubscriptCallExprSyntax.self)?.calledExpression ?? base
            let receiver = value.as(DeclReferenceExprSyntax.self)?.baseName ?? value.as(MemberAccessExprSyntax.self)?.declName.baseName
            // Keep an unknown projection in the inventory. It must prevent a rename.
            projections[token.text, default: [:]][site] = receiver.map {
                Self.site(of: $0, file: site.file, locations: locations)
            } ?? site
        }
        if token.text == "$0", let collection = Self.filteredSequence(of: token) {
            origins[site] = [Self.site(of: collection, file: site.file, locations: locations)]
        }
        if let provider = Self.standardLibraryProvider(for: token) {
            standardLibraryProjections[site] = Self.site(of: provider, file: site.file, locations: locations)
        }
        if let pattern = parent?.as(IdentifierPatternSyntax.self), let expression = Self.initialValue(of: pattern) {
            let sources = Self.producers(of: expression)
            if !sources.isEmpty { origins[site] = sources.map { Self.site(of: $0, file: site.file, locations: locations) } }
        }
    }

    private static func declaringName(of element: TupleTypeElementSyntax) -> TokenSyntax? {
        var ancestor = element.parent?.parent?.parent
        while let node = ancestor {
            if let function = node.as(FunctionDeclSyntax.self) { return function.name }
            if let binding = node.as(PatternBindingSyntax.self) { return binding.pattern.as(IdentifierPatternSyntax.self)?.identifier }
            if let parameter = node.as(FunctionParameterSyntax.self) { return parameter.secondName ?? parameter.firstName }
            if node.is(CodeBlockSyntax.self) { return nil }
            ancestor = node.parent
        }
        return nil
    }

    private static func initialValue(of pattern: IdentifierPatternSyntax) -> ExprSyntax? {
        if let binding = pattern.parent?.as(PatternBindingSyntax.self) { return binding.initializer?.value }
        if let condition = pattern.parent?.as(OptionalBindingConditionSyntax.self) { return condition.initializer?.value }
        if let loop = pattern.parent?.as(ForStmtSyntax.self) { return loop.sequence }
        if let tuple = pattern.parent?.parent?.parent?.as(TuplePatternSyntax.self),
           tuple.elements.count == 2, tuple.elements.last?.pattern.id == pattern.id,
           let loop = tuple.parent?.as(ForStmtSyntax.self), let call = loop.sequence.as(FunctionCallExprSyntax.self),
           let member = call.calledExpression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "enumerated" {
            return member.base
        }
        return nil
    }

    private static func filteredSequence(of token: TokenSyntax) -> TokenSyntax? {
        var ancestor = token.parent
        while let node = ancestor, !node.is(ClosureExprSyntax.self) { ancestor = node.parent }
        guard let call = ancestor?.parent?.as(FunctionCallExprSyntax.self),
              let member = call.calledExpression.as(MemberAccessExprSyntax.self),
              member.declName.baseName.text == "filter" else { return nil }
        return member.base?.as(MemberAccessExprSyntax.self)?.declName.baseName
    }

    private static func standardLibraryProvider(for token: TokenSyntax) -> TokenSyntax? {
        if token.text == "seconds" || token.text == "attoseconds" {
            let access = token.parent?.parent?.as(MemberAccessExprSyntax.self)
            return access?.base?.as(MemberAccessExprSyntax.self)?.declName.baseName
        }
        guard token.text == "offset" || token.text == "element",
              token.parent?.parent?.is(KeyPathPropertyComponentSyntax.self) == true else { return nil }
        var ancestor = token.parent
        while let node = ancestor, !node.is(FunctionCallExprSyntax.self) { ancestor = node.parent }
        let sequence = ancestor?.as(FunctionCallExprSyntax.self)?.arguments.first?.expression
        let method = sequence?.tokens(viewMode: .sourceAccurate).first { $0.text == "enumerated" }
        return method
    }

    private static func producers(of expression: ExprSyntax) -> [TokenSyntax] {
        if let awaited = expression.as(AwaitExprSyntax.self) { return producers(of: awaited.expression) }
        if let attempted = expression.as(TryExprSyntax.self) { return producers(of: attempted.expression) }
        if let reference = expression.as(DeclReferenceExprSyntax.self) { return [reference.baseName] }
        if let member = expression.as(MemberAccessExprSyntax.self) { return [member.declName.baseName] }
        guard let call = expression.as(FunctionCallExprSyntax.self) else { return [] }
        var names = producers(of: call.calledExpression)
        if let closure = call.trailingClosure, closure.statements.count == 1,
           let value = closure.statements.first?.item.as(ExprSyntax.self) {
            names.append(contentsOf: producers(of: value))
        }
        return names
    }

    /// Keep a common spelling for related tuple declarations, literals and reads.
    /// If a projection has no proven tuple origin, leave its label alone.
    func resolve(in evidence: inout SemanticEvidence, source: SourceCatalog) {
        for (site, provider) in standardLibraryProjections where evidence.bindings[site] == nil {
            guard let symbols = evidence.bindings[provider], !symbols.isEmpty else { continue }
            // The compiler records the producing standard library API but not
            // its tuple elements. Verify the Swift module and the owner.
            let standard = symbols.allSatisfy { $0.hasPrefix("s:s8DurationV10components") || $0.hasPrefix("s:STsE10enumerated") }
            if standard { evidence.tupleReads.insert(site) }
        }
        let indexed = Dictionary(grouping: evidence.declarations.values, by: \.definition)
        let grouped = Dictionary(grouping: fields, by: \.name)
        for (name, declarations) in grouped {
            let owners = Set(declarations.map(\.owner))
            let sites = projections[name, default: [:]].filter { evidence.bindings[$0.key] == nil && evidence.modulesByPath[$0.key.file] != nil }
            let reads = sites.filter { originates(at: $0.value, from: owners, evidence: evidence) }
            evidence.tupleReads.formUnion(reads.keys)

            let active = declarations.filter { evidence.modulesByPath[$0.definition.file] != nil }
            guard !active.isEmpty, reads.count == sites.count,
                  active.allSatisfy({ indexed[$0.owner] != nil }) else { continue }
            var uses = Set(reads.keys)
            uses.formUnion((literals[name] ?? []).filter { evidence.modulesByPath[$0.file] != nil })
            guard uses.allSatisfy({ source.canEdit($0, spelling: name) && evidence.bindings[$0] == nil }) else { continue }
            for field in active {
                let label = Label(name: name, definition: field.definition, returns: uses)
                evidence.tupleLabels[field.owner, default: []].append(label)
            }
        }
    }

    private func originates(at reference: SourceSite, from owners: Set<SourceSite>, evidence: SemanticEvidence) -> Bool {
        var pending = [reference]
        var visited: Set<SourceSite> = []
        while let site = pending.popLast() {
            guard visited.insert(site).inserted else { continue }
            pending.append(contentsOf: origins[site] ?? [])
            for usr in evidence.bindings[site] ?? [] {
                guard let declaration = evidence.declarations[usr] else { continue }
                if owners.contains(declaration.definition) { return true }
                pending.append(contentsOf: origins[declaration.definition] ?? [])
            }
        }
        return false
    }

    private static func site(of token: TokenSyntax, file: String, locations: SourceLocationConverter) -> SourceSite {
        let position = locations.location(for: token.positionAfterSkippingLeadingTrivia)
        let site = SourceSite(file: file, line: position.line, column: position.column)
        return site
    }
}
