import SwiftSyntax

/// How a declaration's spelling participates in a source edit.
enum DeclarationName: Equatable {
    case identifier
    case inferredAssociatedType
    case implicitStringRawValue
    case parameterKeepingLabel
    case storedMemberwiseParameter
    case preserved(String)
}

enum DeclarationPolicy {
    /// Function-local names can be captured in nested closures. Nominal generic
    /// parameters can also be used in other extensions of their declaring type.
    static func enclosingCallable(of token: TokenSyntax) -> Syntax? {
        var ancestor = token.parent?.parent
        while let scope = ancestor {
            if scope.isProtocol((any DeclGroupSyntax).self) || scope.is(TypeAliasDeclSyntax.self) { return nil }
            if scope.is(FunctionDeclSyntax.self) || scope.is(InitializerDeclSyntax.self) || scope.is(SubscriptDeclSyntax.self)
                || scope.is(AccessorDeclSyntax.self) || scope.is(ClosureExprSyntax.self) { return scope }
            ancestor = scope.parent
        }
        return nil
    }

    static func mayGenerateStorage(for token: TokenSyntax) -> Bool {
        guard let binding = token.parent?.parent?.as(PatternBindingSyntax.self),
              let variable = binding.parent?.parent?.as(VariableDeclSyntax.self) else { return false }
        if !variable.attributes.isEmpty { return true }
        guard let owner = declaringType(of: variable)?.asProtocol((any DeclGroupSyntax).self) else { return false }
        return !owner.attributes.isEmpty
    }

    /// Both the declaration and its enclosing declarations can restrict its visibility.
    static func isFileScoped(_ declaration: Syntax?) -> Bool {
        var scope = declaration
        while let node = scope {
            if let declaration = node.asProtocol((any WithModifiersSyntax).self), !node.is(ExtensionDeclSyntax.self),
               declaration.modifiers.contains(where: { modifier in
                   modifier.detail == nil && [.keyword(.private), .keyword(.fileprivate)].contains(modifier.name.tokenKind)
               }) {
                return true
            }
            scope = node.parent
        }
        return false
    }

    static func hasFileScopedMemberwiseInitializer(_ token: TokenSyntax) -> Bool {
        guard let binding = token.parent?.parent?.as(PatternBindingSyntax.self),
              let variable = binding.parent?.parent?.as(VariableDeclSyntax.self) else { return false }
        let owner = declaringType(of: variable)
        if isFileScoped(owner) { return true }
        // A type macro may publish its own initializer. Swift's native one is limited by its stored properties.
        guard let structure = owner?.as(StructDeclSyntax.self), structure.attributes.isEmpty else { return false }
        return isFileScoped(Syntax(variable))
    }

    private static func declaringType(of variable: VariableDeclSyntax) -> Syntax? {
        let owner = variable.parent?.as(MemberBlockItemSyntax.self)?.parent?.parent?.parent
        return owner
    }

    static func name(at token: TokenSyntax) -> DeclarationName? {
        guard let parent = token.parent else { return nil }
        if let declaration = parent.asProtocol((any NamedDeclSyntax).self), declaration.name == token,
           let name = namedDeclaration(parent) {
            return name
        }
        if let element = parent.as(EnumCaseElementSyntax.self), element.name == token {
            return enumCaseName(element)
        }
        if let parameter = parent.as(FunctionParameterSyntax.self),
           token == (parameter.secondName ?? parameter.firstName) {
            if parameter.secondName == nil {
                let clauseOwner = parameter.parent?.parent?.parent
                let function = clauseOwner?.parent?.as(FunctionDeclSyntax.self)
                if clauseOwner?.is(SubscriptDeclSyntax.self) == true || function?.name.tokenKind.isOperator == true {
                    return .identifier
                }
            }
            return parameter.secondName == nil ? .parameterKeepingLabel : .identifier
        }
        if let capture = parent.as(ClosureCaptureSyntax.self), capture.name == token, token.text != "self" {
            return .identifier
        }
        if parent.as(AccessorParametersSyntax.self)?.name == token { return .identifier }
        if let pattern = parent.as(IdentifierPatternSyntax.self) {
            return bindingName(pattern)
        }
        if let parameter = parent.as(ClosureParameterSyntax.self),
           (parameter.secondName ?? parameter.firstName) == token { return .identifier }
        if parent.as(ClosureShorthandParameterSyntax.self)?.name == token { return .identifier }
        if let generic = parent.as(GenericParameterSyntax.self), generic.name == token { return .identifier }
        return nil
    }

    private static func namedDeclaration(_ declaration: Syntax) -> DeclarationName? {
        let isConcreteType = declaration.is(StructDeclSyntax.self) || declaration.is(ClassDeclSyntax.self)
            || declaration.is(EnumDeclSyntax.self) || declaration.is(ActorDeclSyntax.self)
        guard isConcreteType || declaration.is(ProtocolDeclSyntax.self) || declaration.is(FunctionDeclSyntax.self)
                || declaration.is(AssociatedTypeDeclSyntax.self) || declaration.is(MacroDeclSyntax.self)
                || declaration.is(TypeAliasDeclSyntax.self) else { return nil }
        if let reason = preservationReason(on: declaration) { return .preserved(reason) }
        if isConcreteType, declaration.parent?.is(MemberBlockItemSyntax.self) == true,
           attributes(of: declaration).contains("InferredAssociatedType") {
            return .inferredAssociatedType
        }
        return .identifier
    }

