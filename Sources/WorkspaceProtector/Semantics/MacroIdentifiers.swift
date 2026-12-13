import SwiftSyntax

/// A plug-in can refer to a declaration supplied by its client, or produce
/// a declaration itself. Both roles require explicit identifier tokens.
struct MacroIdentifiers {
    struct Name: Hashable {
        let plugin: String
        let spelling: String
    }

    struct Binding {
        let name: Name
        let sharedSites: Set<SourceSite>
        let modulesByIdentity: [String: String]
    }

    private let selected: [String: Set<String>]
    private let acceptsInputs: Bool
    private var inputDeclarations: [SourceSite: [SourceSite]] = [:]
    private var plugins: [SourceSite: String] = [:]
    private(set) var implementations: [String: [SourceSite: String]] = [:]
    private var declaredOutputs: [Name: [SourceSite: Set<SourceSite>]] = [:]
    private var literals: [String: Set<SourceSite>] = [:]
    private var invocations: [SourceSite: SourceSite] = [:]

    init(selected: [String: Set<String>], acceptsInputs: Bool) {
        self.selected = selected
        self.acceptsInputs = acceptsInputs
    }

    mutating func collectDeclaration(_ macro: MacroDeclSyntax, at site: SourceSite, locations: SourceLocationConverter) {
        guard let definition = macro.definition?.value.as(MacroExpansionExprSyntax.self),
              let plugin = MacroImplementation.pluginModule(of: definition) else { return }
        plugins[site] = plugin
        if let type = definition.arguments.first(where: { $0.label?.text == "type" }),
           let name = type.expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue {
            implementations[macro.name.text, default: [:]][site] = plugin + "." + name
        }
        let names = selected[plugin, default: []]

        for attribute in macro.attributes.compactMap({ $0.as(AttributeSyntax.self) }) {
            guard ["attached", "freestanding"].contains(attribute.attributeName.trimmedDescription),
                  let arguments = attribute.arguments?.as(LabeledExprListSyntax.self) else { continue }
            for argument in arguments.dropFirst() {
                guard let call = argument.expression.as(FunctionCallExprSyntax.self),
                      call.calledExpression.trimmedDescription == "named",
                      let token = call.arguments.first?.expression.as(DeclReferenceExprSyntax.self)?.baseName,
                      acceptsInputs || names.contains(token.text) else { continue }

                let name = Name(plugin: plugin, spelling: token.text)
                let position = locations.location(for: token.positionAfterSkippingLeadingTrivia)
                let nameSite = SourceSite(file: site.file, line: position.line, column: position.column)
                declaredOutputs[name, default: [:]][site, default: []].insert(nameSite)
            }
        }
    }

    mutating func collectInvocation(_ token: TokenSyntax, at anchor: SourceSite, locations: SourceLocationConverter) {
        guard acceptsInputs || !selected.isEmpty, let parent = token.parent else { return }
        let name = parent.as(MacroExpansionDeclSyntax.self)?.macroName
            ?? parent.as(MacroExpansionExprSyntax.self)?.macroName
            ?? parent.as(AttributeSyntax.self)?.attributeName.lastToken(viewMode: .sourceAccurate)
        guard let name else { return }
        let location = locations.location(for: name.positionAfterSkippingLeadingTrivia)
        invocations[anchor] = SourceSite(file: anchor.file, line: location.line, column: location.column)
        guard acceptsInputs, let attribute = parent.as(AttributeSyntax.self),
              let declaration = attribute.parent?.parent, let inputs = Self.inputs(of: declaration, marker: name.text)
        else { return }
        inputDeclarations[anchor] = inputs.map { token in
            let position = locations.location(for: token.positionAfterSkippingLeadingTrivia)
            let site = SourceSite(file: anchor.file, line: position.line, column: position.column)
            return site
        }
    }

    /// An empty list represents a marker that cannot describe all of its
    /// inputs. Diagnose it when binding a product file, before making edits.
    private static func inputs(of declaration: Syntax, marker: String) -> [TokenSyntax]? {
        switch marker {
        case "MacroInput":
            if let named = declaration.asProtocol((any NamedDeclSyntax).self) { return [named.name] }
            guard let variable = declaration.as(VariableDeclSyntax.self) else { return [] }
            let names = variable.bindings.compactMap { $0.pattern.as(IdentifierPatternSyntax.self)?.identifier }
            return names.count == variable.bindings.count ? names : []
        case "MacroInputCases":
            guard let enumeration = declaration.as(EnumDeclSyntax.self) else { return [] }
            let names = caseNames(in: enumeration.memberBlock.members)
            return names
        default:
            return nil
        }
    }

    private static func caseNames(in members: MemberBlockItemListSyntax) -> [TokenSyntax] {
        var names: [TokenSyntax] = []
        for member in members {
            if let cases = member.decl.as(EnumCaseDeclSyntax.self) {
                names.append(contentsOf: cases.elements.map(\.name))
            } else if let condition = member.decl.as(IfConfigDeclSyntax.self) {
                for clause in condition.clauses {
                    guard case .decls(let branch) = clause.elements else { continue }
                    names.append(contentsOf: caseNames(in: branch))
                }
            }
        }
        return names
    }

    /// Only an explicit TokenSyntax identifier can supply a shared name.
    /// Diagnostics and unrelated text containing the same word remain untouched.
    mutating func collectIdentifier(_ token: TokenSyntax, at site: SourceSite) -> Bool {
        guard acceptsInputs || selected.values.contains(where: { $0.contains(token.text) }),
              let literal = token.parent?.parent?.parent?.as(StringLiteralExprSyntax.self),
              literal.representedLiteralValue == token.text,
              let call = literal.parent?.parent?.parent?.as(FunctionCallExprSyntax.self),
              call.calledExpression.trimmedDescription == "TokenSyntax.identifier" else { return false }
        literals[token.text, default: []].insert(site)
        return true
    }

