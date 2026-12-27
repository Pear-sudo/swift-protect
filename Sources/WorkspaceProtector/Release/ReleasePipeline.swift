import CryptoKit
import Foundation

enum ReleasePipeline {
    static func run(_ project: ProjectInput, output: ReleaseDestination, audit: SemanticAudit) async throws {
        let namingSeed = SymmetricKey(size: .bits256)
        let build = try WorkspaceBuild.prepare(project, output: output)
        defer { withExtendedLifetime(build.cache) {} }
        let stage = build.stage
        print("Preparing release in \(stage.output.path)")
        print("Build cache: \(build.cache.directory.path)")
        print("Package cache: \((build.policy.packageCache ?? build.cache.packages).path)")
        let policy = build.policy
        try build.discovery.encoded().write(to: stage.output.appendingPathComponent("discovery.json"), options: .atomic)
        let catalog = try SourceCatalog(files: stage.swiftFiles, resourceNames: ResourceNames.read(in: stage.source),
                                        sourceTextMacros: policy.sourceTextMacros ?? [],
                                        macroGeneratedNames: policy.macroGeneratedNames ?? [:],
                                        literalNames: policy.literalNames ?? .conservative,
                                        binaryCheck: policy.binaryCheck ?? .originalSpellings)

        let index = try await build.buildIndex(for: catalog)
        let copy = try stage.copyForRewriting(to: build.cache.protected)
        let rewrite = try rewriteStagedSources(build, into: copy, catalog: catalog, index: index, namingSeed: namingSeed)

        try build.removeExcludedSources(from: copy)
        let products = try build.buildProtectedProducts(from: copy, signing: project.verificationSigning)
        try verifyProducts(products, build: build, rewrite: rewrite, semanticAudit: audit)
        try products.saveStandaloneBuilds(for: build.plan)
        try FileManager.default.moveItem(at: copy.source, to: stage.output.appendingPathComponent("source"))
        try issueReceipt(build, plan: rewrite.names)
        let final = try output.publish(stage.output)
        print("Verified \(build.plan.products.count) products. Release: \(final.path)")
        for archive in build.plan.archives {
            print("Archive: \(final.appendingPathComponent(archive.filename).path)")
            print("App: \(final.appendingPathComponent(archive.applicationPath).path)")
        }
        print("Open \(final.appendingPathComponent("source").appendingPathComponent(policy.workspace).path)")
    }

    private struct Rewrite {
        let names: RenamePlan
        let strings: StringAudit?
        let sources: AuditSources?
        let diagnostics: DiagnosticMapping?
    }

    private static func rewriteStagedSources(_ build: WorkspaceBuild, into copy: StagedRelease, catalog: SourceCatalog,
                                             index: CompilerIndex, namingSeed: SymmetricKey) throws -> Rewrite {
        let policy = build.policy
        let stage = build.stage
        let evidence = try index.collect(files: stage.swiftFiles, ownedModules: Set(build.plan.modules),
                                         nonProductSources: build.nonProductSources(), source: catalog)
        let directories = try DirectoryProtection.resolve(in: build, catalog: catalog, using: evidence)
        let (plan, sources) = try planRenames(build, catalog: catalog, evidence: evidence, seed: namingSeed)
        let ids = DiagnosticIDs(seed: namingSeed)
        let loggingPolicy = try evidence.contracts.loggingPolicy(configured: policy.protectedLogging)
        var logging = ProtectedLogging(ids: ids, policy: loggingPolicy)
        try logging.collect(in: stage, identifiers: catalog.macroIdentifiers, evidence: evidence)
        try writeJSON(logging.report, to: stage.output.appendingPathComponent("logging.json"))
        let pending = logging.report.unprotected.count
        if pending > 0 { print("Unchanged logging arguments (\(pending)). See logging.json.") }
        var edits = evidence.contracts.markerEdits
        for (path, changes) in logging.edits {
            edits[path, default: LiteralEdits()].replacements += changes.replacements
        }
        let strings = try protectStrings(build, directories: directories, catalog: catalog, evidence: evidence,
                                         sources: sources, edits: &edits)
        var inventory = strings?.sources
        if policy.protectedStrings != nil, inventory != nil {
            try inventory?.recordBaseline(in: Distribution(plan: build.plan, products: build.indexProducts))
        }

        let files = try SourceFilePlan.plan(for: build.discovery, in: copy, removing: directories.configurationFiles,
                                            ids: policy.concealSourceFilenames == true ? ids : nil)
        var diagnostics = logging.mapping
        diagnostics.sourceFiles = files.originalsByAlias
        try ReleaseMapping.write(plan, diagnostics: diagnostics, auditSources: inventory,
                                 to: stage.output.appendingPathComponent(ReleaseMapping.filename))
        try catalog.apply(plan, literalEdits: edits, from: stage, to: copy)
        try files.apply()
        let rewrite = Rewrite(names: plan, strings: policy.protectedStrings == nil ? nil : strings?.audit,
                              sources: inventory, diagnostics: diagnostics)
        return rewrite
    }

