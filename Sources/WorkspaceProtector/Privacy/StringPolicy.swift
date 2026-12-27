import Foundation
import SwiftSyntax

struct StringPolicy: Decodable {
    let sql: Bool
    let diagnostics: Bool
    let arguments: [String: Set<String>]?
    let diagnosticLabels: Set<String>?
    let diagnosticFunctions: Set<String>?
    let migrationFunctions: Set<String>?
    var onDemandDirectories: Set<String>?
    var markerImplementation: String?

    func validate() throws {
        try ReleasePolicy.validatePaths(Array(onDemandDirectories ?? []))
        if let markerImplementation, markerImplementation.split(separator: ".", omittingEmptySubsequences: false).count != 2 {
            throw Failure("Specify a module-qualified string marker implementation.")
        }
        for (function, labels) in arguments ?? [:] {
            guard !function.isEmpty, !labels.isEmpty, !labels.contains("") else {
                throw Failure("Specify a function and nonempty argument labels in protectedStrings.arguments.")
            }
        }
        guard sql || diagnostics || markerImplementation != nil ||
              arguments?.isEmpty == false || migrationFunctions?.isEmpty == false else {
            throw Failure("Enable at least one selection rule in protectedStrings.")
        }
    }

    func lifetime(for path: String) -> LiteralLifetime {
        let temporary = onDemandDirectories?.contains { path.hasPrefix($0 + "/") } == true
        return temporary ? .onDemand : .cached
    }

    enum Marker: String, CaseIterable { case protectString, preserveString }

    /// Imported markers have no declaration in the project. Match their
    /// compiler identities so another library can use the same macro names.
    func markers(in source: SourceCatalog, using evidence: SemanticEvidence) throws -> [SourceSite: Marker] {
        var result: [SourceSite: Marker] = [:]
        for marker in Marker.allCases {
            let declarations = source.macroIdentifiers.implementations[marker.rawValue, default: [:]]
            let owned = declarations.filter { evidence.modulesByPath[$0.key.file]?.isEmpty == false }
            if let markerImplementation, Set(owned.values) != [markerImplementation] {
                throw Failure("Missing or ambiguous #\(marker.rawValue) declaration for \(markerImplementation).")
            }
            for site in source.macroUses[marker.rawValue, default: []] {
                if try evidence.isSwiftProtectMarker(at: site) || markerImplementation != nil {
                    result[site] = marker
                }
            }
        }
        return result
    }
}

enum LiteralSelection: String, Encodable {
    case sqlStatement, sqlFragment, diagnostic, migrationIdentifier, configuredArgument, literalArgument, explicitProtection
    case explicitPreservation, protectedLogging, compileTime, localized, customLiteral, macroInput, noStaticText, outsidePolicy

    var isProtected: Bool {
        switch self {
        case .sqlStatement, .sqlFragment, .diagnostic, .migrationIdentifier, .configuredArgument, .literalArgument, .explicitProtection: true
        case .explicitPreservation, .protectedLogging, .compileTime, .localized, .customLiteral, .macroInput,
             .noStaticText, .outsidePolicy: false
        }
    }

    /// A general-purpose function may receive a word that also appears in a
    /// runtime name or a dependency. Require evidence for each such occurrence.
    var allowsIndependentOrigin: Bool {
        self == .diagnostic || self == .literalArgument
    }
}

/// Selection applies to an expression producing Swift.String. Changing an
/// arbitrary literal into a String could change overload resolution, localization
/// or the way a database library binds interpolated values.
struct LiteralSelector {
    let policy: StringPolicy
    let sourceTextMacros: Set<String>

    func select(_ literal: StringLiteralExprSyntax, parts: [String], site: SourceSite, marker: StringPolicy.Marker?,
                sqlTemplates: Set<SyntaxIdentifier>, contract: LiteralSelection?) throws -> LiteralSelection {
        let argument = literal.parent?.as(LabeledExprSyntax.self)
        let macro = argument?.parent?.parent?.as(MacroExpansionExprSyntax.self)
        if marker == .preserveString { return .explicitPreservation }
        if let restriction = restriction(on: literal) {
            if marker == .protectString {
                throw Failure("Cannot protect a \(restriction.rawValue) string at \(site.file):\(site.line).")
            }
            return restriction
        }
        guard parts.contains(where: { !$0.isEmpty }) else { return .noStaticText }
        if marker == .protectString { return .explicitProtection }
        if macro != nil { return .macroInput }
        if let contract { return contract }

        let sql = policy.sql ? SQLText.recognize(parts.joined(separator: "?")) : nil
        if let argument, let call = argument.parent?.parent?.as(FunctionCallExprSyntax.self) {
            return selectArgument(argument, in: call, sql: sql, text: parts.first)
        }
        return selectValue(literal, sql: sql, sqlTemplates: sqlTemplates)
    }