    static func mayRenameLabels(of initializer: InitializerDeclSyntax) -> Bool {
        guard preservationReason(on: Syntax(initializer)) == nil,
              !initializer.modifiers.contains(where: { $0.name.text == "required" }) else { return false }

        // Swift can call these signatures without a written argument list.
        let first = initializer.signature.parameterClause.parameters.first?.firstName.text
        let usesLanguageLabel = first.map { ["rawValue", "wrappedValue", "projectedValue"].contains($0) } ?? false
        return !usesLanguageLabel
    }

    private static func bindingName(_ pattern: IdentifierPatternSyntax) -> DeclarationName {
        guard let binding = pattern.parent?.as(PatternBindingSyntax.self),
              let variable = binding.parent?.parent?.as(VariableDeclSyntax.self) else { return .identifier }
        if let reason = preservationReason(on: Syntax(variable)) { return .preserved(reason) }
        guard let enclosingType = declaringType(of: variable),
              isStored(binding) else { return .identifier }
        let isTypeProperty = variable.modifiers.contains { ["static", "class"].contains($0.name.text) }
        if isTypeProperty { return .identifier }
        if preservesMemberNames(of: enclosingType) { return .preserved("annotated type field") }
        if let enclosingStructure = enclosingType.as(StructDeclSyntax.self) {
            let members = enclosingStructure.memberBlock.members
            if !members.contains(where: { $0.decl.is(InitializerDeclSyntax.self) })
                || attributes(of: enclosingType).contains("MemberwiseInit") {
                return .storedMemberwiseParameter
            }
        }
        return .identifier
    }

    private static func isStored(_ binding: PatternBindingSyntax) -> Bool {
        guard let block = binding.accessorBlock else { return true }
        guard case let .accessors(accessors) = block.accessors else { return false }
        return accessors.allSatisfy { ["willSet", "didSet"].contains($0.accessorSpecifier.text) }
    }

    private static func enumCaseName(_ element: EnumCaseElementSyntax) -> DeclarationName {
        guard let declaration = element.parent?.parent?.as(EnumCaseDeclSyntax.self),
              let enumeration = declaration.parent?.parent?.parent?.parent?.as(EnumDeclSyntax.self) else { return .identifier }
        if let reason = preservationReason(on: Syntax(declaration)) { return .preserved(reason) }
        if preservesMemberNames(of: Syntax(enumeration)) { return .preserved("annotated enum case") }
        let inherited = enumeration.inheritanceClause?.inheritedTypes.map { $0.type.trimmedDescription } ?? []
        if inherited.contains("CodingKey") || inherited.contains("Swift.CodingKey") {
            return .preserved("coding key")
        }
        if element.rawValue == nil && (inherited.contains("String") || inherited.contains("Swift.String")) {
            return .implicitStringRawValue
        }
        return .identifier
    }

    /// The marker belongs to the declaration itself. An annotation on a type
    /// makes no claim about where its members are used.
    static func hasFileScopedReferences(_ token: TokenSyntax) -> Bool {
        guard let parent = token.parent else { return false }
        if let binding = parent.parent?.as(PatternBindingSyntax.self), let variable = binding.parent?.parent {
            return attributes(of: variable).contains("FileScopedReferences")
        }
        return attributes(of: parent).contains("FileScopedReferences")
    }

    /// A macro can emit a fixed method name while omitting all its default arguments.
    static func preservesOnlyFunctionName(at token: TokenSyntax) -> Bool {
        guard let function = token.parent?.as(FunctionDeclSyntax.self), function.name == token else { return false }
        let declaration = Syntax(function)
        let keepsBaseName = attributes(of: declaration).contains("PreserveName") && !preservesMemberNames(of: declaration)
        return keepsBaseName
    }

    /// Existing no-argument markers cover the database schema. Only an explicit
    /// literal false narrows the contract to the declaration's own name.
    private static func preservesMemberNames(of node: Syntax) -> Bool {
        guard let declaration = node.asProtocol((any WithAttributesSyntax).self) else { return false }
        for attribute in declaration.attributes.compactMap({ $0.as(AttributeSyntax.self) }) {
            let name = attribute.attributeName.trimmedDescription.split(separator: ".").last
            if name == "PreserveMemberNames" { return true }
            guard name == "PreserveName" else { continue }

            let arguments = attribute.arguments?.as(LabeledExprListSyntax.self)
            let recursive = arguments?.first { $0.label?.text == "recursive" }
            if recursive?.expression.as(BooleanLiteralExprSyntax.self)?.literal.tokenKind != .keyword(.false) { return true }
        }
        return false
    }

    private static func preservationReason(on node: Syntax) -> String? {
        let names = attributes(of: node)
        if names.contains("PreserveName") { return "preservation annotation" }
        if !names.isDisjoint(with: ["objc", "objcMembers", "IBAction", "IBOutlet", "NSManaged", "_cdecl",
                                    "_silgen_name"]) {
            return "runtime or compiler entry point"
        }
        return nil
    }

    private static func attributes(of node: Syntax) -> Set<String> {
        guard let declaration = node.asProtocol((any WithAttributesSyntax).self) else { return [] }
        let names = declaration.attributes.compactMap { attribute in
            attribute.as(AttributeSyntax.self)?.attributeName.trimmedDescription.split(separator: ".").last.map(String.init)
        }
        return Set(names)
    }
}

private extension TokenKind {
    var isOperator: Bool {
        switch self {
        case .binaryOperator, .prefixOperator, .postfixOperator: true
        default: false
        }
    }
}