    private static func planRenames(_ build: WorkspaceBuild, catalog: SourceCatalog,
                                    evidence: SemanticEvidence, seed: SymmetricKey) throws -> (RenamePlan, AuditSources?) {
        let policy = build.policy
        let stage = build.stage
        let planner = RenamePlanner(source: catalog, evidence: evidence, preserve: policy.preserve)
        let plan = try planner.plan(seed: seed)
        print("Planned \(plan.entries.count) renames at \(plan.editedSites.count) source tokens.")
        try writeJSON(plan.exclusions, to: stage.output.appendingPathComponent("exclusions.json"))
        try writeJSON(plan.coverage, to: stage.output.appendingPathComponent("coverage.json"))
        let retainedNames = try RetainedNameReport.collect(in: stage.source, source: catalog, evidence: evidence, plan: plan)
        try writeJSON(retainedNames, to: stage.output.appendingPathComponent("retained-names.json"))
        guard !plan.entries.isEmpty else { throw Failure("No eligible symbols. See exclusions.json.") }
        var sources = policy.semanticAudit.map { _ in AuditSources() }
        sources?.recordProducts(build.plan)
        sources?.recordNames(plan, retained: retainedNames, evidence: evidence, stage: stage)
        return (plan, sources)
    }

    private static func protectStrings(_ build: WorkspaceBuild, directories: DirectoryProtection, catalog: SourceCatalog,
                                       evidence: SemanticEvidence, sources: AuditSources?,
                                       edits: inout [String: LiteralEdits]) throws -> ProtectedStrings? {
        let policy = build.policy
        guard policy.protectedStrings != nil || sources != nil else { return nil }
        var strings = ProtectedStrings(policy: policy.protectedStrings, directories: directories, sources: sources)
        try strings.collect(in: build.stage, catalog: catalog, evidence: evidence, edits: &edits)
        guard policy.protectedStrings != nil else { return strings }
        let audit = strings.audit
        try writeJSON(audit, to: build.stage.output.appendingPathComponent("strings.json"))
        print("Protected \(audit.protected) of \(audit.discovered) string literals.")
        return strings
    }

    private static func verifyProducts(_ products: BuildProducts, build: WorkspaceBuild, rewrite: Rewrite,
                                       semanticAudit: SemanticAudit?) throws {
        let mapping = build.stage.output.appendingPathComponent(ReleaseMapping.filename)
        let strings = try inspectStrings(build, rewrite: rewrite, products: products, mapping: mapping)
        let semanticReport = try semanticAudit?.inspect(Distribution(plan: build.plan, products: products), mapping: mapping)
        if let semanticReport {
            try writeJSON(semanticReport, to: build.stage.output.appendingPathComponent("semantic-audit.json"))
            print(semanticReport.description)
        }
        if strings?.products.contains(where: { !$0.remainingProtectedText.isEmpty }) == true {
            throw Failure("Protected string text found in rebuilt products. See strings.json.")
        }
        if rewrite.diagnostics?.events.isEmpty == false || build.policy.concealSourceFilenames == true {
            try verifyDiagnostics(build, products: products)
        }
        try verifyIdentities(build, plan: rewrite.names, products: products)
        try semanticReport?.requirePass()
    }

