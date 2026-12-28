import CryptoKit
import Foundation

struct RenameEntry: Codable {
    let usr: String
    let module: String
    let original: String
    let replacement: String
    let sites: Int
}

struct ModuleCoverage: Encodable {
    var indexedFiles = 0
    var editedFiles = 0
    var editedSharedFiles = 0
    var renamed = 0
    var preserved: [String: Int] = [:]
    var renamedByKind: [String: Int] = [:]
    var regeneratedPeers = 0
    var renamedArgumentLabels = 0
    var renamedTupleLabels = 0
}

struct RenamedFunctionLabel: Encodable {
    let functionUSR: String
    let original: String
    let replacement: String
}

struct NameRetention {
    let reason: String
    let references: Set<SourceSite>

    init(_ reason: String, references: Set<SourceSite> = []) {
        self.reason = reason
        self.references = references
    }
}

struct RenamePlan {
    private(set) var entries: [RenameEntry] = []
    private(set) var edits: [SourceSite: String] = [:]
    private(set) var exclusions: [String: Int] = [:]
    private(set) var coverage: [String: ModuleCoverage] = [:]
    private(set) var retained: [String: NameRetention] = [:]
    private(set) var argumentLabels: [RenamedFunctionLabel] = []
    private(set) var tupleLabels: [RenamedFunctionLabel] = []
    private(set) var labelNames: [SourceSite: String] = [:]
    private(set) var expandedBindings: [SourceSite: SourceSite] = [:]

    var editedSites: Set<SourceSite> {
        let sites = Set(edits.keys).union(expandedBindings.keys)
        return sites
    }

    fileprivate mutating func renameLabel(_ label: SourceCalls.Label, of function: IndexedDeclaration,
                                          to replacement: String, arguments: Set<SourceSite>) throws {
        try editLabel(at: label.definition, uses: arguments, to: replacement)
        argumentLabels.append(RenamedFunctionLabel(functionUSR: function.usr, original: label.name, replacement: replacement))
        coverage[function.module, default: ModuleCoverage()].renamedArgumentLabels += 1
    }

    fileprivate mutating func renameTupleLabel(_ label: TupleResultLabels.Label, of function: IndexedDeclaration, to replacement: String) throws {
        try editLabel(at: label.definition, uses: label.returns, to: replacement)
        tupleLabels.append(RenamedFunctionLabel(functionUSR: function.usr, original: label.name, replacement: replacement))
        coverage[function.module, default: ModuleCoverage()].renamedTupleLabels += 1
    }

    private mutating func editLabel(at definition: SourceSite, uses: Set<SourceSite>, to replacement: String) throws {
        if let existing = labelNames[definition], existing != replacement {
            throw Failure("Incompatible signatures at \(definition)")
        }
        labelNames[definition] = replacement
        if edits[definition] == nil { edits[definition] = replacement }
        for site in uses {
            if let existing = edits[site], existing != replacement { throw Failure("Incompatible label at \(site)") }
            edits[site] = replacement
        }
    }

    fileprivate mutating func preserve(_ family: [IndexedDeclaration], because retention: NameRetention) {
        for declaration in family {
            retained[declaration.usr] = retention
            exclusions[retention.reason, default: 0] += 1
            coverage[declaration.module, default: ModuleCoverage()].preserved[retention.reason, default: 0] += 1
        }
    }

    fileprivate mutating func rename(_ declaration: IndexedDeclaration, to replacement: String, evidence: SemanticEvidence) throws {
        let sites = evidence.sites[declaration.usr] ?? []
        let readCount = evidence.shorthandReadCounts[declaration.usr, default: 0]
        let entry = RenameEntry(usr: declaration.usr, module: declaration.module, original: declaration.spelling,
                                replacement: replacement, sites: sites.count + readCount)
        try record(entry, at: sites, prefixes: evidence.projections.prefixesByProperty[declaration.usr] ?? [:])
        coverage[declaration.module, default: ModuleCoverage()].renamed += 1
        coverage[declaration.module, default: ModuleCoverage()].renamedByKind[declaration.kind, default: 0] += 1
    }

    fileprivate mutating func renameGeneratedPeer(_ entry: RenameEntry, sites: Set<SourceSite>) throws {
        try record(entry, at: sites)
        coverage[entry.module, default: ModuleCoverage()].regeneratedPeers += 1
    }

