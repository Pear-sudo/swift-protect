import SwiftSyntax

enum ReferenceForm {
    case unqualified, explicitSelf, implicitBase, explicitBase, typeName

    static func of(_ token: TokenSyntax) -> Self? {
        let parent = token.parent
        if parent?.as(IdentifierTypeSyntax.self)?.name == token || parent?.as(MemberTypeSyntax.self)?.name == token {
            return .typeName
        }
        guard parent?.as(DeclReferenceExprSyntax.self)?.baseName == token else { return nil }
        if let member = parent?.parent?.as(MemberAccessExprSyntax.self), member.declName.baseName == token {
            guard let base = member.base else { return .implicitBase }
            let selfReference = base.as(DeclReferenceExprSyntax.self)?.baseName.tokenKind == .keyword(.self)
            return selfReference ? .explicitSelf : .explicitBase
        }
        if parent?.parent?.is(KeyPathPropertyComponentSyntax.self) == true { return .explicitBase }
        return .unqualified
    }
}

struct UnresolvedUses {
    private let references: [String: Set<SourceSite>]
    private let source: SourceCatalog
    private let evidence: SemanticEvidence
    private let argumentLabels: [String: [SourceSite: ArgumentCallee]]

    static func collect(in source: SourceCatalog, using evidence: SemanticEvidence) -> Self {
        // SwiftPM evaluates the manifest before it can build the package's modules.
        let manifests = source.packageManifests.filter { evidence.modulesByPath[$0] == nil }
        var excludedFiles = evidence.nonProductSources
        if source.strictCandidates == nil { excludedFiles.formUnion(manifests) }
        let references = unresolvedReferences(in: source, evidence: evidence, excluding: excludedFiles)
        let labels = source.calls.unboundArguments(using: evidence).mapValues { $0.filter { !excludedFiles.contains($0.key.file) } }
        let uses = Self(references: references, source: source, evidence: evidence, argumentLabels: labels)
        return uses
    }

    private static func unresolvedReferences(in source: SourceCatalog, evidence: SemanticEvidence,
                                             excluding excludedFiles: Set<String>) -> [String: Set<SourceSite>] {
        let candidates = source.strictCandidates == nil ? source.possibleReferences : source.spellings
        var unresolved: [String: Set<SourceSite>] = [:]
        for (name, sites) in candidates {
            let unbound = sites.filter {
                evidence.bindings[$0] == nil && !excludedFiles.contains($0.file)
                    && !evidence.tupleReads.contains($0) && !source.lexicalBindings.implicitParameters.contains($0) && !source.compilerCalls.contains($0)
            }
            if !unbound.isEmpty { unresolved[name] = unbound }
        }
        // A shorthand binding also reads the previously visible value at the same token.
        for (name, sites) in source.shorthandSites {
            for site in sites where !excludedFiles.contains(site.file) && !source.lexicalBindings.implicitParameters.contains(site) {
                if evidence.shorthandInitializers[site] != nil { continue }
                let identities = evidence.bindings[site] ?? []
                let definesBinding = identities.contains { evidence.declarations[$0]?.definition == site }
                if identities.count < 2 || !definesBinding { unresolved[name, default: []].insert(site) }
            }
        }
        return unresolved
    }

    func references(to spelling: String) -> Set<SourceSite> { references[spelling] ?? [] }

    func references(to declaration: IndexedDeclaration) -> Set<SourceSite> {
        if declaration.kind == "macro" && source.strictCandidates == nil {
            let uses = source.macroUses[declaration.spelling] ?? []
            let unresolved = uses.filter { evidence.bindings[$0] == nil && !evidence.nonProductSources.contains($0.file) }
            return unresolved
        }
        let fileScoped = source.strictCandidates == nil && source.fileScopedDeclarations.contains(declaration.definition)
        let limitedToFile = declaration.local || declaration.kind == "parameter" || fileScoped
        let lexicalBinding = declaration.kind == "parameter" || declaration.local && ["variable", "function"].contains(declaration.kind)
        let found = references(to: declaration.spelling).filter { site in
            if limitedToFile && declaration.definition.file != site.file { return false }
            guard source.strictCandidates == nil, !source.unparsedFiles.contains(site.file) else { return true }
            if lexicalBinding || declaration.kind == "genericParameter", let scope = source.callableScopes[declaration.definition] {
                if site.file != declaration.definition.file || !scope.contains(site) { return false }
            }
            guard let form = source.referenceForms[site] else { return true }
            if declaration.kind == "instanceMethod" && source.valueProjections.contains(site) { return false }
            let isType = ["struct", "enum", "class", "protocol", "typealias", "genericParameter", "associatedType"].contains(declaration.kind)
            if isType, let base = source.qualifiedTypes[site] ?? source.explicitBases[site], let bindings = evidence.bindings[base],
               bindings.allSatisfy({ evidence.declarations[$0]?.kind == "struct" || evidence.declarations[$0]?.kind == "enum" }),
               !source.memberLookup.canSupplyTypeMember(declaration, on: bindings, evidence: evidence) { return false }
            switch form {
            case .typeName:
                return isType
            case .explicitBase: return !lexicalBinding
            case .implicitBase: return !lexicalBinding && !["instanceProperty", "instanceMethod"].contains(declaration.kind)
            case .explicitSelf where lexicalBinding: return false
            case .unqualified, .explicitSelf:
                guard ["instanceProperty", "instanceMethod", "staticProperty", "staticMethod", "enumConstant"].contains(declaration.kind) else { return true }
                return source.memberLookup.canReferWithoutReceiver(to: declaration, at: site, evidence: evidence)
            }
        }
        return found
    }

    func argumentLabels(for property: IndexedDeclaration) -> Set<SourceSite> {
        // A type macro can publish an initializer for a private field.
        let limitedToFile = source.fieldsInFileScopedTypes.contains(property.definition)
        let matches = (argumentLabels[property.spelling] ?? [:]).filter { site, callee in
            (!limitedToFile || property.definition.file == site.file)
                && evidence.memberwiseInitializers.couldInitialize(property: property.usr, targets: evidence.calls.targets(of: callee))
        }
        let sites = Set(matches.keys)
        return sites
    }
}
