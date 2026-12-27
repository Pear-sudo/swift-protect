import SwiftParser
import SwiftSyntax

/// The macro and the CLI must agree on which argument the caller supplies.
/// The annotation names the parameter inside the function, while calls use its label.
package struct ProtectedParameter {
    package let declarationName: TokenSyntax
    package let argumentLabel: String

    package static func resolve(_ attribute: AttributeSyntax, on declaration: some SyntaxProtocol) throws -> Self {
        let name = try parameterName(in: attribute)
        let parameter = try resolve(named: name, on: declaration)
        return parameter
    }

    package static func resolve(named name: String?, on declaration: some SyntaxProtocol) throws -> Self {
        let declarationName: TokenSyntax
        let parameters: [FunctionParameterSyntax]
        if let function = declaration.as(FunctionDeclSyntax.self) {
            declarationName = function.name
            parameters = Array(function.signature.parameterClause.parameters)
        } else if let initializer = declaration.as(InitializerDeclSyntax.self) {
            declarationName = initializer.initKeyword
            parameters = Array(initializer.signature.parameterClause.parameters)
        } else {
            throw InvalidParameter("Apply @ProtectLiteralArgument to a function or initializer.")
        }

        let parameter = try selectParameter(named: name, in: parameters)
        let label = try argumentLabel(for: parameter, in: parameters)
        let selection = Self(declarationName: declarationName, argumentLabel: label)
        return selection
    }

    private static func argumentLabel(for parameter: FunctionParameterSyntax, in parameters: [FunctionParameterSyntax]) throws -> String {
        let label = spelling(of: parameter.firstName)
        if label == "_" {
            guard parameter == parameters.first else {
                throw InvalidParameter("Only the first parameter can be protected without an argument label.")
            }
        } else if parameters.filter({ spelling(of: $0.firstName) == label }).count != 1 {
            throw InvalidParameter("The argument label '\(label)' must identify a single parameter.")
        }
        return label
    }

    private static func parameterName(in attribute: AttributeSyntax) throws -> String? {
        guard let arguments = attribute.arguments?.as(LabeledExprListSyntax.self),
              let argument = arguments.first else { return nil }
        guard arguments.count == 1, let literal = argument.expression.as(StringLiteralExprSyntax.self),
              let name = literal.representedLiteralValue, !name.isEmpty, name != "_" else {
            throw InvalidParameter("Write the parameter's local name as a string literal, for example @ProtectLiteralArgument(\"key\").")
        }
        return name
    }

    private static func selectParameter(named name: String?, in parameters: [FunctionParameterSyntax]) throws -> FunctionParameterSyntax {
        if let name {
            let matches = parameters.filter { parameter in
                let local = parameter.secondName ?? parameter.firstName
                return local.text == name || spelling(of: local) == name
            }
            guard matches.count == 1, let parameter = matches.first else {
                throw InvalidParameter("Expected one parameter named '\(name)'. Use the name inside the function.")
            }
            guard isString(parameter) else {
                throw InvalidParameter("Parameter '\(name)' must have type String or String?.")
            }
            return parameter
        }

        let strings = parameters.filter(isString)
        guard let parameter = strings.first else {
            throw InvalidParameter("@ProtectLiteralArgument requires a String or String? parameter.")
        }
        guard strings.count == 1 else {
            throw InvalidParameter("Several parameters take strings. Specify which one to protect, for example @ProtectLiteralArgument(\"key\").")
        }
        return parameter
    }

    private static func isString(_ parameter: FunctionParameterSyntax) -> Bool {
        let type = parameter.type.trimmedDescription
        let supported = parameter.ellipsis == nil && ["String", "Swift.String", "String?", "Swift.String?"].contains(type)
        return supported
    }

    private static func spelling(of token: TokenSyntax) -> String {
        let name = token.identifier?.name ?? token.text
        return name
    }

    private struct InvalidParameter: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }
}
