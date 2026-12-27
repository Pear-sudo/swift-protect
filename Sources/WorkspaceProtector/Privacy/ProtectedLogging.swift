import Foundation
import SwiftParser
import SwiftSyntax

/// Owns the release side of the version 1 macro contract. The plug-in receives
/// opaque IDs and the original interpolation expressions, never the mapping.
struct ProtectedLogging {
    private(set) var mapping = DiagnosticMapping()
    private(set) var edits: [String: LiteralEdits] = [:]
    private let ids: DiagnosticIDs
    private(set) var report = LoggingReport()
    private let policy: LoggingPolicy?

    init(ids: DiagnosticIDs, policy: LoggingPolicy?) {
        self.ids = ids
        self.policy = policy
    }

    mutating func collect(in stage: StagedRelease, catalog: SourceCatalog, evidence: SemanticEvidence) throws {
        let roles = try policy?.roles(in: catalog, evidence: evidence) ?? [:]
        for file in stage.swiftFiles {
            let indexedPath = file.canonical.path
            guard evidence.modulesByPath[indexedPath]?.isEmpty == false else { continue }
            let original = try String(contentsOf: file, encoding: .utf8)
            let tree = Parser.parse(source: original)
            let path = stage.relativePath(file)
            guard !tree.hasError else { throw Failure("Cannot inspect logging in \(path).") }
            let locations = SourceLocationConverter(fileName: path, tree: tree)
            for token in tree.tokens(viewMode: .sourceAccurate) {
                guard token.tokenKind == .leftParen || token.tokenKind == .pound else { continue }
                let position = locations.location(for: token.positionAfterSkippingLeadingTrivia)
                let indexed = SourceSite(file: indexedPath, line: position.line, column: position.column)
                if token.tokenKind == .leftParen, let call = token.parent?.as(FunctionCallExprSyntax.self) {
                    try policy?.checkCall(call, in: path)
                    guard !evidence.contracts.preservesSource(at: indexed) else { continue }
                    if try preservesLog(call, file: indexedPath, locations: locations, evidence: evidence) {
                        report.preservedCalls += 1
                        continue
                    }
                    let changes = try directEdits(call, file: indexedPath, locations: locations, calls: evidence.calls)
                    if !changes.isEmpty { edits[indexedPath, default: LiteralEdits()].replacements += changes }
                }
                guard !roles.isEmpty, token.tokenKind == .pound,
                      let macro = token.parent?.asProtocol((any FreestandingMacroExpansionSyntax).self),
                      !evidence.contracts.preservesSource(at: indexed) else { continue }
                let name = locations.location(for: macro.macroName.positionAfterSkippingLeadingTrivia)
                let nameSite = SourceSite(file: indexedPath, line: name.line, column: name.column)
                guard let role = roles[nameSite] else { continue }

                let site = SourceSite(file: path, line: position.line, column: position.column)
                let changes: [SourceEdit]
                switch role {
                case .logger: changes = try loggerEdits(macro.arguments, file: file)
                case .message: changes = try messageEdits(macro, site: site)
                }
                edits[indexedPath, default: LiteralEdits()].replacements += changes
            }
        }
        if policy != nil && (report.macroEvents == 0 || mapping.categories.isEmpty) {
            throw Failure("Protected logging is enabled but no logger or message calls were found.")
        }
    }

    private func preservesLog(_ call: FunctionCallExprSyntax, file: String, locations: SourceLocationConverter,
                              evidence: SemanticEvidence) throws -> Bool {
        guard let wrapper = call.parent?.parent?.parent?.as(MacroExpansionExprSyntax.self),
              wrapper.macroName.text == "preserveLog" else { return false }
        let position = locations.location(for: wrapper.macroName.positionAfterSkippingLeadingTrivia)
        let site = SourceSite(file: file, line: position.line, column: position.column)
        let preserved = try evidence.isSwiftProtectMarker(at: site)
        return preserved
    }

    private mutating func loggerEdits(_ arguments: LabeledExprListSyntax, file: URL) throws -> [SourceEdit] {
        guard let first = arguments.first, let member = first.expression.as(MemberAccessExprSyntax.self),
              arguments.count <= 2 else { throw Failure("Unsupported logger in \(file.lastPathComponent).") }
        let subsystem = member.declName.baseName.text
        let argument = arguments.dropFirst().first?.expression
        let category: String
        if let argument, !argument.is(NilLiteralExprSyntax.self) {
            guard let name = argument.as(StringLiteralExprSyntax.self)?.representedLiteralValue else {
                throw Failure("Expected a literal logging category in \(file.lastPathComponent).")
            }
            category = name
        } else {
            category = file.deletingPathExtension().lastPathComponent
        }

        let subsystemID = ids.identifier(.subsystem, for: subsystem)
        let categoryID = ids.identifier(.category, for: category)
        mapping.subsystems[subsystemID] = subsystem
        mapping.categories[categoryID] = category
        let replacement = "\"~sp1:\(subsystemID):\(categoryID)\""
        if let argument {
            let range = argument.positionAfterSkippingLeadingTrivia.utf8Offset..<argument.endPositionBeforeTrailingTrivia.utf8Offset
            return [SourceEdit(range: range, replacement: replacement)]
        }
        let end = first.expression.endPositionBeforeTrailingTrivia.utf8Offset
        return [SourceEdit(range: end..<end, replacement: ", " + replacement)]
    }

