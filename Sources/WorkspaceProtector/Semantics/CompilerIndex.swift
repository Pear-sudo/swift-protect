import Foundation
import IndexStore

struct IndexedDeclaration {
    let usr: String
    let module: String
    let spelling: String
    let definition: SourceSite
    let kind: String
    let local: Bool
}

struct SemanticEvidence {
    var declarations: [String: IndexedDeclaration] = [:]
    var keywordSignatures: [String: IndexedDeclaration] = [:]
    var implicitWitnesses: Set<String> = []
    var linkedInitializerFields: Set<String> = []
    private(set) var repeatedDefinitions: [String: Set<SourceSite>] = [:]
    var sites: [String: Set<SourceSite>] = [:]
    var bindings: [SourceSite: Set<String>] = [:]
    private(set) var shorthandInitializers: [SourceSite: SourceSite] = [:]
    private(set) var shorthandReadCounts: [String: Int] = [:]
    var relationships: [String: Set<String>] = [:]
    var exclusions: [String: String] = [:]
    var nonProductSources: Set<String> = []
    var modulesByPath: [String: Set<String>] = [:]
    enum ExtensionReceiver: Hashable { case value(String), other }
    var extensionReceivers: [SourceSite: Set<ExtensionReceiver>] = [:]
    var generatedDefinitions: [SourceSite: [String: Set<String>]] = [:]
    var generatedModules: [String: String] = [:]
    var macroOutputs: [MacroIdentifiers.Binding] = []
    var macroInputPlugins: [String: String] = [:]
    var macroInputTokens: Set<SourceSite> = []
    var tupleReads: Set<SourceSite> = []
    var tupleLabels: [SourceSite: [TupleResultLabels.Label]] = [:]
    var witnesses = AssociatedTypeWitnesses()
    var calls = CompiledCalls()
    var generatedReferences: Set<String> = []
    var implicitMacroReferences: [SourceSite: Set<String>] = [:]
    var nestedMacroReferences: [SourceSite: Set<String>] = [:]
    var memberwiseInitializers = MemberwiseInitializers()
    var projections = PropertyProjections()

    mutating func record(_ declaration: IndexedDeclaration) {
        let usr = declaration.usr
        if let previous = declarations[usr], previous.definition != declaration.definition {
            repeatedDefinitions[usr, default: [previous.definition]].insert(declaration.definition)
            let first = previous.definition
            let next = declaration.definition
            if (first.file, first.line, first.column) < (next.file, next.line, next.column) { return }
        }
        declarations[usr] = declaration
    }

    /// In a shorthand optional binding the same token reads an existing value
    /// and declares a new local. Split the roles only when the indexed reads
    /// agree on one written declaration, including in shared source files.
    mutating func separateShorthandReads(in source: SourceCatalog) {
        for (spelling, conditions) in source.shorthandSites {
            for site in conditions where !source.sourceTextSites.contains(site) && !source.lexicalBindings.implicitParameters.contains(site) {
                separateShorthandRead(at: site, spelling: spelling)
            }
        }
    }

    private mutating func separateShorthandRead(at site: SourceSite, spelling: String) {
        guard let identities = bindings[site], identities.count > 1,
              identities.allSatisfy({ declarations[$0]?.spelling == spelling && repeatedDefinitions[$0] == nil })
        else { return }

        let locals = identities.filter { declarations[$0]?.definition == site }
        let reads = identities.subtracting(locals)
        let definitions = Set(reads.compactMap { declarations[$0]?.definition })
        guard !locals.isEmpty, locals.allSatisfy({ declarations[$0]?.local == true }),
              definitions.count == 1, let definition = definitions.first else { return }

        bindings[site] = locals
        shorthandInitializers[site] = definition
        for usr in reads {
            sites[usr]?.remove(site)
            shorthandReadCounts[usr, default: 0] += 1
        }
    }
}

struct CompilerIndex {
    let records: CompilationRecords

    private enum ModuleRole { case protected, external }

