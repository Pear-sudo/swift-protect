import SwiftParser
import SwiftSyntax

/// Swift's attached-peer declaration describes how an expansion derives a name from its host.
enum PeerAffix: Hashable {
    case prefix(String)
    case suffix(String)

    func applying(to name: String) -> String {
        switch self {
        case .prefix(let prefix): prefix + name
        case .suffix(let suffix): name + suffix
        }
    }
}

struct MacroPeerNames {
    struct Attachment {
        let name: String
        let site: SourceSite
    }

    private var declaredAffixes: [String: Set<PeerAffix>] = [:]
    private var attachments: [SourceSite: [Attachment]] = [:]

    mutating func collect(_ token: TokenSyntax, at site: SourceSite, locations: SourceLocationConverter) {
        guard let parent = token.parent else { return }
        if let macro = parent.as(MacroDeclSyntax.self), macro.name == token {
            for attribute in macro.attributes.compactMap({ $0.as(AttributeSyntax.self) }) {
                guard attribute.attributeName.trimmedDescription == "attached",
                      let arguments = attribute.arguments?.as(LabeledExprListSyntax.self),
                      arguments.first?.expression.trimmedDescription == "peer" else { continue }
                for argument in arguments.dropFirst() {
                    if let affix = Self.peerAffix(argument.expression) { declaredAffixes[token.text, default: []].insert(affix) }
                }
            }
        }
        guard let declaration = parent.asProtocol((any NamedDeclSyntax).self), declaration.name == token,
              let annotated = parent.asProtocol((any WithAttributesSyntax).self) else { return }
        for attribute in annotated.attributes.compactMap({ $0.as(AttributeSyntax.self) }) {
            let name = attribute.attributeName.trimmedDescription.split(separator: ".").last.map(String.init) ?? ""
            let location = locations.location(for: attribute.atSign.positionAfterSkippingLeadingTrivia)
            let anchor = SourceSite(file: site.file, line: location.line, column: location.column)
            attachments[site, default: []].append(Attachment(name: name, site: anchor))
        }
    }

    func peers(of definition: SourceSite) -> [(SourceSite, PeerAffix)] {
        let peers = (attachments[definition] ?? []).flatMap { attachment in
            (declaredAffixes[attachment.name] ?? []).map { (attachment.site, $0) }
        }
        return peers
    }

    private static func peerAffix(_ expression: ExprSyntax) -> PeerAffix? {
        guard let call = expression.as(FunctionCallExprSyntax.self),
              let affix = call.arguments.first?.expression.trimmedDescription else { return nil }
        switch call.calledExpression.trimmedDescription {
        case "prefixed": return .prefix(affix)
        case "suffixed": return .suffix(affix)
        default: return nil
        }
    }
}

/// A static `#externalMacro` lookup names its plug-in type by module and unqualified name.
struct MacroImplementation: Hashable {
    let module: String
    let name: String

    init?(typeName token: TokenSyntax) {
        guard let literal = token.parent?.parent?.parent?.as(StringLiteralExprSyntax.self),
              let argument = literal.parent?.as(LabeledExprSyntax.self), argument.label?.text == "type",
              let macro = argument.parent?.parent?.as(MacroExpansionExprSyntax.self),
              let module = Self.pluginModule(of: macro),
              literal.representedLiteralValue == token.text, !token.text.contains(".") else { return nil }
        self.module = module
        name = token.text
    }

    init(declaration: IndexedDeclaration) {
        module = declaration.module
        name = declaration.spelling
    }

    static func pluginModule(of macro: MacroExpansionExprSyntax) -> String? {
        guard macro.macroName.text == "externalMacro",
              let argument = macro.arguments.first(where: { $0.label?.text == "module" }) else { return nil }
        let module = argument.expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue
        return module
    }
}