    /// The marker's own compiler binding determines which plug-in owns the
    /// identifier. The same word in another plug-in is an independent name.
    func bindInputs(in evidence: inout SemanticEvidence) throws {
        for (anchor, declarations) in inputDeclarations where evidence.modulesByPath[anchor.file]?.isEmpty == false {
            guard !declarations.isEmpty else {
                throw Failure("Expected a named declaration, simple property or enum with named cases at \(anchor).")
            }
            guard let definitions = macroDefinitions(at: anchor, using: evidence),
                  definitions.count == 1, let marker = definitions.first, let plugin = plugins[marker] else {
                throw Failure("Cannot resolve macro input marker at \(anchor).")
            }
            for site in declarations {
                try bindInput(at: site, plugin: plugin, in: &evidence)
            }
        }
    }

    private func bindInput(at site: SourceSite, plugin: String, in evidence: inout SemanticEvidence) throws {
        let inputs = evidence.bindings[site, default: []].compactMap { evidence.declarations[$0] }.filter { $0.definition == site }
        guard !inputs.isEmpty else { throw Failure("Missing indexed macro input at \(site).") }

        for declaration in inputs {
            let usr = declaration.usr
            let name = Name(plugin: plugin, spelling: declaration.spelling)
            let tokens = identifierTokens(for: name, using: evidence)
            guard !tokens.isEmpty, declaredOutputs[name] == nil else {
                throw Failure("Missing or conflicting input identifier for \(plugin).\(name.spelling) at \(site).")
            }
            evidence.macroInputPlugins[usr] = plugin
            evidence.macroInputTokens.formUnion(tokens)
            evidence.sites[usr, default: []].formUnion(tokens)
            for token in tokens { evidence.bindings[token, default: []].insert(usr) }
        }
    }

    private func identifierTokens(for name: Name, using evidence: SemanticEvidence) -> Set<SourceSite> {
        let tokens = literals[name.spelling, default: []].filter { evidence.modulesByPath[$0.file] == [name.plugin] }
        return tokens
    }

    func resolveOutputs(using evidence: SemanticEvidence) throws -> [Binding] {
        var bindings: [Binding] = []
        var outputs = selected
        for name in declaredOutputs.keys where !identifierTokens(for: name, using: evidence).isEmpty {
            guard evidence.generatedDefinitions.values.contains(where: { $0[name.spelling] != nil }) else { continue }
            outputs[name.plugin, default: []].insert(name.spelling)
        }
        for plugin in outputs.keys.sorted() {
            for spelling in outputs[plugin, default: []].sorted() {
                let name = Name(plugin: plugin, spelling: spelling)
                let binding = try bind(name, using: evidence)
                bindings.append(binding)
            }
        }
        return bindings
    }

    private func bind(_ name: Name, using evidence: SemanticEvidence) throws -> Binding {
        let identifiers = identifierTokens(for: name, using: evidence)
        guard !identifiers.isEmpty, let declarations = declaredOutputs[name],
              declarations.keys.allSatisfy({ evidence.bindings[$0]?.isEmpty == false }) else {
            throw Failure("Missing named declaration or identifier token for \(name.plugin).\(name.spelling).")
        }

        var modules: [String: String] = [:]
        for (anchor, outputs) in evidence.generatedDefinitions {
            guard let identities = outputs[name.spelling],
                  let definitions = macroDefinitions(at: anchor, using: evidence),
                  definitions.allSatisfy({ declarations[$0] != nil }) else { continue }
            for usr in identities {
                guard let module = evidence.generatedModules[usr] else {
                    throw Failure("Unowned expansion of \(name.spelling) at \(anchor).")
                }
                modules[usr] = module
            }
        }
        guard !modules.isEmpty else { throw Failure("No indexed expansion for \(name.plugin).\(name.spelling).") }
        let sites = identifiers.union(declarations.values.joined())
        let binding = Binding(name: name, sharedSites: sites, modulesByIdentity: modules)
        return binding
    }

    func invokes(_ plugin: String, at anchor: SourceSite, within invocation: SourceExtent, using evidence: SemanticEvidence) -> Bool {
        if let definitions = macroDefinitions(at: anchor, using: evidence),
           definitions.allSatisfy({ plugins[$0] == plugin }) { return true }

        // The compiler attributes a forwarded macro's generated uses to the
        // enclosing expansion. Require the same macro identity at that anchor
        // and at a separately bound call inside the written invocation.
        for usr in evidence.nestedMacroReferences[anchor, default: []] {
            guard let definition = evidence.declarations[usr]?.definition, plugins[definition] == plugin else { continue }
            let forwarded = evidence.sites[usr, default: []].contains { site in
                site.file == anchor.file && site != anchor && invocation.contains(site) && evidence.bindings[site] == [usr]
            }
            if forwarded { return true }
        }
        return false
    }

    private func macroDefinitions(at anchor: SourceSite, using evidence: SemanticEvidence) -> [SourceSite]? {
        guard let invocation = invocations[anchor], let identities = evidence.bindings[invocation],
              !identities.isEmpty else { return nil }
        let definitions = identities.compactMap { evidence.declarations[$0]?.definition }
        guard definitions.count == identities.count else { return nil }
        return definitions
    }
}
