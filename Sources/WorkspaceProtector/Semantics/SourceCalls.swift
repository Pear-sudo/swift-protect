import Foundation
import SwiftSyntax

struct SourceCalls {
    struct Label {
        let name: String
        let definition: SourceSite
        let sharesParameterName: Bool
    }

    private var labelsByName: [String: [SourceSite: ArgumentCallee]] = [:]
    private var definitions: [SourceSite: [Label]] = [:]
    private var defaultedLabels = Set<SourceSite>()
    private var arguments: [SourceSite: [String: Set<SourceSite>]] = [:]

    func hasLabel(_ name: String) -> Bool { labelsByName[name] != nil }
    func hasSignature(at site: SourceSite) -> Bool { definitions[site] != nil }

    /// Linking the callee supplies no edit location for labels in a generated
    /// call. Required labels must stay fixed. A defaulted label can be omitted,
    /// so also check whether the plug-in spells it in generated source.
    func generatedLabels(of signature: SourceSite, mentioned: (String) -> Bool) -> Set<SourceSite> {
        var fixed = Set<SourceSite>()
        for label in definitions[signature] ?? [] {
            if !defaultedLabels.contains(label.definition) || mentioned(label.name) {
                fixed.insert(label.definition)
            }
        }
        return fixed
    }

    func unboundArguments(using evidence: SemanticEvidence) -> [String: [SourceSite: ArgumentCallee]] {
        let unbound = labelsByName.mapValues { sites in sites.filter { evidence.bindings[$0.key] == nil } }
        return unbound
    }

    /// Records signature syntax and identifies caller-written labels before ordinary reference collection.
    mutating func collect(_ token: TokenSyntax, at site: SourceSite, locations: SourceLocationConverter) -> Bool {
        if let function = token.parent?.as(FunctionDeclSyntax.self), function.name == token {
            collect(function.signature, at: site, locations: locations)
        } else if let subscriptDecl = token.parent?.as(SubscriptDeclSyntax.self), subscriptDecl.subscriptKeyword == token {
            definitions[site] = subscriptDecl.parameterClause.parameters.compactMap { parameter in
                guard parameter.secondName != nil else { return nil }
                return Self.label(parameter.firstName, in: site.file, locations: locations, sharesParameterName: false)
            }
        } else if let macro = token.parent?.as(MacroDeclSyntax.self), macro.name == token {
            collect(macro.signature, at: site, locations: locations)
        } else if let initializer = token.parent?.as(InitializerDeclSyntax.self), initializer.initKeyword == token,
                  DeclarationPolicy.mayRenameLabels(of: initializer) {
            collect(initializer.signature, at: site, locations: locations)
        } else if let element = token.parent?.as(EnumCaseElementSyntax.self), element.name == token,
                  let parameters = element.parameterClause?.parameters {
            let labels = parameters.compactMap { parameter -> Label? in
                guard let token = parameter.firstName else { return nil }
                return Self.label(token, in: site.file, locations: locations, sharesParameterName: false)
            }
            definitions[site] = labels
        }
        let parent = token.parent
        guard parent?.as(LabeledExprSyntax.self)?.label == token || parent?.as(DeclNameArgumentSyntax.self)?.name == token
                || parent?.as(MultipleTrailingClosureElementSyntax.self)?.label == token else { return false }
        let name = token.text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
        let callee = ArgumentCallee.resolve(for: token, file: site.file, locations: locations)
        labelsByName[name, default: [:]][site] = callee
        if case .named(let anchor) = callee { arguments[anchor, default: [:]][name, default: []].insert(site) }
        return true
    }

    private mutating func collect(_ signature: FunctionSignatureSyntax, at site: SourceSite, locations: SourceLocationConverter) {
        let labels = signature.parameterClause.parameters.compactMap { parameter in
            let label = Self.label(parameter.firstName, in: site.file, locations: locations,
                                   sharesParameterName: parameter.secondName == nil)
            if parameter.defaultValue != nil, let label { defaultedLabels.insert(label.definition) }
            return label
        }
        definitions[site] = labels
    }

    private static func label(_ token: TokenSyntax, in file: String, locations: SourceLocationConverter,
                              sharesParameterName: Bool) -> Label? {
        guard token.text != "_" else { return nil }
        let name = token.text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
        let position = locations.location(for: token.positionAfterSkippingLeadingTrivia)
        let definition = SourceSite(file: file, line: position.line, column: position.column)
        let label = Label(name: name, definition: definition, sharesParameterName: sharesParameterName)
        return label
    }

    struct Argument {
        let signature: IndexedDeclaration
        let label: Label
        let uses: Set<SourceSite>
    }

    /// A label may serve several physical definitions in an override family,
    /// or one definition compiled into multiple products. Every use must agree.
    func editableArguments(of signatures: [IndexedDeclaration], evidence: SemanticEvidence) -> [[Argument]] {
        guard let first = signatures.first, let labels = definitions[first.definition], !labels.isEmpty else { return [] }
        let identities = relatedIdentities(of: signatures, evidence: evidence)
        guard identities.isDisjoint(with: evidence.generatedReferences),
              identities.allSatisfy({ evidence.exclusions[$0] == nil && evidence.relationships[$0, default: []].isSubset(of: identities) })
        else { return [] }

        let targets = Set(identities.map { usr in
            first.kind == "constructor" ? CompiledCalls.Target.initializer(usr) : .function(usr)
        })
        let uses = Set(identities.flatMap { evidence.sites[$0] ?? [] }).subtracting(signatures.map(\.definition))
        for site in uses where arguments[site] != nil {
            guard let callees = evidence.calls.targets(of: .named(site)), !callees.isEmpty, callees.isSubset(of: targets) else { return [] }
        }

        // A signature can reuse an external label. Give those positions the same
        // new spelling so defaulted parameters cannot make a call ambiguous.
        var groups: [String: [Argument]] = [:]
        for signature in signatures {
            guard let parameters = definitions[signature.definition], parameters.map(\.name) == labels.map(\.name) else { return [] }
            for label in parameters {
                let sites = uses.reduce(into: Set<SourceSite>()) { $0.formUnion(arguments[$1]?[label.name] ?? []) }
                groups[label.name, default: []].append(Argument(signature: signature, label: label, uses: sites))
            }
        }
        let ordered = groups.sorted { $0.key < $1.key }.map(\.value)
        return ordered
    }

    private func relatedIdentities(of signatures: [IndexedDeclaration], evidence: SemanticEvidence) -> Set<String> {
        var identities = Set(signatures.map(\.usr))
        var pending = identities
        while let signature = pending.popFirst() {
            for inherited in evidence.relationships[signature, default: []] where evidence.implicitWitnesses.contains(inherited) {
                if identities.insert(inherited).inserted { pending.insert(inherited) }
            }
        }
        return identities
    }
}
