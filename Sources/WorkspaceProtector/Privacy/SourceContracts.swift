import Foundation
import SwiftParser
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
    private(set) var arguments: [SourceSite: [String: LiteralSelection]] = [:]

    static func read(in stage: StagedRelease, productionSources: Set<String>) throws -> Self {
        var contracts = Self()
        for path in productionSources.sorted() {
            let file = stage.source.appendingPathComponent(path)
            let source = try String(contentsOf: file, encoding: .utf8)
            guard source.contains("// swift-protect:") else { continue }
            let tree = Parser.parse(source: source)
            let locations = SourceLocationConverter(fileName: path, tree: tree)
            for token in tree.tokens(viewMode: .sourceAccurate) {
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
            if let function = node.as(FunctionDeclSyntax.self) {
                try recordParameter(words, in: function.signature, name: function.name)
                return
            }
            if let initializer = node.as(InitializerDeclSyntax.self) {
                try recordParameter(words, in: initializer.signature, name: initializer.initKeyword)
                return
            }
            parent = node.parent
        }
        throw invalid

        func recordParameter(_ words: [String], in signature: FunctionSignatureSyntax, name: TokenSyntax) throws {
            let parameters = signature.parameterClause.parameters
            guard words.count == 2, ["diagnostic", "argument"].contains(words[0]),
                  let parameter = parameters.first(where: { ($0.secondName ?? $0.firstName).text == words[1] }),
                  ["String", "Swift.String", "String?", "Swift.String?"].contains(parameter.type.trimmedDescription) else { throw invalid }
            let label = parameter.firstName.text
            guard label == "_" ? parameter == parameters.first : parameters.filter({ $0.firstName.text == label }).count == 1 else {
                throw invalid
            }
            let position = locations.location(for: name.positionAfterSkippingLeadingTrivia)
            let site = SourceSite(file: file.canonical.path, line: position.line, column: position.column)
            guard arguments[site]?[label] == nil else { throw invalid }
            arguments[site, default: [:]][label] = words[0] == "diagnostic" ? .diagnostic : .configuredArgument
        }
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
