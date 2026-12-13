import SwiftSyntax

/// Existing raw-spelling manifests require the original, narrow declaration policy.
/// A linked-identity release uses compiler bindings for the full declaration surface.
enum StrictSpellingPolicy {
    static func accepts(_ token: TokenSyntax) -> Bool {
        guard let parent = token.parent, token.text.first?.isLetter == true else { return false }
        let declaration: Syntax
        if let function = parent.as(FunctionDeclSyntax.self), function.name == token {
            guard function.genericParameterClause == nil, allows(function.modifiers, function.attributes) else { return false }
            declaration = parent
        } else if parent.is(ClassDeclSyntax.self) || parent.is(StructDeclSyntax.self) {
            guard acceptsNominal(parent) else { return false }
            declaration = parent
        } else if parent.is(IdentifierPatternSyntax.self),
                  let binding = parent.parent?.as(PatternBindingSyntax.self),
                  let variable = binding.parent?.parent?.as(VariableDeclSyntax.self) {
            guard variable.bindings.count == 1, allows(variable.modifiers, variable.attributes) else { return false }
            // A stored struct property's name can also be a synthesized initializer argument.
            if binding.accessorBlock == nil && variable.parent?.parent?.parent?.parent?.is(StructDeclSyntax.self) == true {
                return false
            }
            declaration = Syntax(variable)
        } else {
            return false
        }
        var scope = declaration.parent
        while let node = scope {
            switch node.kind {
            case .sourceFile, .codeBlockItemList, .codeBlockItem,
                 .memberBlock, .memberBlockItemList, .memberBlockItem: break
            case .classDecl, .structDecl:
                guard acceptsNominal(node) else { return false }
            default: return false
            }
            scope = node.parent
        }
        return true
    }

    private static func acceptsNominal(_ node: Syntax) -> Bool {
        if let type = node.as(StructDeclSyntax.self) {
            return type.inheritanceClause == nil && type.genericParameterClause == nil && allows(type.modifiers, type.attributes)
        }
        if let type = node.as(ClassDeclSyntax.self) {
            return type.inheritanceClause == nil && type.genericParameterClause == nil
                && type.modifiers.contains { $0.name.text == "final" } && allows(type.modifiers, type.attributes)
        }
        return false
    }

    private static let allowedModifiers: Set<String> = [
        "private", "fileprivate", "internal", "package", "public", "final", "static", "mutating", "nonmutating",
    ]

    private static func allows(_ modifiers: DeclModifierListSyntax, _ attributes: AttributeListSyntax) -> Bool {
        attributes.isEmpty && modifiers.allSatisfy { allowedModifiers.contains($0.name.text) }
    }
}