    private mutating func messageEdits(_ macro: any FreestandingMacroExpansionSyntax, site: SourceSite) throws -> [SourceEdit] {
        let first = macro.arguments.first?.expression
        let explicitLevel = first?.as(MemberAccessExprSyntax.self)?.declName.baseName.text
        let message = explicitLevel == nil ? first : macro.arguments.dropFirst().first?.expression
        guard let literal = message?.as(StringLiteralExprSyntax.self) else {
            throw Failure("Unsupported logging message at \(site.file):\(site.line).")
        }

        let name = macro.macroName.text
        let label = explicitLevel ?? policy?.messageLabels?[name] ?? name
        let template = LiteralTemplate(literal: literal)
        let id = try registerEvent(at: site, label: label, parts: template.parts())
        report.macroEvents += 1
        let edits = template.edits(for: id)
        return edits
    }

    private mutating func registerEvent(at site: SourceSite, label: String, parts: [String]) throws -> String {
        let event = DiagnosticMapping.Event(file: site.file, line: site.line, column: site.column, label: label, literals: parts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let identity = try encoder.encode(event).base64EncodedString()
        let id = ids.identifier(.event, for: identity)
        guard mapping.events.updateValue(event, forKey: id) == nil else { throw Failure("Duplicate log event ID at \(site.file):\(site.line).") }
        return id
    }
}

extension ProtectedLogging {
    private mutating func directEdits(_ call: FunctionCallExprSyntax, file: String, locations: SourceLocationConverter,
                                      calls: CompiledCalls) throws -> [SourceEdit] {
        guard let token = ArgumentCallee.calleeName(call.calledExpression) else { return [] }
        let name = token.text
        guard let usr = calls.identity(of: call, file: file, locations: locations),
              let api = StandardLogging.resolve(name, usr: usr) else { return [] }
        let writesToStream = api == .console && call.arguments.contains { $0.label?.text == "to" }
        var edits: [SourceEdit] = []
        for argument in api.arguments(of: call) {
            let position = locations.location(for: argument.expression.positionAfterSkippingLeadingTrivia)
            let site = SourceSite(file: position.file, line: position.line, column: position.column)
            guard !writesToStream, let literal = argument.expression.as(StringLiteralExprSyntax.self) else {
                report.record(name, at: site, reason: writesToStream ? "explicit output stream" : "nonliteral argument")
                continue
            }
            if api == .category {
                guard let value = literal.representedLiteralValue else {
                    report.record(name, at: site, reason: "dynamic logger identity")
                    continue
                }
                let kind: DiagnosticIDs.Kind = argument.label?.text == "category" ? .category : .subsystem
                let id = ids.identifier(kind, for: value)
                if kind == .category { mapping.categories[id] = value } else { mapping.subsystems[id] = value }
                edits.append(replacing(literal, with: id))
            } else {
                edits += try directMessage(literal, api: api, name: name, site: site)
            }
        }
        return edits
    }

    private mutating func directMessage(_ literal: StringLiteralExprSyntax, api: StandardLogging,
                                        name: String, site: SourceSite) throws -> [SourceEdit] {
        let template = LiteralTemplate(literal: literal)
        let parts = try template.parts()
        guard parts.contains(where: { !$0.isEmpty }) else {
            if parts.count > 1 { report.record(name, at: site, reason: "dynamic message only") }
            return []
        }
        if api == .formatted || api == .levelThenFormat {
            guard parts.count == 1, let format = try LogFormat.parse(parts[0]) else {
                report.record(name, at: site, reason: "dynamic or unsupported format")
                return []
            }
            let id = try registerEvent(at: site, label: name, parts: format.literals)
            report.standardEvents += 1
            let edit = replacing(literal, with: format.encoded(id: id))
            return [edit]
        }
        let id = try registerEvent(at: site, label: name, parts: parts)
        report.standardEvents += 1
        let edits = template.directLogEdits(for: id)
        return edits
    }

    private func replacing(_ literal: StringLiteralExprSyntax, with text: String) -> SourceEdit {
        let range = literal.positionAfterSkippingLeadingTrivia.utf8Offset..<literal.endPositionBeforeTrailingTrivia.utf8Offset
        let edit = SourceEdit(range: range, replacement: "\"" + text + "\"")
        return edit
    }
}