    private mutating func record(_ entry: RenameEntry, at sites: Set<SourceSite>, prefixes: [SourceSite: String] = [:]) throws {
        for site in sites {
            let replacement = (prefixes[site] ?? "") + entry.replacement
            if let existing = edits.updateValue(replacement, forKey: site), existing != replacement {
                throw Failure("Incompatible replacements at \(site)")
            }
        }
        entries.append(entry)
    }

    fileprivate mutating func resolveBindingEditsAndCoverage(using evidence: SemanticEvidence) {
        expandedBindings = evidence.shorthandInitializers.filter { edits[$0.key] != edits[$0.value] }
        let editedFiles = Set(editedSites.map(\.file))
        for (path, modules) in evidence.modulesByPath {
            for module in modules {
                coverage[module, default: ModuleCoverage()].indexedFiles += 1
                guard editedFiles.contains(path) else { continue }
                coverage[module, default: ModuleCoverage()].editedFiles += 1
                if modules.count > 1 { coverage[module, default: ModuleCoverage()].editedSharedFiles += 1 }
            }
        }
    }
}

/// A witness, its requirement and both meanings of a shared source token must agree on one name.
private struct LinkedSymbols {
    private var parents: [String: String] = [:]

    mutating func representative(of symbol: String) -> String {
        guard let parent = parents[symbol], parent != symbol else { return symbol }
        let representative = representative(of: parent)
        parents[symbol] = representative
        return representative
    }

    mutating func link(_ first: String, _ second: String) {
        let left = representative(of: first)
        let right = representative(of: second)
        if left != right { parents[right] = left }
    }
}

struct RenamePlanner {
    let source: SourceCatalog
    let evidence: SemanticEvidence
    let preserve: Set<String>

    private struct GeneratedPeer {
        let affix: PeerAffix
        var modulesByIdentity: [String: String] = [:]
    }

    func plan(seed: SymmetricKey) throws -> RenamePlan {
        let unresolved = UnresolvedUses.collect(in: source, using: evidence)
        var reserved = Set(source.spellings.keys)
        var plan = RenamePlan()
        for family in linkedDeclarations(evidence.declarations.values, for: .baseName) {
            let peers = generatedPeers(of: family)
            if let reason = exclusion(for: family, unresolved: unresolved) ?? peerExclusion(peers, unresolved: unresolved) {
                plan.preserve(family, because: reason)
                continue
            }

            let name = Self.allocateName(usr: family[0].usr, seed: seed, reserved: &reserved, affixes: peers.values.map(\.affix))
            for member in family { try plan.rename(member, to: name, evidence: evidence) }
            try renamePeers(peers, derivedFrom: name, in: &plan)
        }
        try renameMacroOutputs(in: &plan, unresolved: unresolved, seed: seed, reserved: &reserved)
        if source.strictCandidates == nil { try renameFunctionLabels(in: &plan, seed: seed, reserved: &reserved) }
        plan.resolveBindingEditsAndCoverage(using: evidence)
        return plan
    }

    private func renameMacroOutputs(in plan: inout RenamePlan, unresolved: UnresolvedUses,
                                    seed: SymmetricKey, reserved: inout Set<String>) throws {
        for output in evidence.macroOutputs {
            let spelling = output.name.spelling
            let identity = "macro-output:\(output.name.plugin):\(spelling)"
            let unbound = unresolved.references(to: spelling).subtracting(output.sharedSites)
            guard unbound.isEmpty, !preserve.contains(spelling), !source.runtimeNames.contains(spelling) else {
                throw Failure("Cannot consistently rename generated identifier \(identity).")
            }

            let replacement = Self.allocateName(usr: identity, seed: seed, reserved: &reserved, affixes: [])
            let identities = Set(output.modulesByIdentity.keys)
            for (usr, module) in output.modulesByIdentity.sorted(by: { $0.key < $1.key }) {
                let sites = output.sharedSites.union(evidence.sites[usr, default: []])
                guard evidence.exclusions[usr] == nil, evidence.relationships[usr, default: []].isSubset(of: identities),
                      sites.allSatisfy({ evidence.bindings[$0, default: []].isSubset(of: identities) }) else {
                    throw Failure("Conflicting reference to \(identity) in \(module).")
                }
                let entry = RenameEntry(usr: usr, module: module, original: spelling, replacement: replacement, sites: sites.count)
                try plan.renameGeneratedPeer(entry, sites: sites)
            }
        }
    }

