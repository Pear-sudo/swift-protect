import SwiftCompilerPlugin
import SwiftProtectSyntax
import SwiftSyntax
import SwiftSyntaxMacros

@main
struct SwiftProtectPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [DeclarationMarker.self, LiteralArgumentMarker.self, DirectoryMarker.self, StringMarker.self]
}

struct DirectoryMarker: DeclarationMacro {
    static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard context.lexicalContext.isEmpty else {
            throw MacroExpansionErrorMessage("Put #protectDirectory at the top level of a dedicated Swift file.")
        }
        _ = try DirectoryOptions.read(node)
        return []
    }
}

struct LiteralArgumentMarker: PeerMacro {
    static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        _ = try ProtectedParameter.resolve(node, on: declaration)
        return []
    }
}

/// The CLI reads the annotation from source. Swift needs no extra declarations.
struct DeclarationMarker: PeerMacro {
    static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        if let arguments = node.arguments?.as(LabeledExprListSyntax.self),
           let recursive = arguments.first, !recursive.expression.is(BooleanLiteralExprSyntax.self) {
            throw MacroExpansionErrorMessage("Write true or false directly so swift-protect can read the recursive option.")
        }
        return []
    }
}

/// The original build passes a literal. The protected build can pass the
/// expression that reconstructs the string at runtime.
struct StringMarker: ExpressionMacro {
    static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in context: some MacroExpansionContext
    ) throws -> ExprSyntax {
        guard let value = node.arguments.first?.expression else {
            throw MacroExpansionErrorMessage("Expected a string argument.")
        }
        return value
    }
}
