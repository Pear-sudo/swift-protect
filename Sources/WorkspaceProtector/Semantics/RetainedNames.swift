import Foundation
import SwiftParser
import SwiftSyntax

/// The same token can declare a local parameter and a caller-visible argument label.
struct AuthoredName: Equatable {
    var spelling: String
    let kind: String
    let isLabel: Bool

    static func collect(at token: TokenSyntax, declaration: DeclarationName?) -> [Self] {
        guard let parent = token.parent, token.text != "_" else { return [] }
        let spelling = token.text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
        var names: [Self] = []
        if let parameter = parent.as(FunctionParameterSyntax.self), parameter.firstName == token,
           parameter.secondName != nil || declaration == .parameterKeepingLabel {
            let owner = parameter.parent?.parent?.parent
            let kind: String
            if owner?.is(InitializerDeclSyntax.self) == true || owner?.parent?.is(InitializerDeclSyntax.self) == true { kind = "initializer label" }
            else if owner?.is(SubscriptDeclSyntax.self) == true { kind = "subscript label" }
            else if owner?.parent?.is(MacroDeclSyntax.self) == true { kind = "macro argument label" }
            else { kind = "argument label" }
            names.append(Self(spelling: spelling, kind: kind, isLabel: true))
        } else if let parameter = parent.as(EnumCaseParameterSyntax.self), parameter.firstName == token {
            names.append(Self(spelling: spelling, kind: "enum payload label", isLabel: true))
        } else if let element = parent.as(TupleTypeElementSyntax.self), element.firstName == token {
            names.append(Self(spelling: spelling, kind: "tuple label", isLabel: true))
        }
        let isNamedDeclaration = parent.asProtocol((any NamedDeclSyntax).self)?.name == token
        if declaration != nil || isNamedDeclaration {
            let kind = String(describing: parent.kind)
            names.append(Self(spelling: spelling, kind: kind, isLabel: false))
        }
        return names
    }

    static func read(in source: String) -> [Self] {
        let tree = Parser.parse(source: source)
        let names = tree.tokens(viewMode: .sourceAccurate).flatMap { token in
            collect(at: token, declaration: DeclarationPolicy.name(at: token))
        }
        return names
    }
}

struct RetainedNameReport: Encodable {
    struct Row: Encodable {
        enum Category: String, Encodable { case indexed, sourceOnly, label }
        let category: Category
        let name: String
        let kind: String
        let modules: [String]
        let file: String
        let line: Int
        let column: Int
        let reason: String
        let usr: String?
        let blockingReferences: [String]?
    }

    let version = 1
    let names: [Row]

    static func collect(in root: URL, source: SourceCatalog, evidence: SemanticEvidence, plan: RenamePlan) throws -> Self {
        let prefix = root.canonical.path + "/"
        func row(_ category: Row.Category, name: String, kind: String, modules: [String], site: SourceSite,
                 reason: String, usr: String? = nil, references: Set<SourceSite> = []) throws -> Row {
            guard site.file.hasPrefix(prefix) else { throw Failure("Name outside the staged source: \(site.file)") }
            let file = String(site.file.dropFirst(prefix.count))
            let locations = try references.sorted { ($0.file, $0.line, $0.column) < ($1.file, $1.line, $1.column) }.map { use in
                guard use.file.hasPrefix(prefix) else { throw Failure("Reference outside the staged source: \(use.file)") }
                return "\(use.file.dropFirst(prefix.count)):\(use.line):\(use.column)"
            }
            let row = Row(category: category, name: name, kind: kind, modules: modules, file: file,
                          line: site.line, column: site.column, reason: reason, usr: usr,
                          blockingReferences: locations.isEmpty ? nil : locations)
            return row
        }

        var rows: [Row] = []
        for (usr, retention) in plan.retained {
            guard let declaration = evidence.declarations[usr] else { throw Failure("Missing retained declaration: \(usr)") }
            rows.append(try row(.indexed, name: declaration.spelling, kind: declaration.kind, modules: [declaration.module],
                                site: declaration.definition, reason: retention.reason, usr: usr, references: retention.references))
        }

        let indexedSites = Set(evidence.declarations.values.map(\.definition))
        let repeatedSites = Set(evidence.repeatedDefinitions.values.joined())
        for (site, authoredNames) in source.authoredNames {
            let modules = (evidence.modulesByPath[site.file] ?? []).sorted()
            let outsideReason = evidence.nonProductSources.contains(site.file) ? "non-product source" : "file outside indexed modules"
            for name in authoredNames {
                if name.isLabel {
                    if plan.labelNames[site] != nil { continue }
                    let reason: String
                    if modules.isEmpty { reason = outsideReason }
                    else if evidence.generatedArgumentLabels.contains(site) { reason = "argument label in a macro expansion" }
                    else if name.kind != "argument label" { reason = name.kind }
                    else { reason = "function signature or parameter retained" }
                    rows.append(try row(.label, name: name.spelling, kind: name.kind, modules: modules, site: site, reason: reason))
                } else if !indexedSites.contains(site), plan.edits[site] == nil {
                    let reason: String
                    if modules.isEmpty { reason = outsideReason }
                    else if repeatedSites.contains(site) { reason = "additional definition of one compiler identity" }
                    else if name.kind == "macroDecl" { reason = "macro declaration and invocation name" }
                    else if name.kind == "associatedTypeDecl" { reason = "associated type witness not linked" }
                    else { reason = "no editable indexed declaration" }
                    rows.append(try row(.sourceOnly, name: name.spelling, kind: name.kind, modules: modules,
                                        site: site, reason: reason))
                }
            }
        }
        rows.sort {
            ($0.file, $0.line, $0.column, $0.category.rawValue, $0.usr ?? "") <
            ($1.file, $1.line, $1.column, $1.category.rawValue, $1.usr ?? "")
        }
        let report = Self(names: rows)
        return report
    }
}