    private func renameFunctionLabels(in plan: inout RenamePlan, seed: SymmetricKey, reserved: inout Set<String>) throws {
        let renamedDeclarations = plan.entries.compactMap { evidence.declarations[$0.usr] }
        let renamedSites = Set(renamedDeclarations.map(\.definition))
        let fixedLabels = Set(evidence.tupleLabels.filter { !renamedSites.contains($0.key) }.values.flatMap { $0.map(\.name) })
        var tupleNames: [String: String] = [:]
        for function in renamedDeclarations {
            let fields = evidence.tupleLabels[function.definition, default: []].sorted { $0.name < $1.name }
            for label in fields where !fixedLabels.contains(label.name) {
                guard !label.returns.contains(where: evidence.contracts.preservesSource) else { continue }
                let identity = "\(function.usr)#tuple-result:\(label.name)"
                let name = tupleNames[label.name] ?? Self.allocateName(usr: identity, seed: seed, reserved: &reserved, affixes: [])
                tupleNames[label.name] = name
                try plan.renameTupleLabel(label, of: function, to: name)
            }
        }

        let baseNameOnly = evidence.declarations.values.filter { source.functionsKeepingBaseName.contains($0.definition) }
        let functions = (renamedDeclarations + baseNameOnly).filter { source.calls.hasSignature(at: $0.definition) }
        let families = linkedDeclarations(functions, for: .signature) + keywordSignatureFamilies()
        let ordered = families.map { $0.sorted { $0.usr < $1.usr } }.sorted { $0[0].usr < $1[0].usr }
        for family in ordered {
            for arguments in source.calls.editableArguments(of: family, evidence: evidence) {
                try renameArguments(arguments, in: &plan, seed: seed, reserved: &reserved)
            }
        }
    }

    private func keywordSignatureFamilies() -> [[IndexedDeclaration]] {
        var links = LinkedSymbols()
        let shared = Dictionary(grouping: evidence.keywordSignatures.values, by: \.definition)
        for group in shared.values {
            guard let first = group.first else { continue }
            for initializer in group { links.link(first.usr, initializer.usr) }
        }
        for usr in Set(evidence.keywordSignatures.keys).union(evidence.implicitWitnesses) {
            for related in evidence.relationships[usr] ?? [] { links.link(usr, related) }
        }
        let families = Dictionary(grouping: evidence.keywordSignatures.values) { links.representative(of: $0.usr) }
        return Array(families.values)
    }

    private func renameArguments(_ arguments: [SourceCalls.Argument], in plan: inout RenamePlan,
                                 seed: SymmetricKey, reserved: inout Set<String>) throws {
        guard let first = arguments.first else { return }
        for argument in arguments {
            let label = argument.label
            guard !evidence.generatedArgumentLabels.contains(label.definition),
                  source.canEdit(label.definition, spelling: label.name),
                  argument.uses.allSatisfy({ site in
                      guard source.canEdit(site, spelling: label.name), !evidence.contracts.preservesSource(at: site) else { return false }
                      if evidence.bindings[site] == nil { return true }
                      guard let fieldName = plan.edits[site] else { return false }
                      return fieldName == plan.edits[label.definition]
                  }) else { return }
            if label.sharesParameterName && plan.edits[label.definition] == nil { return }
            if !label.sharesParameterName && evidence.bindings[label.definition] != nil { return }
        }
        let identity = "\(first.signature.usr)#argument:\(first.label.name)"
        let replacement = plan.edits[first.label.definition]
            ?? Self.allocateName(usr: identity, seed: seed, reserved: &reserved, affixes: [])
        for argument in arguments {
            try plan.renameLabel(argument.label, of: argument.signature, to: replacement, arguments: argument.uses)
        }
    }

    private func renamePeers(_ peers: [String: GeneratedPeer], derivedFrom name: String, in plan: inout RenamePlan) throws {
        for (original, peer) in peers.sorted(by: { $0.key < $1.key }) {
            let replacement = peer.affix.applying(to: name)
            for (usr, module) in peer.modulesByIdentity.sorted(by: { $0.key < $1.key }) {
                let sites = evidence.sites[usr] ?? []
                let entry = RenameEntry(usr: usr, module: module, original: original, replacement: replacement, sites: sites.count)
                try plan.renameGeneratedPeer(entry, sites: sites)
            }
        }
    }