    func collect(files: [URL], ownedModules: Set<String>,
                 nonProductSources: Set<String> = [], source: SourceCatalog) throws -> SemanticEvidence {
        let paths = Set(files.map { $0.canonical.path })
        let staged = records.providers.filter { paths.contains($0.path) }
        let missing = ownedModules.subtracting(staged.map(\.module))
        guard missing.isEmpty else { throw Failure("No indexed staged source for \(missing.sorted().joined(separator: ", ")).") }

        var evidence = SemanticEvidence()
        if let conflict = staged.first(where: { nonProductSources.contains($0.path) }) {
            throw Failure("Non-product source compiled by \(conflict.module): \(conflict.path)")
        }
        evidence.nonProductSources = nonProductSources
        let pathsAndProviders = Dictionary(grouping: staged, by: \.path).sorted { $0.key < $1.key }
        for (path, providers) in pathsAndProviders {
            evidence.modulesByPath[path] = ownedModules.intersection(providers.map(\.module))
            let ordered = providers.sorted { ($0.module, $0.recordName) < ($1.module, $1.recordName) }
            try collect(ordered, source: source, ownedModules: ownedModules, evidence: &evidence)
        }
        source.repeatedCalls.bind(in: &evidence)
        let witnesses = evidence.witnesses
        witnesses.link(in: &evidence, source: source)
        bindMacroImplementations(in: source, evidence: &evidence)
        if source.strictCandidates == nil {
            source.lexicalBindings.bind(in: &evidence, source: source)
            bindMemberwiseArguments(in: source, evidence: &evidence)
            source.tupleResults.resolve(in: &evidence, source: source)
        }
        try source.macroIdentifiers.bindInputs(in: &evidence)
        evidence.macroOutputs = try source.macroIdentifiers.resolveOutputs(using: evidence)
        preserveIntroducedMacroReferences(in: source, evidence: &evidence)
        try excludeExternalConsumers(outside: staged, evidence: &evidence)
        for (usr, sites) in evidence.repeatedDefinitions {
            // Swift can give several local pattern bindings the same identity. They
            // may change together only when each site declares an ordinary local.
            guard let declaration = evidence.declarations[usr], declaration.local,
                  sites.allSatisfy({ source.declarations[$0] == .identifier && source.canEdit($0, spelling: declaration.spelling) })
            else {
                evidence.exclusions[usr] = "multiple authored definitions"
                continue
            }
        }
        if source.strictCandidates == nil {
            let memberwise = evidence.memberwiseInitializers
            memberwise.linkRequiredLabels(in: &evidence, source: source)
            try checkFileScopeAssertions(in: source, using: evidence)
            evidence.separateShorthandReads(in: source)
        }
        return evidence
    }

    private func checkFileScopeAssertions(in source: SourceCatalog, using evidence: SemanticEvidence) throws {
        for site in source.assertedFileScopedReferences {
            for usr in evidence.bindings[site] ?? [] where evidence.declarations[usr]?.definition == site {
                if let use = evidence.sites[usr]?.first(where: { $0.file != site.file }) {
                    throw Failure("@FileScopedReferences at \(site) conflicts with an indexed use at \(use).")
                }
            }
        }
    }

    private func collect(_ providers: [CompilationRecords.Provider], source: SourceCatalog,
                         ownedModules: Set<String>, evidence: inout SemanticEvidence) throws {
        var providerCounts: [SourceSite: Int] = [:]
        var compiledCalls: [[SourceSite: Set<CompiledCalls.Reference>]] = []
        var modulesBySite: [SourceSite: Set<String>] = [:]
        let modules = Set(providers.map(\.module))
        let conditionalRegions = providers.first.flatMap { source.conditionalRegions[$0.path] } ?? []
        for provider in providers {
            var calls: [SourceSite: Set<CompiledCalls.Reference>] = [:]
            let role: ModuleRole = ownedModules.contains(provider.module) ? .protected : .external
            let boundSites = try collectBindings(in: provider, role: role,
                                                 source: source, evidence: &evidence, calls: &calls)
            compiledCalls.append(calls)
            if providers.count > 1 {
                for site in boundSites {
                    providerCounts[site, default: 0] += 1
                    if !conditionalRegions.isEmpty { modulesBySite[site, default: []].insert(provider.module) }
                }
            }
        }
        let configurations = providers.map(\.module)
        evidence.calls.recordCalls(compiledCalls, modules: configurations, conditionalRegions: conditionalRegions)
        for (site, count) in providerCounts where count != providers.count {
            if modulesBySite[site] == modules && conditionalRegions.contains(where: { $0.contains(site) }) { continue }
            for usr in evidence.bindings[site] ?? [] { evidence.exclusions[usr] = "unresolved shared-source reference" }
        }
    }

