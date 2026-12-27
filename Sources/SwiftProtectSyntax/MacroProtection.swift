import SwiftParser
import SwiftSyntax

/// The compiler and the CLI must interpret the same macro declaration.
package enum MacroProtection {
    case logger
    case message(label: String?)
    case argumentSource

    package enum Marker: String {
        case logger = "ProtectLogger"
        case message = "ProtectLogMessage"
        case argumentSource = "PreserveArgumentSource"
    }

    package static func read(_ attribute: AttributeSyntax, on declaration: some SyntaxProtocol) throws -> Self {
        guard let name = attribute.attributeName.lastToken(viewMode: .sourceAccurate)?.text,
              let marker = Marker(rawValue: name),
              let macro = declaration.as(MacroDeclSyntax.self),
              let role = freestandingRole(of: macro) else {
            throw InvalidMarker("Apply \(attribute.attributeName.trimmedDescription) to a freestanding macro declaration.")
        }

        switch marker {
        case .logger:
            guard role == "declaration" else {
                throw InvalidMarker("@ProtectLogger requires a declaration macro that creates a logger.")
            }
            return .logger
        case .message:
            guard role == "expression" else {
                throw InvalidMarker("@ProtectLogMessage requires an expression macro that logs a message.")
            }
            let label = try decodedLabel(in: attribute, for: macro)
            return .message(label: label)
        case .argumentSource:
            return .argumentSource
        }
    }

    private static func freestandingRole(of macro: MacroDeclSyntax) -> String? {
        for element in macro.attributes {
            guard let attribute = element.as(AttributeSyntax.self),
                  attribute.attributeName.trimmedDescription == "freestanding",
                  let arguments = attribute.arguments?.as(LabeledExprListSyntax.self) else { continue }
            return arguments.first?.expression.trimmedDescription
        }
        return nil
    }

    private static func decodedLabel(in attribute: AttributeSyntax, for macro: MacroDeclSyntax) throws -> String? {
        guard let arguments = attribute.arguments?.as(LabeledExprListSyntax.self),
              let argument = arguments.first else { return nil }
        guard arguments.count == 1, argument.label?.text == "label",
              let literal = argument.expression.as(StringLiteralExprSyntax.self),
              let label = literal.representedLiteralValue, !label.isEmpty,
              !label.contains(where: \.isWhitespace) else {
            throw InvalidMarker("Use a nonempty string literal without whitespace for the label, for example @ProtectLogMessage(label: \"warning\").")
        }
        guard let first = macro.signature.parameterClause.parameters.first,
              ["String", "Swift.String"].contains(first.type.trimmedDescription) else {
            throw InvalidMarker("Specify a label only for a macro whose first argument is the message string.")
        }
        return label
    }

    private struct InvalidMarker: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }
}
