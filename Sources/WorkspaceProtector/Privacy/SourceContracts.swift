import SwiftProtectSyntax
import SwiftSyntax

/// The compiler must identify an annotation as part of SwiftProtect before
/// it can change a release. A re-export keeps that identity.
struct SourceAnnotations {
    private struct Annotation {
        let site: SourceSite
        let attribute: AttributeSyntax
        let locations: SourceLocationConverter
    }

    private var attributes: [Annotation] = []
    private var invocations: [String: [SourceSite: SourceExtent]] = [:]
    private let configuredSourceMacros: Set<String>

    init(sourceTextMacros: Set<String>) {
        configuredSourceMacros = sourceTextMacros
    }

    /// Refuse an older project's settings instead of silently dropping its protection.
    static func rejectRetiredDirectives(in tree: SourceFileSyntax, locations: SourceLocationConverter) throws {
        for token in tree.tokens(viewMode: .sourceAccurate) {
            var position = token.position
            for piece in token.leadingTrivia {
                defer { position += piece.sourceLength }
                guard case .lineComment(let text) = piece, text.hasPrefix("// swift-protect:") else { continue }
                let location = locations.location(for: position)
                throw Failure("\(location.file):\(location.line): Replace the retired protection comment with a SwiftProtect macro. See the README migration guide.")
            }
        }
    }

    mutating func collect(_ token: TokenSyntax, file: String, locations: SourceLocationConverter) {
        if let attribute = token.parent?.as(AttributeSyntax.self),
           let name = attribute.attributeName.lastToken(viewMode: .sourceAccurate),
           Self.isContract(name.text) {
            let site = Self.site(of: name, file: file, locations: locations)
            attributes.append(Annotation(site: site, attribute: attribute, locations: locations))
        } else if let macro = token.parent?.asProtocol((any FreestandingMacroExpansionSyntax).self),
                  !macro.arguments.isEmpty || macro.trailingClosure != nil {
            let site = Self.site(of: macro.macroName, file: file, locations: locations)
            invocations[macro.macroName.text, default: [:]][site] = SourceExtent(argumentsOf: macro, locations: locations)
        }
    }

    func resolve(using evidence: SemanticEvidence, identifiers: MacroIdentifiers) throws -> SourceContracts {
        var contracts = SourceContracts()
        for annotation in attributes {
            let site = annotation.site
            guard evidence.modulesByPath[site.file]?.isEmpty == false,
                  try evidence.isSwiftProtectMarker(at: site) else { continue }
            do {
                try resolve(annotation, identifiers: identifiers, into: &contracts)
            } catch {
                throw Failure("\(site.file):\(site.line): \(error)")
            }
        }
        contracts.bindSourceArguments(invocations, configured: configuredSourceMacros, using: evidence)
        return contracts
    }

    private static func isContract(_ name: String) -> Bool {
        // SwiftProtect 0.3 exported ProtectDiagnostic before the API was renamed.
        name == "ProtectLiteralArgument" || name == "ProtectDiagnostic" || MacroProtection.Marker(rawValue: name) != nil
    }

    private func resolve(_ annotation: Annotation, identifiers: MacroIdentifiers,
                         into contracts: inout SourceContracts) throws {
        let attribute = annotation.attribute
        guard let declaration = attribute.parent?.parent else { throw Failure("Missing annotated declaration.") }
        let file = annotation.site.file
        if let macro = declaration.as(MacroDeclSyntax.self) {
            let role = try MacroProtection.read(attribute, on: macro)
            let site = Self.site(of: macro.name, file: file, locations: annotation.locations)
            try contracts.record(role, for: macro.name.text, at: site, identifiers: identifiers)
        } else {
            let parameter = try ProtectedParameter.resolve(attribute, on: declaration)
            let site = Self.site(of: parameter.declarationName, file: file, locations: annotation.locations)
            try contracts.protectArgument(parameter.argumentLabel, at: site)
        }
        contracts.removeMarker(attribute, in: file)
    }

    private static func site(of name: TokenSyntax, file: String, locations: SourceLocationConverter) -> SourceSite {
        let point = locations.location(for: name.positionAfterSkippingLeadingTrivia)
        let site = SourceSite(file: file, line: point.line, column: point.column)
        return site
    }
}

/// Only compiler-verified annotations reach the rename and literal passes.
struct SourceContracts {
    private(set) var arguments: [SourceSite: [String: LiteralSelection]] = [:]
    private(set) var markerEdits: [String: LiteralEdits] = [:]
    private var logging = LoggingPolicy.Declarations()
    private var markedMacros = Set<SourceSite>()
    private var sourceDeclarations: [String: Set<SourceSite>] = [:]
    private var sourceArguments: [String: [SourceExtent]] = [:]

    fileprivate mutating func record(_ role: MacroProtection, for name: String, at site: SourceSite,
                                     identifiers: MacroIdentifiers) throws {
        guard markedMacros.insert(site).inserted else { throw Failure("Conflicting annotations on #\(name).") }
        guard let implementation = identifiers.implementations[name]?[site] else {
            throw Failure("Declare #\(name) with #externalMacro(module:type:).")
        }
        switch role {
        case .logger:
            try logging.registerLogger(implementation)
        case .message(let level):
            try logging.registerMessage(implementation, name: name, level: level)
        case .argumentSource:
            sourceDeclarations[name, default: []].insert(site)
        }
    }

    func loggingPolicy(configured: LoggingPolicy?) throws -> LoggingPolicy? {
        let policy = try logging.resolve(configured: configured)
        return policy
    }

    fileprivate mutating func protectArgument(_ label: String, at site: SourceSite) throws {
        guard arguments[site]?[label] == nil else { throw Failure("Duplicate protection for the same parameter.") }
        arguments[site, default: [:]][label] = .literalArgument
    }

    fileprivate mutating func bindSourceArguments(_ invocations: [String: [SourceSite: SourceExtent]],
                                                 configured: Set<String>, using evidence: SemanticEvidence) {
        for name in configured.union(sourceDeclarations.keys) {
            let marked = sourceDeclarations[name, default: []]
            for (site, arguments) in invocations[name] ?? [:] {
                // Inactive branches lack compiler bindings. Preserve the text
                // there too, unless Swift establishes a different overload.
                if !configured.contains(name), let identities = evidence.bindings[site] {
                    let definitions = identities.compactMap { evidence.declarations[$0]?.definition }
                    guard !marked.isDisjoint(with: definitions) else { continue }
                }
                sourceArguments[site.file, default: []].append(arguments)
            }
        }
    }

    func preservesSource(at site: SourceSite) -> Bool {
        sourceArguments[site.file]?.contains { $0.contains(site) } == true
    }

    /// Keep line numbers stable when removing attributes from the protected copy.
    fileprivate mutating func removeMarker(_ attribute: AttributeSyntax, in file: String) {
        let start = attribute.positionAfterSkippingLeadingTrivia.utf8Offset
        let end = attribute.endPositionBeforeTrailingTrivia.utf8Offset
        let newlines = attribute.trimmedDescription.filter(\.isNewline)
        let removal = SourceEdit(range: start..<end, replacement: newlines.isEmpty ? " " : newlines)
        markerEdits[file, default: LiteralEdits()].replacements.append(removal)
    }
}
