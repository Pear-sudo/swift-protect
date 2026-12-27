import Foundation
import SwiftParser
import SwiftProtectSyntax
import SwiftSyntax

/// Local annotations describe contracts Xcode cannot infer. A parameter belongs
/// to one declaration, even if several libraries export the same function name.
struct SourceContracts {
    private var logger: String?
    private var message: String?
    private var levels: [String: String] = [:]
    private var marker: String?
    private var sourceText: Set<String> = []
    private var onDemandDirectories: Set<String> = []
    private(set) var preservedLogs: Set<SourceSite> = []
    private var arguments: [SourceSite: [String: LiteralSelection]] = [:]
    // Projects pinned to SwiftProtect 0.3 still use the original spelling.
    private static let argumentMarkerNames = ["ProtectLiteralArgument", "ProtectDiagnostic"]
    private var argumentMarkers: [SourceSite: (attribute: AttributeSyntax, locations: SourceLocationConverter)] = [:]

    static func read(in stage: StagedRelease, productionSources: Set<String>) throws -> Self {
        var contracts = Self()
        for path in productionSources.sorted() {
            let file = stage.source.appendingPathComponent(path)
            let source = try String(contentsOf: file, encoding: .utf8)
            guard source.contains("// swift-protect:") || argumentMarkerNames.contains(where: source.contains) else { continue }
            let tree = Parser.parse(source: source)
            let locations = SourceLocationConverter(fileName: path, tree: tree)
            for token in tree.tokens(viewMode: .sourceAccurate) {
                if token.tokenKind == .atSign, let attribute = token.parent?.as(AttributeSyntax.self),
                   let name = attribute.attributeName.lastToken(viewMode: .sourceAccurate), argumentMarkerNames.contains(name.text) {
                    let site = Self.site(of: name, file: file.canonical.path, locations: locations)
                    contracts.argumentMarkers[site] = (attribute, locations)
                }
                for piece in token.leadingTrivia {
                    guard case .lineComment(let text) = piece, text.hasPrefix("// swift-protect:") else { continue }
                    let words = text.dropFirst("// swift-protect:".count).split(whereSeparator: \.isWhitespace).map(String.init)
                    try contracts.record(words, at: token, in: file, locations: locations)
                }
            }
        }
        return contracts
    }

    private mutating func record(_ words: [String], at token: TokenSyntax, in file: URL,
                                 locations: SourceLocationConverter) throws {
        let location = locations.location(for: token.positionAfterSkippingLeadingTrivia)
        let invalid = Failure("Invalid or misplaced swift-protect annotation '\(words.joined(separator: " "))' at \(location.file):\(location.line).")
        if words == ["on-demand-directory"] {
            let directory = (location.file as NSString).deletingLastPathComponent
            guard !directory.isEmpty else { throw invalid }
            onDemandDirectories.insert(directory)
            return
        }

        var parent = token.parent
        while let node = parent, node.firstToken(viewMode: .sourceAccurate) == token {
            if words == ["preserve-log"], let call = node.as(FunctionCallExprSyntax.self),
               let parenthesis = call.leftParen {
                let position = locations.location(for: parenthesis.positionAfterSkippingLeadingTrivia)
                let site = SourceSite(file: position.file, line: position.line, column: position.column)
                preservedLogs.insert(site)
                return
            }
            if let macro = node.as(MacroDeclSyntax.self) {
                try recordMacro(macro, words: words, invalid: invalid)
                return
            }
            if node.is(FunctionDeclSyntax.self) || node.is(InitializerDeclSyntax.self) {
                guard words.count == 2, ["diagnostic", "argument"].contains(words[0]),
                      let parameter = try? ProtectedParameter.resolve(named: words[1], on: node) else { throw invalid }
                let site = Self.site(of: parameter.declarationName, file: file.canonical.path, locations: locations)
                guard arguments[site]?[parameter.argumentLabel] == nil else { throw invalid }
                arguments[site, default: [:]][parameter.argumentLabel] = words[0] == "diagnostic" ? .diagnostic : .configuredArgument
                return
            }
            parent = node.parent
        }
        throw invalid
    }