    private func generatedPeers(of family: [IndexedDeclaration]) -> [String: GeneratedPeer] {
        var peers: [String: GeneratedPeer] = [:]
        for member in family {
            if source.strictCandidates == nil, source.possibleGeneratedStorage.contains(member.definition) {
                for prefix in ["_", "$"] {
                    let spelling = prefix + member.spelling
                    guard source.spellings[spelling] != nil else { continue }
                    let identities = evidence.projections.identities(for: spelling, of: member)
                    guard !identities.isEmpty else { continue }
                    var peer = peers[spelling] ?? GeneratedPeer(affix: .prefix(prefix))
                    for usr in identities { peer.modulesByIdentity[usr] = member.module }
                    peers[spelling] = peer
                }
            }
            for (anchor, affix) in source.macroPeers.peers(of: member.definition) {
                let spelling = affix.applying(to: member.spelling)
                let identities = evidence.generatedDefinitions[anchor]?[spelling] ?? []
                if identities.isEmpty && source.spellings[spelling] == nil { continue }
                var peer = peers[spelling] ?? GeneratedPeer(affix: affix)
                for usr in identities { peer.modulesByIdentity[usr] = member.module }
                peers[spelling] = peer
            }
        }
        return peers
    }

    private func peerExclusion(_ peers: [String: GeneratedPeer], unresolved: UnresolvedUses) -> NameRetention? {
        for (spelling, peer) in peers.sorted(by: { $0.key < $1.key }) {
            let identities = Set(peer.modulesByIdentity.keys)
            let references = unresolved.references(to: spelling)
            if identities.isEmpty || !references.isEmpty { return NameRetention("unresolved macro peer", references: references) }
            if source.runtimeNames.contains(spelling) || preserve.contains(spelling) { return NameRetention("preserved macro peer") }
            for usr in identities {
                if evidence.exclusions[usr] != nil { return NameRetention("fixed macro peer reference") }
                for site in evidence.sites[usr] ?? [] where !(evidence.bindings[site] ?? []).isSubset(of: identities) {
                    return NameRetention("ambiguous macro peer reference")
                }
            }
        }
        return nil
    }

    private enum NameRole { case baseName, signature }

    private func linkedDeclarations(_ declarations: some Sequence<IndexedDeclaration>, for role: NameRole) -> [[IndexedDeclaration]] {
        var links = LinkedSymbols()
        for (site, identities) in evidence.bindings where identities.count > 1 {
            // A plug-in can spell a method and a macro alike without sharing
            // their argument labels. Only actual call sites link signatures.
            if role == .signature && evidence.macroInputTokens.contains(site) { continue }
            if let first = identities.first {
                for other in identities where other != first { links.link(first, other) }
            }
        }
        for (witness, requirements) in evidence.relationships {
            for requirement in requirements { links.link(witness, requirement) }
        }
        let groups = Dictionary(grouping: declarations) { links.representative(of: $0.usr) }
        let sorted = groups.values.map { $0.sorted { $0.usr < $1.usr } }.sorted { $0[0].usr < $1[0].usr }
        return sorted
    }

    private func exclusion(for family: [IndexedDeclaration], unresolved: UnresolvedUses) -> NameRetention? {
        let identities = Set(family.map(\.usr))
        for member in family {
            if let reason = exclusion(for: member, unresolved: unresolved) { return reason }
            if !(evidence.relationships[member.usr] ?? []).isSubset(of: identities) { return NameRetention("external protocol or override") }
            for site in evidence.sites[member.usr] ?? [] {
                if !(evidence.bindings[site] ?? []).isSubset(of: identities) { return NameRetention("shared token with fixed declaration") }
            }
        }
        if Set(family.map(\.spelling)).count > 1 { return NameRetention("different spellings in linked declarations") }
        return nil
    }

