import IndexStore
import SwiftSyntax

/// An unindexed label can follow a stored property only when its call can select the property's initializer.
enum ArgumentCallee {
    case named(SourceSite)
    case otherSyntax
    case unknown

    static func resolve(for label: TokenSyntax, file: String, locations: SourceLocationConverter) -> Self {
        let owner = label.parent?.parent?.parent
        let name: TokenSyntax?
        if let call = owner?.as(FunctionCallExprSyntax.self) {
            name = calleeName(call.calledExpression)
        } else if let subscriptCall = owner?.as(SubscriptCallExprSyntax.self) {
            name = subscriptCall.leftSquare
        } else if let attribute = owner?.as(AttributeSyntax.self) {
            name = attribute.attributeName.lastToken(viewMode: .sourceAccurate)
        } else if let expansion = owner?.asProtocol((any FreestandingMacroExpansionSyntax).self) {
            name = expansion.macroName
        } else if let reference = owner?.as(DeclReferenceExprSyntax.self) {
            name = reference.baseName
        } else if let reference = owner?.parent?.as(DeclReferenceExprSyntax.self) {
            name = reference.baseName
        } else if owner?.is(TupleExprSyntax.self) == true {
            return .otherSyntax
        } else {
            return .unknown
        }
        guard let name else { return .unknown }
        let position = locations.location(for: name.positionAfterSkippingLeadingTrivia)
        return .named(SourceSite(file: file, line: position.line, column: position.column))
    }

    static func calleeName(_ expression: ExprSyntax) -> TokenSyntax? {
        if let reference = expression.as(DeclReferenceExprSyntax.self) { return reference.baseName }
        if let member = expression.as(MemberAccessExprSyntax.self) { return member.declName.baseName }
        if let generic = expression.as(GenericSpecializationExprSyntax.self) { return calleeName(generic.expression) }
        if let array = expression.as(ArrayExprSyntax.self) { return array.leftSquare }
        if let dictionary = expression.as(DictionaryExprSyntax.self) { return dictionary.leftSquare }
        return nil
    }
}

struct CompiledCalls {
    enum Target: Hashable { case initializer(String), function(String) }

    private var targets: [SourceSite: Set<Target>] = [:]
    private(set) var declarations: [String: Set<SourceSite>] = [:]

    /// A preserved initializer still accepts annotated arguments. Index its
    /// declaration independently of whether Swift permits renaming its labels.
    mutating func recordDefinition(_ occurrence: borrowing IndexStoreOccurrence, at site: SourceSite) {
        guard !occurrence.roles.contains(.implicit) else { return }
        switch occurrence.symbol.kind {
        case .constructor, .function, .instanceMethod, .staticMethod, .classMethod:
            declarations[occurrence.symbol.usr.string, default: []].insert(site)
        default: break
        }
    }

    static func target(of occurrence: borrowing IndexStoreOccurrence) -> Target? {
        guard occurrence.roles.contains(.reference), !occurrence.roles.contains(.implicit) else { return nil }
        if occurrence.symbol.subKind == .swiftSubscript { return .function(occurrence.symbol.usr.string) }
        guard occurrence.symbol.subKind == .none else { return nil }
        switch occurrence.symbol.kind {
        case .constructor: return .initializer(occurrence.symbol.usr.string)
        case .function, .instanceMethod, .staticMethod, .classMethod, .enumConstant, .macro: return .function(occurrence.symbol.usr.string)
        default: return nil
        }
    }

    /// Different configurations can activate different clauses of the same file.
    /// Each consuming module must still supply a binding for a shared call.
    mutating func recordCalls(_ compilations: [[SourceSite: Set<Target>]], modules: [String],
                              conditionalRegions: [SourceExtent]) {
        let sites = Set(compilations.flatMap(\.keys))
        let requiredModules = Set(modules)
        for site in sites {
            let resolved = zip(modules, compilations).filter { $0.1[site] != nil }
            if resolved.count < compilations.count {
                guard Set(resolved.map(\.0)) == requiredModules,
                      conditionalRegions.contains(where: { $0.contains(site) }) else { continue }
            }
            targets[site] = Set(resolved.flatMap { $0.1[site] ?? [] })
        }
    }

    mutating func recordEquivalentCall(at copy: SourceSite, to original: SourceSite) {
        targets[copy] = targets[original]
    }

    /// Only a unanimous compiler binding can select a library API or an annotated parameter.
    func identity(of call: FunctionCallExprSyntax, file: String, locations: SourceLocationConverter) -> String? {
        guard let name = ArgumentCallee.calleeName(call.calledExpression) else { return nil }
        let position = locations.location(for: name.positionAfterSkippingLeadingTrivia)
        let site = SourceSite(file: file, line: position.line, column: position.column)
        guard let matches = targets[site], matches.count == 1, let target = matches.first else { return nil }
        switch target {
        case .function(let usr), .initializer(let usr): return usr
        }
    }

    func targets(of callee: ArgumentCallee) -> Set<Target>? {
        switch callee {
        case .unknown: return nil
        case .otherSyntax: return []
        case .named(let site): return targets[site]
        }
    }
}