    /// Resolve the attribute through the compiler so an unrelated macro with
    /// the same spelling cannot change which strings we protect.
    func resolveArguments(using evidence: SemanticEvidence, edits: inout [String: LiteralEdits]) throws -> [SourceSite: [String: LiteralSelection]] {
        var selections = arguments
        for (marker, syntax) in argumentMarkers {
            guard try evidence.isSwiftProtectMarker(at: marker) else { continue }
            let attribute = syntax.attribute
            guard let declaration = attribute.parent?.parent else { throw Failure("Missing declaration at \(marker).") }
            let parameter = try ProtectedParameter.resolve(attribute, on: declaration)
            let site = Self.site(of: parameter.declarationName, file: marker.file, locations: syntax.locations)
            guard selections[site]?[parameter.argumentLabel] == nil else {
                throw Failure("Duplicate protection for the same parameter at \(marker.file):\(marker.line).")
            }
            selections[site, default: [:]][parameter.argumentLabel] = .literalArgument
            edits[marker.file, default: LiteralEdits()].replacements.append(Self.removeMarker(attribute))
        }
        return selections
    }

    /// Once the parameter is selected, its original name may no longer exist
    /// in the rewritten function. Keep line numbers stable for diagnostics.
    private static func removeMarker(_ attribute: AttributeSyntax) -> SourceEdit {
        let start = attribute.positionAfterSkippingLeadingTrivia.utf8Offset
        let end = attribute.endPositionBeforeTrailingTrivia.utf8Offset
        let newlines = attribute.trimmedDescription.filter(\.isNewline)
        let edit = SourceEdit(range: start..<end, replacement: newlines.isEmpty ? " " : newlines)
        return edit
    }

    private static func site(of name: TokenSyntax, file: String, locations: SourceLocationConverter) -> SourceSite {
        let position = locations.location(for: name.positionAfterSkippingLeadingTrivia)
        let site = SourceSite(file: file, line: position.line, column: position.column)
        return site
    }

    private mutating func recordMacro(_ macro: MacroDeclSyntax, words: [String], invalid: Failure) throws {
        guard let definition = macro.definition?.value.as(MacroExpansionExprSyntax.self),
              let plugin = MacroImplementation.pluginModule(of: definition),
              let type = definition.arguments.first(where: { $0.label?.text == "type" }),
              let name = type.expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue else { throw invalid }
        let implementation = plugin + "." + name
        let spelling = macro.name.text
        switch words {
        case ["source-text"]: sourceText.insert(spelling)
        case ["string-markers"] where marker == nil: marker = implementation
        case ["logger"] where logger == nil: logger = implementation
        case ["message"] where message == nil: message = implementation
        default:
            guard words.count == 2, words[0] == "level", levels[spelling] == nil else { throw invalid }
            levels[spelling] = words[1]
        }
    }

    func applying(to defaults: ReleasePolicy) throws -> ReleasePolicy {
        var policy = defaults
        policy.sourceTextMacros = sourceText.union(defaults.sourceTextMacros ?? [])
        policy.protectedStrings?.markerImplementation = marker
        policy.protectedStrings?.onDemandDirectories = onDemandDirectories.union(defaults.protectedStrings?.onDemandDirectories ?? [])
        if logger != nil || message != nil || !levels.isEmpty {
            guard let logger, let message, defaults.protectedLogging == nil else {
                throw Failure("Declare one logger and one message macro together, in source or in --config.")
            }
            policy.protectedLogging = LoggingPolicy(loggerImplementation: logger, messageImplementation: message,
                                                     levelAliases: levels, disallowedCalls: nil)
        }
        try policy.validate()
        return policy
    }
}