    private func collectBindings(in provider: CompilationRecords.Provider, role: ModuleRole, source: SourceCatalog,
                                 evidence: inout SemanticEvidence, calls: inout [SourceSite: Set<CompiledCalls.Reference>]) throws -> Set<SourceSite> {
        let record = try records.record(for: provider)
        var boundSites: Set<SourceSite> = []
        record.occurrences.forEach { occurrence in
            let site = SourceSite(file: provider.path, line: occurrence.position.line, column: occurrence.position.column)
            evidence.witnesses.collect(occurrence)
            if let reference = CompiledCalls.reference(from: occurrence) {
                calls[site, default: []].insert(reference)
            }
            if occurrence.roles.contains(.definition) {
                evidence.calls.recordDefinition(occurrence, at: site)
                evidence.memberwiseInitializers.recordDeclaration(occurrence, at: site, source: source)
                evidence.projections.collect(occurrence, at: site, source: source)
            }
            if let site = bind(occurrence, at: site, in: provider, role: role, source: source, evidence: &evidence) {
                boundSites.insert(site)
            }
            return .continue
        }
        return boundSites
    }

    private func bind(_ occurrence: borrowing IndexStoreOccurrence, at site: SourceSite, in provider: CompilationRecords.Provider, role: ModuleRole,
                      source: SourceCatalog, evidence: inout SemanticEvidence) -> SourceSite? {
        let symbol = occurrence.symbol
        guard symbol.language == .swift, symbol.subKind == .none || symbol.subKind == .swiftGenericTypeParam
                || symbol.subKind == .swiftAssociatedtype || symbol.subKind == .swiftSubscript else { return nil }
        if symbol.kind == .constructor || symbol.subKind == .swiftSubscript {
            recordKeywordSignature(occurrence, at: site, module: provider.module, role: role, source: source, evidence: &evidence)
            return nil
        }
        // Payload labels are indexed as parameters even though there is no local
        // variable. Their references belong to the case signature.
        if symbol.kind == .parameter, occurrence.roles.contains(.definition),
           source.authoredNames[site]?.contains(where: { $0.kind == "enum payload label" }) == true { return nil }
        let spelling = String(symbol.name.string.prefix { $0 != "(" })
        guard !spelling.isEmpty else { return nil }

        let usr = symbol.usr.string
        if source.memberLookup.extensionTargets.contains(site), occurrence.roles.contains(.reference) {
            let receiver: SemanticEvidence.ExtensionReceiver = symbol.kind == .struct || symbol.kind == .enum ? .value(spelling) : .other
            evidence.extensionReceivers[site, default: []].insert(receiver)
        }
        let isDefinition = !occurrence.roles.isDisjoint(with: [.definition, .declaration])
        if isDefinition, source.regeneratedSites.contains(site) {
            evidence.generatedDefinitions[site, default: [:]][spelling, default: []].insert(usr)
            if role == .protected { evidence.generatedModules[usr] = provider.module }
        }
        if symbol.kind == .macro, occurrence.roles.contains([.reference, .implicit]), source.regeneratedSites.contains(site) {
            evidence.nestedMacroReferences[site, default: []].insert(usr)
        } else if occurrence.roles.contains(.reference), symbol.kind != .macro {
            recordMacroReference(to: usr, at: site, source: source, evidence: &evidence)
        }
        recordDispatch(of: occurrence, at: site, usr: usr, source: source, evidence: &evidence)
        let writtenSite: SourceSite
        if symbol.kind == .macro, occurrence.roles.contains(.reference),
           let name = source.macroIdentifiers.qualifiedAttributeNames[site], source.canEdit(name, spelling: spelling) {
            writtenSite = name
        } else if source.canEdit(site, spelling: spelling) {
            writtenSite = site
        } else if symbol.kind == .enum, occurrence.roles.contains(.reference),
                  let base = source.explicitBases[site], evidence.bindings[base]?.contains(usr) == true {
            // In a qualified case pattern the index can repeat the enum identity
            // on the case name. Its actual written qualifier is already bound.
            return nil
        } else if occurrence.roles.contains(.reference),
                  [.instanceProperty, .staticProperty, .classProperty, .variable].contains(symbol.kind),
                  let projection = source.projectedReferences[site], projection.propertyName == spelling {
            writtenSite = projection.tokenSite
            evidence.projections.record(projection, property: usr)
        } else {
            if !occurrence.roles.contains(.implicit), !source.regeneratedSites.contains(site) {
                evidence.exclusions[usr] = "reference without editable spelling"
            }
            return nil
        }

        evidence.sites[usr, default: []].insert(writtenSite)
        evidence.bindings[writtenSite, default: []].insert(usr)
        if role == .external { evidence.exclusions[usr] = "consumer outside owned modules" }
        if role == .protected && isDefinition && !occurrence.roles.contains(.implicit), source.declarations[site] != nil {
            let kind: String
            switch symbol.subKind {
            case .swiftGenericTypeParam: kind = "genericParameter"
            case .swiftAssociatedtype: kind = "associatedType"
            default: kind = symbol.kind.description
            }
            let declaration = IndexedDeclaration(usr: usr, module: provider.module, spelling: spelling, definition: site,
                                                 kind: kind, local: symbol.properties.contains(.local))
            evidence.record(declaration)
        }
        return writtenSite
    }

