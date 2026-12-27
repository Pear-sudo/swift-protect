import SwiftSyntax

/// A tuple from the standard library has fixed labels. Swift indexes the
/// operation supplying it, but may omit the label at the point of use.
struct StandardTupleReads {
    private enum Tuple: Hashable {
        case dictionaryEntry, enumeratedElement, durationComponents

        init?(label: String) {
            switch label {
            case "key", "value": self = .dictionaryEntry
            case "offset", "element": self = .enumeratedElement
            case "seconds", "attoseconds": self = .durationComponents
            default: return nil
            }
        }
    }

    /// Distinguish an element passed to a closure from an element returned by
    /// a call. For example, map can change its element type, but sorted cannot.
    private enum Origin: Hashable {
        case known(Tuple)
        case property(SourceSite)
        case parameter(SourceSite)
        case inputElement(SourceSite)
        case resultElement(SourceSite)
        case collection(SourceSite)
    }

    private struct Projection {
        let tuple: Tuple
        let origin: Origin
    }

    private var projections: [SourceSite: Projection] = [:]
    private var sequenceInputs: [SourceSite: Origin] = [:]
    private var constants: [SourceSite: Origin] = [:]
    private var parameters: [SourceSite: Origin] = [:]

    mutating func collect(_ token: TokenSyntax, at site: SourceSite, locations: SourceLocationConverter) {
        let context = Context(file: site.file, locations: locations)
        if let pattern = token.parent?.as(IdentifierPatternSyntax.self) {
            constants[site] = context.inferredConstant(pattern)
        }
        if let parameter = token.parent?.as(ClosureShorthandParameterSyntax.self), parameter.name == token {
            parameters[site] = context.closureInput(of: token)
        }
        if let call = Self.call(namedBy: token), let input = context.input(of: call) {
            sequenceInputs[site] = input
        }
        guard let tuple = Tuple(label: token.text), let origin = context.projectedValue(at: token) else { return }
        projections[site] = Projection(tuple: tuple, origin: origin)
    }

    private static func call(namedBy token: TokenSyntax) -> FunctionCallExprSyntax? {
        guard let reference = token.parent?.as(DeclReferenceExprSyntax.self), reference.baseName == token else { return nil }
        if let member = reference.parent?.as(MemberAccessExprSyntax.self), member.declName == reference {
            return member.parent?.as(FunctionCallExprSyntax.self)
        }
        return reference.parent?.as(FunctionCallExprSyntax.self)
    }

    func resolve(using evidence: SemanticEvidence) -> Set<SourceSite> {
        var reads = Set<SourceSite>()
        for (site, projection) in projections where evidence.bindings[site] == nil {
            if tuple(from: projection.origin, using: evidence) == projection.tuple {
                reads.insert(site)
            }
        }
        return reads
    }

    private func tuple(from origin: Origin, using evidence: SemanticEvidence) -> Tuple? {
        var pending: Origin? = origin
        var visited = Set<Origin>()
        while let current = pending, visited.insert(current).inserted {
            switch current {
            case .known(let tuple): return tuple
            case .property(let site):
                guard let symbols = evidence.bindings[site], symbols.count == 1,
                      symbols.first?.hasPrefix("s:s8DurationV10components") == true else { return nil }
                return .durationComponents
            case .parameter(let site): pending = Self.binding(at: site, in: parameters, using: evidence)
            case .collection(let site): pending = Self.binding(at: site, in: constants, using: evidence)
            case .inputElement(let site): pending = inputElement(at: site, calls: evidence.calls)
            case .resultElement(let site): pending = resultElement(at: site, calls: evidence.calls)
            }
        }
        return nil
    }

    private func inputElement(at site: SourceSite, calls: CompiledCalls) -> Origin? {
        switch Operation(at: site, calls: calls) {
        case .transform, .preserveElements:
            switch calls.receiverType(at: site) {
            case "s:SD": return .known(.dictionaryEntry)
            case "s:s18EnumeratedSequenceV": return .known(.enumeratedElement)
            case "s:Sa": return sequenceInputs[site]
            default: return nil
            }
        case .forEachView: return sequenceInputs[site]
        default: return nil
        }
    }

    private func resultElement(at site: SourceSite, calls: CompiledCalls) -> Origin? {
        switch Operation(at: site, calls: calls) {
        case .enumerate: return .known(.enumeratedElement)
        case .preserveElements: return .inputElement(site)
        case .array: return sequenceInputs[site]
        default: return nil
        }
    }

    private static func binding(at site: SourceSite, in origins: [SourceSite: Origin], using evidence: SemanticEvidence) -> Origin? {
        guard let symbols = evidence.bindings[site], symbols.count == 1, let usr = symbols.first,
              evidence.repeatedDefinitions[usr] == nil, let declaration = evidence.declarations[usr] else { return nil }
        return origins[declaration.definition]
    }

