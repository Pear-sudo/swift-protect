import Foundation
import SwiftParser
import SwiftSyntax

/// Select once per physical source, even when several modules compile it.
/// The logging pass owns the text of each logger and event argument.
struct ProtectedStrings {
    private let selector: LiteralSelector
    private(set) var audit = StringAudit()
    private(set) var sources: AuditSources?

    init(policy: StringPolicy?, sourceTextMacros: Set<String>, sources: AuditSources? = nil) {
        let inventoryOnly = StringPolicy(sql: false, diagnostics: false, arguments: nil, diagnosticLabels: nil,
                                         diagnosticFunctions: nil, migrationFunctions: nil,
                                         onDemandDirectories: nil, markerImplementation: nil)
        selector = LiteralSelector(policy: policy ?? inventoryOnly, sourceTextMacros: sourceTextMacros)
        self.sources = sources
    }

    mutating func collect(in stage: StagedRelease, catalog: SourceCatalog, evidence: SemanticEvidence, contracts: SourceContracts,
                          edits: inout [String: LiteralEdits]) throws {
        try selector.policy.validateMarkers(in: catalog.macroIdentifiers, evidence: evidence)
        let arguments = try ArgumentContracts.bind(contracts, to: evidence.calls)
        for file in stage.swiftFiles {
            let indexedPath = file.canonical.path
            guard evidence.modulesByPath[indexedPath]?.isEmpty == false else { continue }
            let tree = Parser.parse(source: try String(contentsOf: file, encoding: .utf8))
            let path = stage.relativePath(file)
            guard !tree.hasError else { throw Failure("Cannot inspect string literals in \(path).") }

            var changes = edits[indexedPath, default: LiteralEdits()]
            try collect(in: tree, path: path, indexedPath: indexedPath, arguments: arguments, changes: &changes)
            if !changes.replacements.isEmpty { edits[indexedPath] = changes }
        }
    }

    private mutating func collect(in tree: SourceFileSyntax, path: String, indexedPath: String,
                                  arguments: ArgumentContracts, changes: inout LiteralEdits) throws {
        let locations = SourceLocationConverter(fileName: path, tree: tree)
        let logOffsets = Set(changes.replacements.map(\.range.lowerBound))
        var storage = StringLiteralStorage(lifetime: selector.policy.lifetime(for: path))
        var sqlTemplates = Set<SyntaxIdentifier>()

        for token in tree.tokens(viewMode: .sourceAccurate) {
            if token.tokenKind == .pound, let macro = token.parent?.as(MacroExpansionExprSyntax.self),
               selector.policy.marker(macro) != nil {
                guard macro.arguments.count == 1, macro.arguments.first?.expression.is(StringLiteralExprSyntax.self) == true else {
                    let line = locations.location(for: token.positionAfterSkippingLeadingTrivia).line
                    throw Failure("#\(macro.macroName.text) requires one literal at \(path):\(line).")
                }
            }
            guard let literal = token.parent?.as(StringLiteralExprSyntax.self), literal.openingQuote == token else { continue }
            let offset = literal.positionAfterSkippingLeadingTrivia
            let start = locations.location(for: offset)
            let site = SourceSite(file: path, line: start.line, column: start.column)
            let template = LiteralTemplate(literal: literal)
            let parts = try template.parts()
            let selection = try logOffsets.contains(offset.utf8Offset) ? .protectedLogging :
                selector.select(literal, parts: parts, site: site, sqlTemplates: sqlTemplates,
                                contract: arguments.selection(for: literal, file: indexedPath, locations: locations))
            audit.record(selection, at: site, parts: parts, lifetime: storage.lifetime)
            sources?.recordLiteral(literal, at: site, parts: parts, selection: selection)

            guard selection.isProtected else { continue }
            if selection == .sqlStatement || selection == .sqlFragment { sqlTemplates.insert(literal.id) }
            let expressions = try parts.map { try storage.reference(to: $0) }
            changes.replacements += template.edits(referencing: expressions)
        }
        changes.declarations = storage.declarations()
    }
}