    /// The initializer and its type often share the same call token. Track the
    /// initializer signature separately so only the type can rename that token.
    private func recordKeywordSignature(_ occurrence: borrowing IndexStoreOccurrence, at site: SourceSite,
                                   module: String, role: ModuleRole, source: SourceCatalog, evidence: inout SemanticEvidence) {
        let usr = occurrence.symbol.usr.string
        recordDispatch(of: occurrence, at: site, usr: usr, source: source, evidence: &evidence)
        if role == .external { evidence.exclusions[usr] = "consumer outside owned modules" }
        if occurrence.roles.contains(.reference) {
            if occurrence.roles.contains(.implicit) {
                recordMacroReference(to: usr, at: site, source: source, evidence: &evidence)
            } else {
                // A written Self(...) is a call, even though Self has no editable type name.
                evidence.sites[usr, default: []].insert(site)
            }
        }

        guard role == .protected, occurrence.roles.contains(.definition) else { return }
        if occurrence.roles.contains(.implicit) {
            occurrence.relations.forEach { relation in
                if relation.roles.contains(.childOf) && relation.symbol.kind == .class {
                    evidence.implicitWitnesses.insert(usr)
                }
                return .continue
            }
            return
        }
        guard source.calls.hasSignature(at: site) else { return }
        let isInitializer = occurrence.symbol.kind == .constructor
        let declaration = IndexedDeclaration(usr: usr, module: module, spelling: isInitializer ? "init" : "subscript",
                                             definition: site, kind: isInitializer ? "constructor" : "subscript", local: false)
        if let previous = evidence.keywordSignatures[usr], previous.definition != site {
            evidence.exclusions[usr] = "multiple signature definitions"
        }
        evidence.keywordSignatures[usr] = declaration
    }

    private func bindMacroImplementations(in source: SourceCatalog, evidence: inout SemanticEvidence) {
        guard !source.macroImplementations.isEmpty else { return }
        let types = evidence.declarations.values.filter { ["struct", "class", "enum"].contains($0.kind) }
        let declarations = Dictionary(grouping: types, by: MacroImplementation.init(declaration:))
        for (site, implementation) in source.macroImplementations {
            guard let candidates = declarations[implementation] else { continue }
            guard candidates.count == 1, let type = candidates.first else {
                for candidate in candidates { evidence.exclusions[candidate.usr] = "ambiguous macro implementation" }
                continue
            }
            evidence.sites[type.usr, default: []].insert(site)
            evidence.bindings[site] = [type.usr]
        }
    }

    /// Generated memberwise initializers can have indexed callees but no
    /// property reference on the label. Only the declaring type can supply it.
    private func bindMemberwiseArguments(in source: SourceCatalog, evidence: inout SemanticEvidence) {
        for (label, arguments) in source.calls.unboundArguments(using: evidence) {
            for (site, callee) in arguments {
                guard let targets = evidence.calls.targets(of: callee),
                      let property = evidence.memberwiseInitializers.property(named: label, initializedBy: targets),
                      evidence.declarations[property] != nil else { continue }
                evidence.bindings[site] = [property]
                evidence.sites[property, default: []].insert(site)
            }
        }
    }