    /// Restrict type propagation to compiler identities with known semantics.
    /// User-defined overloads with the same method name are not evidence.
    private enum Operation {
        case transform, preserveElements, enumerate, array, forEachView

        init?(at site: SourceSite, calls: CompiledCalls) {
            guard let targets = calls.targets(of: .named(site)), targets.count == 1, let target = targets.first else { return nil }
            switch target {
            case .function(let usr):
                if usr.hasPrefix("s:STsE10enumerated") { self = .enumerate }
                else if usr.hasPrefix("s:STsE6sorted") || usr.hasPrefix("s:STsE6filter") { self = .preserveElements }
                else if usr.hasPrefix("s:STsE3map") || usr.hasPrefix("s:SlsE3map")
                        || usr.hasPrefix("s:STsE7forEach") || usr.hasPrefix("s:STsE10compactMap") { self = .transform }
                else { return nil }
            case .initializer(let usr):
                if usr.hasPrefix("s:SaySayxGqd__c") { self = .array }
                else if usr.hasPrefix("s:7SwiftUI7ForEachV_2id") { self = .forEachView }
                else { return nil }
            }
        }
    }

    private struct Context {
        let file: String
        let locations: SourceLocationConverter

        func site(_ token: TokenSyntax) -> SourceSite {
            let point = locations.location(for: token.positionAfterSkippingLeadingTrivia)
            let location = SourceSite(file: file, line: point.line, column: point.column)
            return location
        }

        func inferredConstant(_ pattern: IdentifierPatternSyntax) -> Origin? {
            guard let binding = pattern.parent?.as(PatternBindingSyntax.self),
                  binding.typeAnnotation == nil, binding.accessorBlock == nil,
                  let variable = binding.parent?.parent?.as(VariableDeclSyntax.self),
                  variable.bindingSpecifier.tokenKind == .keyword(.let), variable.attributes.isEmpty,
                  let value = binding.initializer?.value else { return nil }
            return elements(of: value)
        }

        func input(of call: FunctionCallExprSyntax) -> Origin? {
            let receiver = call.calledExpression.as(MemberAccessExprSyntax.self)?.base
            guard let input = receiver ?? call.arguments.first?.expression else { return nil }
            return elements(of: input)
        }

        func elements(of expression: ExprSyntax) -> Origin? {
            if let reference = expression.as(DeclReferenceExprSyntax.self) { return .collection(site(reference.baseName)) }
            guard let call = expression.as(FunctionCallExprSyntax.self),
                  let name = ArgumentCallee.calleeName(call.calledExpression) else { return nil }
            return .resultElement(site(name))
        }

        func projectedValue(at token: TokenSyntax) -> Origin? {
            if let member = token.parent?.parent?.as(MemberAccessExprSyntax.self), member.declName.baseName == token {
                if let base = member.base?.as(MemberAccessExprSyntax.self) { return .property(site(base.declName.baseName)) }
                guard let base = member.base?.as(DeclReferenceExprSyntax.self)?.baseName else { return nil }
                if base.text == "$0" || base.text == "$1" { return closureInput(of: base) }
                return .parameter(site(base))
            }
            return keyPathInput(at: token)
        }

        func closureInput(of token: TokenSyntax) -> Origin? {
            var ancestor = token.parent
            while let node = ancestor, !node.is(ClosureExprSyntax.self) { ancestor = node.parent }
            guard let closure = ancestor?.as(ClosureExprSyntax.self) else { return nil }
            // Destructuring a tuple into several closure parameters gives each
            // parameter a component, rather than the tuple itself.
            if let clause = closure.signature?.parameterClause {
                guard case .simpleInput(let parameters) = clause, parameters.count == 1,
                      parameters.first?.name == token else { return nil }
            }
            let argument = closure.parent?.as(LabeledExprSyntax.self)
            let call = closure.parent?.as(FunctionCallExprSyntax.self) ?? argument?.parent?.parent?.as(FunctionCallExprSyntax.self)
            guard let method = call?.calledExpression.as(MemberAccessExprSyntax.self) else { return nil }
            let input = Origin.inputElement(site(method.declName.baseName))
            return input
        }

        /// Only the first component reads the sequence element. In \.value.name
        /// the second lookup belongs to the value stored in the tuple.
        func keyPathInput(at token: TokenSyntax) -> Origin? {
            guard let property = token.parent?.parent?.as(KeyPathPropertyComponentSyntax.self),
                  let component = property.parent?.as(KeyPathComponentSyntax.self),
                  let path = component.parent?.parent?.as(KeyPathExprSyntax.self),
                  path.root == nil, component == path.components.first,
                  let argument = path.parent?.as(LabeledExprSyntax.self),
                  let call = argument.parent?.parent?.as(FunctionCallExprSyntax.self),
                  let name = ArgumentCallee.calleeName(call.calledExpression) else { return nil }
            return .inputElement(site(name))
        }
    }
}
