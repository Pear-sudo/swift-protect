import Foundation
import SwiftParser
import SwiftSyntax

/// Select once per physical source, even when several modules compile it.
/// The logging pass owns the text of each logger and event argument.
struct ProtectedStrings {
    private let selector: LiteralSelector
    private let directories: DirectoryProtection
    private(set) var audit = StringAudit()
    private(set) var sources: AuditSources?

    init(policy: StringPolicy?, directories: DirectoryProtection, sources: AuditSources? = nil) {
        let inventoryOnly = StringPolicy(sql: false, diagnostics: false, arguments: nil, diagnosticLabels: nil,
                                         diagnosticFunctions: nil, migrationFunctions: nil,
                                         onDemandDirectories: nil, markerImplementation: nil)
        selector = LiteralSelector(policy: policy ?? inventoryOnly)
        self.directories = directories
        self.sources = sources
    }

    mutating func collect(in stage: StagedRelease, catalog: SourceCatalog, evidence: SemanticEvidence,
                          edits: inout [String: LiteralEdits]) throws {
        let markers = try selector.policy.markers(in: catalog, using: evidence)
        let arguments = try ArgumentContracts.bind(using: evidence)
        for file in stage.swiftFiles {
            let indexedPath = file.canonical.path
            guard evidence.modulesByPath[indexedPath]?.isEmpty == false else { continue }
            let tree = Parser.parse(source: try String(contentsOf: file, encoding: .utf8))
            let path = stage.relativePath(file)
            guard !tree.hasError else { throw Failure("Cannot inspect string literals in \(path).") }

            var changes = edits[indexedPath, default: LiteralEdits()]
            try collect(in: tree, path: path, indexedPath: indexedPath, arguments: arguments,
                        contracts: evidence.contracts, markers: markers, changes: &changes)
            if !changes.replacements.isEmpty { edits[indexedPath] = changes }
        }
    }

    private mutating func collect(in tree: SourceFileSyntax, path: String, indexedPath: String,
                                  arguments: ArgumentContracts, contracts: SourceContracts, markers: [SourceSite: StringPolicy.Marker],
                                  changes: inout LiteralEdits) throws {
        let locations = SourceLocationConverter(fileName: path, tree: tree)
        let logOffsets = Set(changes.replacements.map(\.range.lowerBound))
        var storage = StringLiteralStorage(lifetime: directories.lifetime(for: path))
        var sqlTemplates = Set<SyntaxIdentifier>()

        var markedLiterals: [SyntaxIdentifier: StringPolicy.Marker] = [:]
        for token in tree.tokens(viewMode: .sourceAccurate) {
            if !markers.isEmpty, token.tokenKind == .pound,
               let macro = token.parent?.asProtocol((any FreestandingMacroExpansionSyntax).self) {
                let position = locations.location(for: macro.macroName.positionAfterSkippingLeadingTrivia)
                let name = SourceSite(file: indexedPath, line: position.line, column: position.column)
                guard let marker = markers[name] else { continue }
                guard macro.arguments.count == 1, let literal = macro.arguments.first?.expression.as(StringLiteralExprSyntax.self) else {
                    throw Failure("#\(marker.rawValue) requires one literal at \(path):\(position.line).")
                }
                markedLiterals[literal.id] = marker
                continue
            }
            guard let literal = token.parent?.as(StringLiteralExprSyntax.self), literal.openingQuote == token else { continue }
            let offset = literal.positionAfterSkippingLeadingTrivia
            let start = locations.location(for: offset)
            let site = SourceSite(file: path, line: start.line, column: start.column)
            let indexedSite = SourceSite(file: indexedPath, line: start.line, column: start.column)
            let template = LiteralTemplate(literal: literal)
            let parts = try template.parts()
            let selection = try logOffsets.contains(offset.utf8Offset) ? .protectedLogging :
                selector.select(literal, parts: parts, site: site, marker: markedLiterals[literal.id],
                                captured: contracts.preservesSource(at: indexedSite), sqlTemplates: sqlTemplates,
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