    private func recordMacroReference(to usr: String, at site: SourceSite, source: SourceCatalog,
                                      evidence: inout SemanticEvidence) {
        guard source.regeneratedSites.contains(site) else { return }
        if source.freestandingMacros[site] != nil || source.annotatedDeclarations[site] != nil {
            evidence.implicitMacroReferences[site, default: []].insert(usr)
        } else {
            evidence.generatedReferences.insert(usr)
        }
    }

    /// Expansions can both forward user-written expressions and introduce names of
    /// their own. Only an independently bound token of the same identity in this
    /// invocation can carry that name change back into the expansion.
    private func preserveIntroducedMacroReferences(in source: SourceCatalog, evidence: inout SemanticEvidence) {
        for (anchor, references) in evidence.implicitMacroReferences {
            guard let invocation = source.freestandingMacros[anchor] ?? source.annotatedDeclarations[anchor] else { continue }
            for usr in references where evidence.exclusions[usr] == nil {
                if let function = evidence.declarations[usr], source.functionsKeepingBaseName.contains(function.definition) {
                    continue
                }
                let plugin = evidence.macroInputPlugins[usr] ??
                    evidence.macroOutputs.first(where: { $0.modulesByIdentity[usr] != nil })?.name.plugin
                if let plugin, source.macroIdentifiers.invokes(plugin, at: anchor, within: invocation, using: evidence) { continue }
                let supplied = (evidence.sites[usr] ?? []).contains { site in
                    site != anchor && site.file == anchor.file && invocation.contains(site)
                }
                if !supplied {
                    if source.freestandingMacros[anchor] != nil {
                        evidence.exclusions[usr] = "implicit reference introduced by freestanding macro"
                    } else {
                        evidence.generatedReferences.insert(usr)
                    }
                }
            }
        }
    }

    private func recordDispatch(of occurrence: borrowing IndexStoreOccurrence, at site: SourceSite, usr: String,
                                source: SourceCatalog, evidence: inout SemanticEvidence) {
        let properties = occurrence.symbol.properties
        // An NSObject subclass can have a Clang identity even when every name
        // reference is Swift. Its selectors have independent dispatch contracts.
        let implicitClass = occurrence.symbol.kind == .class && source.canRenameImplicitObjectiveCClasses
        let needsObjectiveCName = usr.hasPrefix("c:") && !implicitClass
        if properties.contains(.ibAnnotated) || properties.contains(.unittest) || needsObjectiveCName {
            evidence.exclusions[usr] = "Objective-C or runtime entry point"
        }
        // Inherited, compiler-synthesized type aliases have no written name of their
        // own. Their generic witnesses are linked through the conforming type.
        if occurrence.symbol.kind == .typealias && occurrence.roles.contains(.implicit) { return }
        // A concrete witness may use a distinct name when Swift can infer it
        // from a value witness. The value witness still has to match its protocol.
        let allowsInference = source.strictCandidates == nil && occurrence.roles.contains(.definition)
            && source.declarations[site] == .inferredAssociatedType
        occurrence.relations.forEach { relation in
            if relation.roles.contains(.overrideOf) {
                if allowsInference && relation.symbol.subKind == .swiftAssociatedtype { return .continue }
                let requirement = relation.symbol.usr.string
                if requirement != usr {
                    evidence.relationships[usr, default: []].insert(requirement)
                    evidence.relationships[requirement, default: []].insert(usr)
                }
            }
            return .continue
        }
    }

    private func excludeExternalConsumers(outside staged: Set<CompilationRecords.Provider>, evidence: inout SemanticEvidence) throws {
        let peers = evidence.generatedDefinitions.values.flatMap { $0.values.flatMap { $0 } }
        let candidates = Set(evidence.declarations.keys).union(evidence.keywordSignatures.keys).union(evidence.implicitWitnesses).union(peers)
        for provider in records.providers.subtracting(staged) {
            let record = try records.record(for: provider)
            record.symbols(cache: false).forEach { symbol in
                let usr = symbol.usr.string
                if candidates.contains(usr) { evidence.exclusions[usr] = "consumer outside staged sources" }
                return .continue
            }
        }
    }
}