    private static func inspectStrings(_ build: WorkspaceBuild, rewrite: Rewrite, products: BuildProducts,
                                       mapping: URL) throws -> StringAudit? {
        guard var audit = rewrite.strings else { return nil }
        try audit.inspect(build.plan, in: products)
        try writeJSON(audit, to: build.stage.output.appendingPathComponent("strings.json"))
        if var sources = rewrite.sources, audit.products.contains(where: { !$0.dependencyMatches.isEmpty }) {
            try sources.recordDependencies(audit.products, products: products)
            try ReleaseMapping.write(rewrite.names, diagnostics: rewrite.diagnostics, auditSources: sources, to: mapping)
        }
        return audit
    }

    private static func verifyIdentities(_ build: WorkspaceBuild, plan: RenamePlan, products: BuildProducts) throws {
        let output = build.stage.output
        let report = output.appendingPathComponent("inspection.json")
        if build.policy.binaryCheck == .linkedIdentities {
            let baseline = build.indexProducts
            let inspections = try build.plan.products.map {
                try LinkedIdentityInspection.inspect(product: $0, baseline: baseline, transformed: products, entries: plan.entries)
            }
            try writeJSON(inspections, to: report)
            guard inspections.allSatisfy({ $0.survivingIdentities.isEmpty }) else {
                throw Failure("Renamed identities still present in linked products. See inspection.json.")
            }
        } else {
            let verifier = BinaryVerifier(products: products)
            let originals = Set(plan.entries.map(\.original))
            let inspections = try build.plan.products.map { try verifier.inspect($0, names: originals) }
            try writeJSON(inspections, to: report)
            guard inspections.allSatisfy(\.passed) else { throw Failure("Original spellings found in linked products. See inspection.json.") }
        }
    }

    private static func issueReceipt(_ build: WorkspaceBuild, plan: RenamePlan) throws {
        let output = build.stage.output
        let counts = Dictionary(grouping: plan.entries, by: \.module).mapValues(\.count)
        let receipt = Receipt(renamedSymbols: plan.entries.count, renamedArgumentLabels: plan.argumentLabels.count,
                              renamedTupleLabels: plan.tupleLabels.count, editedTokens: plan.editedSites.count,
                              renamedByModule: counts, buildSchemes: build.plan.builds.flatMap(\.schemes),
                              products: build.plan.products, archives: build.plan.archives.map(\.filename),
                              applications: build.plan.archives.map(\.applicationPath))
        try writeJSON(receipt, to: output.appendingPathComponent("verified.json"))
    }

    private static func verifyDiagnostics(_ build: WorkspaceBuild, products: BuildProducts) throws {
        let output = build.stage.output
        let mapping = try DiagnosticMapping.read(from: output.appendingPathComponent(ReleaseMapping.filename))
        let modules = Set(build.plan.modules)
        let results = try build.plan.products.map {
            try DiagnosticInspection.inspect(product: products.locate($0), mapping: mapping, modules: modules)
        }
        try writeJSON(results, to: output.appendingPathComponent("diagnostics.json"))
        guard results.allSatisfy(\.passed) else {
            throw Failure("Original filename or logging text found in protected products. See diagnostics.json.")
        }
        print("Checked \(mapping.sourceFiles.count) source aliases and \(mapping.events.count) log events.")
    }

    private struct Receipt: Encodable {
        let renamedSymbols: Int
        let renamedArgumentLabels: Int
        let renamedTupleLabels: Int
        let editedTokens: Int
        let renamedByModule: [String: Int]
        let buildSchemes: [String]
        let products: [String]
        let archives: [String]
        let applications: [String]
    }

    private static func writeJSON(_ value: some Encodable, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}
