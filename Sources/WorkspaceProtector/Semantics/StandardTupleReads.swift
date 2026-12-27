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
        case call(SourceSite, ElementUse)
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
        let context = SourceContext(file: site.file, locations: locations)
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
            case .call(let site, let use):
                let operation = SequenceOperation.resolve(at: site, input: sequenceInputs[site], using: evidence)
                pending = operation?.origin(for: use)
            }
        }
        return nil
    }

    private static func binding(at site: SourceSite, in origins: [SourceSite: Origin], using evidence: SemanticEvidence) -> Origin? {
        guard let symbols = evidence.bindings[site], symbols.count == 1, let usr = symbols.first,
              evidence.repeatedDefinitions[usr] == nil, let declaration = evidence.declarations[usr] else { return nil }
        return origins[declaration.definition]
    }

    private enum ElementUse: Hashable {
        case closure(parameters: Int)
        case result
    }

    /// The number of parameters matters. In sorted { a, b in ... }, both
    /// parameters are whole elements. In map { a, b in ... }, neither is.
    private enum SequenceOperation {
        case consume(Origin)
        case sort(Origin)
        case filter(Origin)
        case produce(Origin)

        func origin(for use: ElementUse) -> Origin? {
            switch (self, use) {
            case (.consume(let element), .closure(1)), (.filter(let element), .closure(1)),
                 (.sort(let element), .closure(2)):
                return element
            case (.filter(let element), .result), (.sort(let element), .result), (.produce(let element), .result):
                return element
            default: return nil
            }
        }

        /// Match compiler identities, since a project can supply an unrelated
        /// overload with the same spelling.
        static func resolve(at site: SourceSite, input: Origin?, using evidence: SemanticEvidence) -> Self? {
            guard let reference = evidence.calls.unanimousReference(at: site) else { return nil }
            switch reference.target {
            case .initializer(let usr):
                if evidence.bindings[site] == ["s:SD"] { return .produce(.known(.dictionaryEntry)) }
                guard let input else { return nil }
                if usr.hasPrefix("s:SaySayxGqd__c") { return .produce(input) }
                if usr.hasPrefix("s:7SwiftUI7ForEachV_2id") { return .consume(input) }
            case .function(let usr):
                if usr.hasPrefix("s:STsE10enumerated") { return .produce(.known(.enumeratedElement)) }
                // Dictionary implements filter directly, so there is no
                // protocol extension receiver in its index record.
                if usr.hasPrefix("s:SD6filterySD") { return .filter(.known(.dictionaryEntry)) }
                guard let element = receiverElement(reference.receiver, input: input) else { return nil }
                if usr.hasPrefix("s:STsE6sorted") { return .sort(element) }
                if usr.hasPrefix("s:STsE6filter") || usr.hasPrefix("s:s14_ArrayProtocolPsE6filter") { return .filter(element) }
                if usr.hasPrefix("s:STsE3map") || usr.hasPrefix("s:SlsE3map")
                    || usr.hasPrefix("s:STsE7forEach") || usr.hasPrefix("s:STsE10compactMap") { return .consume(element) }
            }
            return nil
        }

        private static func receiverElement(_ receiver: String?, input: Origin?) -> Origin? {
            switch receiver {
            case "s:SD": .known(.dictionaryEntry)
            case "s:s18EnumeratedSequenceV": .known(.enumeratedElement)
            case "s:Sa": input
            default: nil
            }
        }
    }

    private struct SourceContext {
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

        private func elements(of expression: ExprSyntax) -> Origin? {
            if let reference = expression.as(DeclReferenceExprSyntax.self) { return .collection(site(reference.baseName)) }
            guard let call = expression.as(FunctionCallExprSyntax.self),
                  let name = ArgumentCallee.calleeName(call.calledExpression) else { return nil }
            return .call(site(name), .result)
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
            guard let closure = enclosingClosure(of: token) else { return nil }
            let argument = closure.parent?.as(LabeledExprSyntax.self)
            let call = closure.parent?.as(FunctionCallExprSyntax.self) ?? argument?.parent?.parent?.as(FunctionCallExprSyntax.self)
            guard let call, let name = ArgumentCallee.calleeName(call.calledExpression),
                  let count = parameterCount(of: closure, containing: token) else { return nil }
            let input = Origin.call(site(name), .closure(parameters: count))
            return input
        }

        private func enclosingClosure(of token: TokenSyntax) -> ClosureExprSyntax? {
            var ancestor = token.parent
            while let node = ancestor, !node.is(ClosureExprSyntax.self) { ancestor = node.parent }
            return ancestor?.as(ClosureExprSyntax.self)
        }

        private func parameterCount(of closure: ClosureExprSyntax, containing token: TokenSyntax) -> Int? {
            if let clause = closure.signature?.parameterClause {
                guard case .simpleInput(let parameters) = clause,
                      parameters.contains(where: { $0.name == token }) else { return nil }
                return parameters.count
            }
            let usesSecondParameter = closure.statements.tokens(viewMode: .sourceAccurate).contains {
                $0.text == "$1" && enclosingClosure(of: $0) == closure
            }
            return usesSecondParameter ? 2 : 1
        }

        /// Only the first component reads the sequence element. In \.value.name
        /// the second lookup belongs to the value stored in the tuple.
        private func keyPathInput(at token: TokenSyntax) -> Origin? {
            guard let property = token.parent?.parent?.as(KeyPathPropertyComponentSyntax.self),
                  let component = property.parent?.as(KeyPathComponentSyntax.self),
                  let path = component.parent?.parent?.as(KeyPathExprSyntax.self),
                  path.root == nil, component == path.components.first,
                  let argument = path.parent?.as(LabeledExprSyntax.self),
                  let call = argument.parent?.parent?.as(FunctionCallExprSyntax.self),
                  let name = ArgumentCallee.calleeName(call.calledExpression) else { return nil }
            return .call(site(name), .closure(parameters: 1))
        }
    }
}
