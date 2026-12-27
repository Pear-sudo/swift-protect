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
            // In a macro declaration, #externalMacro names the plug-in.
            // Its argument labels cannot refer to stored properties.
            if let definition = owner?.as(MacroExpansionExprSyntax.self),
               definition.parent?.parent?.is(MacroDeclSyntax.self) == true,
               MacroImplementation.pluginModule(of: definition) != nil { return .otherSyntax }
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

    /// The same protocol extension method can be called on unrelated types.
    /// Keep its receiver with the call until all compilations have been compared.
    struct Reference: Hashable {
        let target: Target
        let receiver: String?
    }

    /// Some callers only need the set of possible callees. Inferring the
    /// element of a collection also requires agreement on the receiver.
    private enum Resolution {
        case unanimous(Reference)
        case targetsOnly(Set<Target>)

        var targets: Set<Target> {
            switch self {
            case .unanimous(let reference): [reference.target]
            case .targetsOnly(let targets): targets
            }
        }
    }

    private var resolutions: [SourceSite: Resolution] = [:]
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

    static func reference(from occurrence: borrowing IndexStoreOccurrence) -> Reference? {
        guard let target = target(of: occurrence) else { return nil }
        var receivers = Set<String>()
        if occurrence.roles.contains(.receivedBy) {
            occurrence.relations.forEach { relation in
                if relation.roles.contains(.receivedBy) { receivers.insert(relation.symbol.usr.string) }
                return .continue
            }
        }
        let reference = Reference(target: target, receiver: receivers.count == 1 ? receivers.first : nil)
        return reference
    }

    private static func target(of occurrence: borrowing IndexStoreOccurrence) -> Target? {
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
    mutating func recordCalls(_ compilations: [[SourceSite: Set<Reference>]], modules: [String],
                              conditionalRegions: [SourceExtent]) {
        let sites = Set(compilations.flatMap(\.keys))
        let requiredModules = Set(modules)
        for site in sites {
            let resolved = zip(modules, compilations).filter { $0.1[site] != nil }
            if resolved.count < compilations.count {
                guard Set(resolved.map(\.0)) == requiredModules,
                      conditionalRegions.contains(where: { $0.contains(site) }) else { continue }
            }
            let references = Set(resolved.flatMap { $0.1[site] ?? [] })
            if resolved.count == compilations.count, references.count == 1, let reference = references.first {
                resolutions[site] = .unanimous(reference)
            } else {
                resolutions[site] = .targetsOnly(Set(references.map(\.target)))
            }
        }
    }

    func unanimousReference(at site: SourceSite) -> Reference? {
        guard case .unanimous(let reference) = resolutions[site] else { return nil }
        return reference
    }

    mutating func recordEquivalentCall(at copy: SourceSite, to original: SourceSite) {
        guard let resolution = resolutions[original] else { return }
        resolutions[copy] = .targetsOnly(resolution.targets)
    }

    /// Only a unanimous compiler binding can select a library API or an annotated parameter.
    func identity(of call: FunctionCallExprSyntax, file: String, locations: SourceLocationConverter) -> String? {
        guard let name = ArgumentCallee.calleeName(call.calledExpression) else { return nil }
        let position = locations.location(for: name.positionAfterSkippingLeadingTrivia)
        let site = SourceSite(file: file, line: position.line, column: position.column)
        guard let matches = resolutions[site]?.targets, matches.count == 1, let target = matches.first else { return nil }
        switch target {
        case .function(let usr), .initializer(let usr): return usr
        }
    }

    func targets(of callee: ArgumentCallee) -> Set<Target>? {
        switch callee {
        case .unknown: return nil
        case .otherSyntax: return []
        case .named(let site): return resolutions[site]?.targets
        }
    }
}