    private func restriction(on literal: StringLiteralExprSyntax) -> LiteralSelection? {
        var context = literal.parent
        while let node = context {
            if node.is(AttributeSyntax.self) || node.is(EnumCaseElementSyntax.self) ||
                node.is(MacroDeclSyntax.self) || node.is(FunctionParameterSyntax.self) {
                return .compileTime
            }
            if let macro = node.as(MacroExpansionExprSyntax.self),
               sourceTextMacros.contains(macro.macroName.text) { return .macroInput }
            if let function = node.as(FunctionDeclSyntax.self) {
                let attributes = function.attributes.compactMap { $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription }
                if attributes.contains("inlinable") || attributes.contains("_alwaysEmitIntoClient") { return .compileTime }
            }
            context = node.parent
        }
        return nil
    }

    private func selectArgument(_ argument: LabeledExprSyntax, in call: FunctionCallExprSyntax,
                                sql: SQLText.Kind?, text: String?) -> LiteralSelection {
        let callee = ArgumentCallee.calleeName(call.calledExpression)?.text ?? ""
        let label = argument.label?.text
        if label == "localized" || ["Text", "LocalizedStringKey", "LocalizedStringResource", "NSLocalizedString"].contains(callee) {
            return .localized
        }
        if let label, policy.arguments?[callee]?.contains(label) == true { return .configuredArgument }
        if policy.sql && label == "sql" { return sql == .statement ? .sqlStatement : .sqlFragment }
        let first = call.arguments.first == argument
        if first && policy.migrationFunctions?.contains(callee) == true { return .migrationIdentifier }
        if policy.diagnostics && isDiagnostic(argument, in: call, callee: callee) { return .diagnostic }
        // SQL inspection helpers consume ordinary String values.
        if sql != nil && ["hasPrefix", "contains", "hasSuffix"].contains(callee) { return .sqlFragment }
        if policy.sql && callee == "joined" && label == "separator" && (text == " AND " || text == " OR ") {
            return .sqlFragment
        }
        return sql == nil ? .outsidePolicy : .customLiteral
    }

    private func isDiagnostic(_ argument: LabeledExprSyntax, in call: FunctionCallExprSyntax, callee: String) -> Bool {
        if let label = argument.label?.text { return policy.diagnosticLabels?.contains(label) == true }
        if call.arguments.first == argument {
            return policy.diagnosticFunctions?.contains(callee) == true ||
                ["fatalError", "assertionFailure", "preconditionFailure"].contains(callee)
        }
        return ["assert", "precondition"].contains(callee) && call.arguments.dropFirst().first == argument
    }

    private func selectValue(_ literal: StringLiteralExprSyntax, sql: SQLText.Kind?,
                             sqlTemplates: Set<SyntaxIdentifier>) -> LiteralSelection {
        guard policy.sql else { return .outsidePolicy }
        var context = literal.parent
        while let node = context {
            if let binding = node.as(PatternBindingSyntax.self) {
                let type = binding.typeAnnotation?.type.trimmedDescription
                if let type, !Self.isString(type) { return .customLiteral }
                let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text
                return sqlSelection(sql, name: name)
            }
            if let function = node.as(FunctionDeclSyntax.self) {
                guard let type = function.signature.returnClause?.type.trimmedDescription, Self.isString(type) else {
                    return .customLiteral
                }
                return sqlSelection(sql, name: function.name.text)
            }
            if let sequence = node.as(SequenceExprSyntax.self),
               ["=", "+="].contains(sequence.elements.dropFirst().first?.trimmedDescription ?? "") {
                let receiver = sequence.elements.first?.as(DeclReferenceExprSyntax.self)
                return sqlSelection(sql, name: receiver?.baseName.text)
            }
            // A conditional inside a query can contribute its own clause. Stop
            // at a nested function call, whose arguments have their own types.
            if node.is(LabeledExprSyntax.self), let field = node.parent?.parent?.as(ExpressionSegmentSyntax.self),
               let outer = field.parent?.parent, sqlTemplates.contains(outer.id) {
                return .sqlFragment
            }
            if let closure = node.as(ClosureExprSyntax.self), sql != nil,
               let call = closure.parent?.as(FunctionCallExprSyntax.self),
               ArgumentCallee.calleeName(call.calledExpression)?.text == "map" {
                return sqlSelection(sql, name: nil)
            }
            if node.is(LabeledExprSyntax.self) || node.is(ExpressionSegmentSyntax.self) ||
                node.is(ClosureExprSyntax.self) || node.is(FunctionCallExprSyntax.self) || node.is(ArrayExprSyntax.self) ||
                node.is(DictionaryExprSyntax.self) || node.is(SwitchCaseLabelSyntax.self) { break }
            context = node.parent
        }
        return sql == nil ? .outsidePolicy : .customLiteral
    }

    private func sqlSelection(_ sql: SQLText.Kind?, name: String?) -> LiteralSelection {
        if sql == .statement { return .sqlStatement }
        if sql == .fragment || name == "sql" || name?.hasPrefix("SQL") == true || name?.hasSuffix("SQL") == true {
            return .sqlFragment
        }
        return .outsidePolicy
    }

    private static func isString(_ type: String) -> Bool {
        ["String", "String?", "Swift.String", "Swift.String?"].contains(type)
    }
}
