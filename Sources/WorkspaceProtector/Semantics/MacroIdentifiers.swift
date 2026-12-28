import SwiftSyntax

extension SemanticEvidence {
    /// A dependency's declarations are outside the staged source tree. Use
    /// the module in Swift's symbol identity even when a library re-exports it.
    func isSwiftProtectMarker(at name: SourceSite) throws -> Bool {
        guard let identities = bindings[name],
              identities.contains(where: { $0.hasPrefix("s:12SwiftProtect") }) else { return false }
        guard identities.count == 1 else {
            throw Failure("Ambiguous SwiftProtect marker at \(name.file):\(name.line).")
        }
        return true
    }
}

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
    private var implementationTypes: [SourceSite: SourceSite] = [:]
    private(set) var implementations: [String: [SourceSite: String]] = [:]
    private var declaredOutputs: [Name: [SourceSite: Set<SourceSite>]] = [:]
    private var literals: [String: Set<SourceSite>] = [:]
    private var possibleLabelFiles: [String: Set<String>] = [:]
    private(set) var identifierLiterals: [SourceSite: SourceSite] = [:]
    private var invocations: [SourceSite: SourceSite] = [:]
    private(set) var qualifiedAttributeNames: [SourceSite: SourceSite] = [:]

    init(selected: [String: Set<String>], acceptsInputs: Bool) {
        self.selected = selected
        self.acceptsInputs = acceptsInputs
    }

    mutating func collectDeclaration(_ macro: MacroDeclSyntax, at site: SourceSite, locations: SourceLocationConverter) {
        guard let definition = macro.definition?.value.as(MacroExpansionExprSyntax.self),
              let plugin = MacroImplementation.pluginModule(of: definition) else { return }
        plugins[site] = plugin
        if let type = definition.arguments.first(where: { $0.label?.text == "type" }),
           let literal = type.expression.as(StringLiteralExprSyntax.self),
           let name = literal.representedLiteralValue {
            implementations[macro.name.text, default: [:]][site] = plugin + "." + name
            let position = locations.location(for: literal.segments.positionAfterSkippingLeadingTrivia)
            implementationTypes[site] = SourceSite(file: site.file, line: position.line, column: position.column)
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
        let nameSite = SourceSite(file: anchor.file, line: location.line, column: location.column)
        invocations[anchor] = nameSite
        // Swift can index @Module.Macro at the start of Module. Only Macro
        // is the identifier that a reference to the macro may rewrite.
        if let attribute = parent.as(AttributeSyntax.self), attribute.attributeName.is(MemberTypeSyntax.self) {
            let start = locations.location(for: attribute.attributeName.positionAfterSkippingLeadingTrivia)
            let qualifier = SourceSite(file: anchor.file, line: start.line, column: start.column)
            qualifiedAttributeNames[qualifier] = nameSite
        }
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
        case "LinkMacroIdentifier", "MacroInput":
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
    /// Other text can keep a generated label fixed but is never rewritten here.
    mutating func collectLiteral(_ token: TokenSyntax, at site: SourceSite, locations: SourceLocationConverter) -> Bool {
        if acceptsInputs { collectPossibleLabels(in: token.text, file: site.file) }
        guard acceptsInputs || selected.values.contains(where: { $0.contains(token.text) }),
              let literal = token.parent?.parent?.parent?.as(StringLiteralExprSyntax.self),
              literal.representedLiteralValue == token.text,
              let call = literal.parent?.parent?.parent?.as(FunctionCallExprSyntax.self),
              call.arguments.first?.expression.id == literal.id,
              let member = call.calledExpression.as(MemberAccessExprSyntax.self),
              member.declName.baseName.text == "identifier", let base = member.base?.trimmedDescription,
              base == "TokenSyntax" || base == "SwiftSyntax.TokenSyntax" else { return false }
        literals[token.text, default: []].insert(site)
        let position = locations.location(for: member.declName.baseName.positionAfterSkippingLeadingTrivia)
        let callee = SourceSite(file: site.file, line: position.line, column: position.column)
        identifierLiterals[callee] = site
        return true
    }

    /// A plug-in can construct a label as its own token or embed it in a
    /// template such as "(count: 1)". Both forms are outside the call index.
    private mutating func collectPossibleLabels(in text: String, file: String) {
        let segments = text.split(separator: ":", omittingEmptySubsequences: false)
        for prefix in segments.dropLast() {
            let label = prefix.reversed().drop(while: \.isWhitespace).prefix { $0.isLetter || $0.isNumber || $0 == "_" }
            if !label.isEmpty { possibleLabelFiles[String(label.reversed()), default: []].insert(file) }
        }
        if !text.isEmpty, text.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
            possibleLabelFiles[text, default: []].insert(file)
        }
    }

    func indexesImplementation(in module: String) -> Bool {
        acceptsInputs && plugins.values.contains(module)
    }

    func linkIdentifiers(in evidence: inout SemanticEvidence, source: SourceCatalog) throws {
        var links = try explicitLinks(using: evidence)
        evidence.macroOutputs = try resolveOutputs(using: evidence)
        for output in evidence.macroOutputs {
            for usr in output.modulesByIdentity.keys { links.plugins[usr] = output.name.plugin }
        }
        resolveExpansionReferences(in: source, using: evidence, into: &links)
        apply(links, calls: source.calls, to: &evidence)
    }

    private struct Links {
        var plugins: [String: String] = [:]
        var tokens: [String: Set<SourceSite>] = [:]
        var unresolvedFreestanding = Set<String>()
        var unresolvedAttached = Set<String>()
        var generatedReferences = Set<String>()
    }

    private func explicitLinks(using evidence: SemanticEvidence) throws -> Links {
        var links = Links()
        for (anchor, declarations) in inputDeclarations where evidence.modulesByPath[anchor.file]?.isEmpty == false {
            guard !declarations.isEmpty else {
                throw Failure("Expected a named declaration, simple property or enum with named cases at \(anchor).")
            }
            let inputs = try declarations.flatMap { try indexedInputs(at: $0, using: evidence) }
            let plugin = try inputPlugin(at: anchor, inputs: inputs, using: evidence)
            for input in inputs {
                let name = Name(plugin: plugin, spelling: input.spelling)
                let tokens = identifierTokens(for: name, using: evidence)
                guard !tokens.isEmpty, declaredOutputs[name] == nil else {
                    throw Failure("Missing or conflicting linked identifier for \(plugin).\(name.spelling) at \(input.definition).")
                }
                links.plugins[input.usr] = plugin
                links.tokens[input.usr, default: []].formUnion(tokens)
            }
        }
        return links
    }

    /// A project-defined marker belongs to its own plug-in. SwiftProtect's
    /// markers instead identify the project plug-in by the names it generates.
    private func inputPlugin(at anchor: SourceSite, inputs: [IndexedDeclaration],
                             using evidence: SemanticEvidence) throws -> String {
        if let marker = invocations[anchor], try evidence.isSwiftProtectMarker(at: marker) {
            let candidates = Set(plugins.values).filter { plugin in
                inputs.allSatisfy { input in
                    let name = Name(plugin: plugin, spelling: input.spelling)
                    return !identifierTokens(for: name, using: evidence).isEmpty
                }
            }
            guard candidates.count == 1, let plugin = candidates.first else {
                let names = Set(inputs.map(\.spelling)).sorted().joined(separator: ", ")
                throw Failure("Expected one project macro plug-in with TokenSyntax.identifier literals for \(names) at \(anchor.file):\(anchor.line). Found \(candidates.sorted()).")
            }
            return plugin
        }

        guard let definitions = macroDefinitions(at: anchor, using: evidence),
              definitions.count == 1, let marker = definitions.first, let plugin = plugins[marker] else {
            throw Failure("Cannot resolve macro identifier annotation at \(anchor).")
        }
        return plugin
    }

    private func indexedInputs(at site: SourceSite, using evidence: SemanticEvidence) throws -> [IndexedDeclaration] {
        let inputs = evidence.bindings[site, default: []].compactMap { evidence.declarations[$0] }.filter { $0.definition == site }
        guard !inputs.isEmpty else { throw Failure("Missing indexed declaration for linked identifier at \(site).") }
        return inputs
    }

    private func identifierTokens(for name: Name, using evidence: SemanticEvidence) -> Set<SourceSite> {
        let tokens = literals[name.spelling, default: []].filter { evidence.modulesByPath[$0.file] == [name.plugin] }
        return tokens
    }

    private func resolveOutputs(using evidence: SemanticEvidence) throws -> [Binding] {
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

    private func invokes(_ plugin: String, at anchor: SourceSite, within invocation: SourceExtent, using evidence: SemanticEvidence) -> Bool {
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

extension MacroIdentifiers {
    /// Resolve all expansions against the original bindings before adding
    /// plug-in sites. A newly linked literal must never look like a reference
    /// written by the caller of a different macro.
    private func resolveExpansionReferences(in source: SourceCatalog, using evidence: SemanticEvidence,
                                            into links: inout Links) {
        let reachable = evidence.macroExpansions.reachableIdentifiers()
        for (anchor, references) in evidence.implicitMacroReferences {
            guard let scope = source.freestandingMacros[anchor] ?? source.annotatedDeclarations[anchor] else { continue }
            let implementation = implementation(at: anchor, using: evidence)
            for usr in references where evidence.exclusions[usr] == nil {
                if let declaration = evidence.declarations[usr],
                   source.functionsKeepingBaseName.contains(declaration.definition) { continue }
                if forwarded(usr, at: anchor, within: scope, using: evidence) { continue }
                if let plugin = links.plugins[usr], invokes(plugin, at: anchor, within: scope, using: evidence) { continue }

                if let implementation, let tokens = reachable[implementation.usr],
                   let declaration = evidence.declarations[usr],
                   let matches = matchingIdentifiers(for: declaration, in: implementation, reachable: tokens, using: evidence) {
                    links.tokens[usr, default: []].formUnion(matches)
                } else if source.freestandingMacros[anchor] != nil {
                    links.unresolvedFreestanding.insert(usr)
                } else if implementation != nil {
                    links.unresolvedAttached.insert(usr)
                } else {
                    links.generatedReferences.insert(usr)
                }
            }
        }
    }

    private func forwarded(_ usr: String, at anchor: SourceSite, within scope: SourceExtent,
                           using evidence: SemanticEvidence) -> Bool {
        let supplied = evidence.sites[usr]?.contains { site in
            site.file == anchor.file && site != anchor && scope.contains(site)
        }
        return supplied == true
    }

    private func apply(_ links: Links, calls: SourceCalls, to evidence: inout SemanticEvidence) {
        evidence.generatedReferences.formUnion(links.generatedReferences)
        for usr in links.unresolvedAttached { evidence.exclusions[usr] = "implicit reference introduced by attached macro" }
        for usr in links.unresolvedFreestanding { evidence.exclusions[usr] = "implicit reference introduced by freestanding macro" }
        for (usr, tokens) in links.tokens {
            evidence.macroInputTokens.formUnion(tokens)
            evidence.sites[usr, default: []].formUnion(tokens)
            for token in tokens { evidence.bindings[token, default: []].insert(usr) }
            keepGeneratedLabels(of: usr, linkedAt: tokens, calls: calls, in: &evidence)
        }
    }

    private func keepGeneratedLabels(of usr: String, linkedAt tokens: Set<SourceSite>, calls: SourceCalls,
                                     in evidence: inout SemanticEvidence) {
        guard let declaration = evidence.declarations[usr], declaration.kind != "macro",
              calls.hasSignature(at: declaration.definition) else { return }
        let modules = Set(tokens.flatMap { evidence.modulesByPath[$0.file] ?? [] })
        let labels = calls.generatedLabels(of: declaration.definition) { label in
            let files = possibleLabelFiles[label] ?? []
            return files.contains { !modules.isDisjoint(with: evidence.modulesByPath[$0] ?? []) }
        }
        evidence.generatedArgumentLabels.formUnion(labels)
    }

    /// Follow the selected declaration through #externalMacro to the type
    /// bound by the index. A shared call must select the same implementation
    /// in every build. Nested expansions can be attributed to the outer call.
    private func implementation(at anchor: SourceSite, using evidence: SemanticEvidence) -> IndexedDeclaration? {
        guard acceptsInputs, evidence.nestedMacroReferences[anchor] == nil,
              let definitions = macroDefinitions(at: anchor, using: evidence) else { return nil }
        var implementations = Set<String>()
        for definition in definitions {
            guard let typeSite = implementationTypes[definition], let identities = evidence.bindings[typeSite],
                  identities.count == 1 else { return nil }
            implementations.formUnion(identities)
        }
        guard implementations.count == 1, let usr = implementations.first else { return nil }
        return evidence.declarations[usr]
    }

    private func matchingIdentifiers(for declaration: IndexedDeclaration, in implementation: IndexedDeclaration,
                                     reachable: Set<SourceSite>, using evidence: SemanticEvidence) -> Set<SourceSite>? {
        guard !declaration.local, declaration.kind != "macro", declaration.kind != "parameter" else { return nil }
        let name = Name(plugin: implementation.module, spelling: declaration.spelling)
        guard declaredOutputs[name] == nil else { return nil }
        let matches = identifierTokens(for: name, using: evidence).intersection(reachable)
        return matches.isEmpty ? nil : matches
    }
}
