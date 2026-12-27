import SwiftSyntax

/// Both the macro and the protector read the same literal arguments.
/// A missing value leaves the enclosing directory's choice in effect.
package struct DirectoryOptions {
    package let cacheDecryptedStrings: Bool?

    package static func read(_ macro: some FreestandingMacroExpansionSyntax) throws -> Self {
        let arguments = macro.arguments
        guard let argument = arguments.first else { return Self(cacheDecryptedStrings: nil) }
        guard arguments.count == 1, argument.label?.text == "cacheDecryptedStrings" else {
            throw InvalidOption("Use the cacheDecryptedStrings argument once in #protectDirectory.")
        }
        if argument.expression.is(NilLiteralExprSyntax.self) { return Self(cacheDecryptedStrings: nil) }
        guard let literal = argument.expression.as(BooleanLiteralExprSyntax.self) else {
            throw InvalidOption("Write true or false directly for cacheDecryptedStrings. The protector cannot evaluate expressions.")
        }
        let options = Self(cacheDecryptedStrings: literal.literal.tokenKind == .keyword(.true))
        return options
    }

    private struct InvalidOption: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }
}