    private func exclusion(for member: IndexedDeclaration, unresolved: UnresolvedUses) -> NameRetention? {
        let name = member.spelling
        let localBinding = member.local || member.kind == "parameter"
        if let strictCandidates = source.strictCandidates {
            guard strictCandidates.contains(member.definition) else { return NameRetention("outside strict spelling policy") }
            if (evidence.modulesByPath[member.definition.file] ?? []).count > 1 { return NameRetention("shared definition in strict spelling mode") }
        }
        switch source.declarations[member.definition] {
        case .preserved(let reason): return NameRetention(reason)
        case .implicitStringRawValue where source.strictCandidates != nil:
            return NameRetention("implicit raw string value")
        case .storedMemberwiseParameter where evidence.memberwiseInitializers.suppliesRequiredLabel(member)
                && !evidence.linkedInitializerFields.contains(member.usr):
            return NameRetention("protocol initializer label")
        case .storedMemberwiseParameter where source.strictCandidates != nil && source.calls.hasLabel(name):
            return NameRetention("memberwise initializer label")
        // Swift indexes a synthesized initializer's written labels as references to its stored properties.
        case .storedMemberwiseParameter:
            let arguments = unresolved.argumentLabels(for: member)
            if !arguments.isEmpty { return NameRetention("unresolved memberwise initializer label", references: arguments) }
        default: break
        }
        if let reason = evidence.exclusions[member.usr] { return NameRetention(reason) }
        if ["staticProperty", "classProperty"].contains(member.kind), hasReferencedGeneratedCopy(of: member) {
            return NameRetention("referenced macro-generated member")
        }
        if member.kind == "macro" && preserve.contains("#" + name) { return NameRetention("macro reads its invocation name") }
        if preserve.contains(name) || isLanguageHook(member) { return NameRetention("preserved name") }
        if !localBinding && source.runtimeNames.contains(name) { return NameRetention("resource, macro or literal name") }
        if evidence.sites[member.usr]?.contains(where: evidence.contracts.preservesSource) == true { return NameRetention("macro returns source text") }
        let references = unresolved.references(to: member)
        if !references.isEmpty { return NameRetention("unresolved source reference", references: references) }
        if member.kind.contains("Property"), source.strictCandidates != nil || source.possibleGeneratedStorage.contains(member.definition) {
            for spelling in ["$" + name, "_" + name] where source.spellings[spelling] != nil {
                if source.strictCandidates != nil { return NameRetention("property wrapper projection") }
                if evidence.projections.identities(for: spelling, of: member).isEmpty {
                    let uses = (source.possibleReferences[spelling] ?? []).filter { site in
                        guard let bindings = evidence.bindings[site] else { return true }
                        return !bindings.allSatisfy { usr in
                            evidence.declarations[usr] != nil || evidence.projections.accountsFor(usr, at: site, candidate: member)
                        }
                    }
                    if !uses.isEmpty { return NameRetention("unresolved property wrapper projection", references: uses) }
                }
            }
        }
        return nil
    }

    /// A peer macro can copy a static member into another type. An authored use
    /// of that copy needs its own binding before the original can change spelling.
    private func hasReferencedGeneratedCopy(of member: IndexedDeclaration) -> Bool {
        for attribute in source.memberLookup.enclosingTypeAttributes(at: member.definition) {
            let copies = evidence.generatedDefinitions[attribute]?[member.spelling] ?? []
            for usr in copies where usr != member.usr {
                if evidence.sites[usr]?.isEmpty == false || evidence.exclusions[usr] != nil || evidence.generatedReferences.contains(usr) {
                    return true
                }
            }
        }
        return false
    }

    private static let languageHooks: Set<String> = [
        "main", "callAsFunction", "dynamicallyCall", "subscript", "init", "deinit", "CodingKeys",
        "rawValue", "allCases", "some", "none", "wrappedValue", "projectedValue",
        "get", "set", "willSet", "didSet", "newValue", "oldValue",
        "buildBlock", "buildPartialBlock", "buildEither", "buildOptional", "buildIf", "buildExpression",
        "buildArray", "buildLimitedAvailability", "buildFinalResult",
    ]

    private func isLanguageHook(_ declaration: IndexedDeclaration) -> Bool {
        guard Self.languageHooks.contains(declaration.spelling) else { return false }
        if source.strictCandidates != nil { return true }
        // Accessor syntax and the standard Optional cases have their own compiler identities.
        // User-declared homonyms and explicit function parameters do not implement those hooks.
        if declaration.kind == "parameter" { return false }
        let ordinaryNames: Set<String> = ["get", "set", "willSet", "didSet", "newValue", "oldValue", "some", "none"]
        return !ordinaryNames.contains(declaration.spelling)
    }

    private static func allocateName(usr: String, seed: SymmetricKey, reserved: inout Set<String>, affixes: [PeerAffix]) -> String {
        for counter in 0...Int.max {
            let message = Data("swift-protect-v1|\(counter)|\(usr)".utf8)
            let digest = HMAC<SHA256>.authenticationCode(for: message, using: seed)
            let name = "p" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
            let spellings = [name] + affixes.map { $0.applying(to: name) }
            if reserved.isDisjoint(with: spellings) {
                reserved.formUnion(spellings)
                return name
            }
        }
        preconditionFailure("Exhausted identifier space")
    }
}
