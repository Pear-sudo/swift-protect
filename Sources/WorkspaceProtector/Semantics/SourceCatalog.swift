import CryptoKit
import Foundation
import SwiftParser
import SwiftSyntax

struct SourceSite: Hashable {
    let file: String
    let line: Int
    let column: Int
}

/// UTF-8 offsets refer to the exact bytes supplied to the indexing build.
struct SourceCatalog {
    private struct ParsedFile {
        let bytes: Data
        var offsets: [SourceSite: Range<Int>] = [:]
    }

    private var files: [String: ParsedFile] = [:]
    private(set) var spellings: [String: Set<SourceSite>] = [:]
    private(set) var possibleReferences: [String: Set<SourceSite>] = [:]
    private(set) var referenceForms: [SourceSite: ReferenceForm] = [:]
    private(set) var memberLookup = MemberLookup()
    private(set) var lexicalBindings = LexicalBindings()
    private(set) var qualifiedTypes: [SourceSite: SourceSite] = [:]
    private(set) var compilerCalls: Set<SourceSite> = []
    private(set) var valueProjections: Set<SourceSite> = []
    private(set) var primaryAssociatedTypes: [SourceSite: SourceSite] = [:]
    private(set) var directResultTypes: Set<SourceSite> = []
    private(set) var declarations: [SourceSite: DeclarationName] = [:]
    private(set) var authoredNames: [SourceSite: [AuthoredName]] = [:]
    private(set) var functionsKeepingBaseName: Set<SourceSite> = []
    private(set) var macroUses: [String: Set<SourceSite>] = [:]
    private(set) var explicitBases: [SourceSite: SourceSite] = [:]
    private(set) var macroImplementations: [SourceSite: MacroImplementation] = [:]
    private(set) var runtimeNames: Set<String>
    private(set) var calls = SourceCalls()
    private(set) var tupleResults = TupleResultLabels()
    private(set) var fileScopedDeclarations: Set<SourceSite> = []
    private(set) var callableScopes: [SourceSite: SourceExtent] = [:]
    private(set) var fieldsInFileScopedTypes: Set<SourceSite> = []
    private(set) var possibleGeneratedStorage: Set<SourceSite> = []
    private(set) var projectedReferences: [SourceSite: ProjectedReference] = [:]
    private(set) var shorthandSites: [String: Set<SourceSite>] = [:]
    private(set) var regeneratedSites: Set<SourceSite> = []
    private(set) var annotatedDeclarations: [SourceSite: SourceExtent] = [:]
    private(set) var freestandingMacros: [SourceSite: SourceExtent] = [:]
    private(set) var sourceTextSites: Set<SourceSite> = []
    private(set) var repeatedCalls = RepeatedConditionalCalls()
    private(set) var conditionalRegions: [String: [SourceExtent]] = [:]
    private(set) var packageManifests: Set<String> = []
    private(set) var unparsedFiles: Set<String> = []
    private(set) var macroPeers = MacroPeerNames()
    private(set) var macroIdentifiers: MacroIdentifiers
    private(set) var strictCandidates: Set<SourceSite>?
    private let literalNames: ReleasePolicy.LiteralNames

    /// Dynamic class lookups must be annotated before the planner can rely on
    /// ordinary Swift bindings, Interface Builder and principal-class resources.
    var canRenameImplicitObjectiveCClasses: Bool {
        strictCandidates == nil && literalNames == .annotatedContracts
    }

    init(files urls: [URL], resourceNames: Set<String> = [], sourceTextMacros: Set<String> = [],
         macroGeneratedNames: [String: Set<String>] = [:],
         literalNames: ReleasePolicy.LiteralNames = .conservative,
         binaryCheck: ReleasePolicy.BinaryCheck = .linkedIdentities) throws {
        runtimeNames = resourceNames
        macroIdentifiers = MacroIdentifiers(selected: macroGeneratedNames,
                                            acceptsInputs: literalNames == .annotatedContracts && binaryCheck == .linkedIdentities)
        self.literalNames = literalNames
        strictCandidates = binaryCheck == .originalSpellings ? [] : nil
        for url in urls { try collectSource(at: url, sourceTextMacros: sourceTextMacros) }
    }

    private mutating func collectSource(at url: URL, sourceTextMacros: Set<String>) throws {
        let path = url.canonical.path
        let bytes = try Data(contentsOf: url)
        guard let source = String(data: bytes, encoding: .utf8) else { throw Failure("Invalid UTF-8: \(path)") }
        let tree = Parser.parse(source: source)
        if url.lastPathComponent == "Package.swift", source.hasPrefix("// swift-tools-version:"),
           tree.statements.contains(where: { $0.item.as(ImportDeclSyntax.self)?.path.first?.name.text == "PackageDescription" }) {
            packageManifests.insert(path)
        }
        let isEditable = !tree.hasError
        if !isEditable { unparsedFiles.insert(path) }
        let converter = SourceLocationConverter(fileName: path, tree: tree)
        let reservesMacroLiterals = literalNames == .conservative && source.contains("import SwiftSyntax")
        var file = ParsedFile(bytes: bytes)
        for token in tree.tokens(viewMode: .sourceAccurate) {
            if token.tokenKind == .poundIf, let region = token.parent?.as(IfConfigClauseSyntax.self)?.parent?.parent {
                conditionalRegions[path, default: []].append(SourceExtent(region, locations: converter))
                if let conditional = region.as(IfConfigDeclSyntax.self) {
                    repeatedCalls.collect(conditional, file: path, locations: converter)
                }
            }
            memberLookup.collect(token, file: path, locations: converter)
            let position = token.positionAfterSkippingLeadingTrivia
            let location = converter.location(for: position)
            let site = SourceSite(file: path, line: location.line, column: location.column)
            if token.tokenKind == .atSign || token.tokenKind == .pound || token.text == "Self" {
                collectExpansion(token, at: site, locations: converter, sourceTextMacros: sourceTextMacros)
                continue
            }
            if case .stringSegment = token.tokenKind {
                if isEditable, strictCandidates == nil, literalNames == .annotatedContracts,
                   let implementation = MacroImplementation(typeName: token) {
                    macroImplementations[site] = implementation
                    file.offsets[site] = position.utf8Offset..<token.endPositionBeforeTrailingTrivia.utf8Offset
                } else if isEditable, macroIdentifiers.collectIdentifier(token, at: site) {
                    file.offsets[site] = position.utf8Offset..<token.endPositionBeforeTrailingTrivia.utf8Offset
                } else {
                    collectRuntimeNames(in: token, reservesMacroLiterals: reservesMacroLiterals)
                }
                continue
            }
            if strictCandidates == nil { collectLookupContext(token, at: site, locations: converter) }
            let declarationName = DeclarationPolicy.name(at: token)
            let names = AuthoredName.collect(at: token, declaration: declarationName)
            if !names.isEmpty { authoredNames[site] = names }
            let isArgumentLabel = calls.collect(token, at: site, locations: converter)
            if strictCandidates == nil { tupleResults.collect(token, at: site, locations: converter) }
            let spelling = token.text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            let isLabelToken = isArgumentLabel || names.contains(where: \.isLabel)
            if token.parent?.as(MacroExpansionExprSyntax.self)?.macroName == token
                || token.parent?.as(MacroExpansionDeclSyntax.self)?.macroName == token
                || token.parent?.parent?.is(AttributeSyntax.self) == true {
                macroUses[spelling, default: []].insert(site)
            }
            if let member = token.parent?.parent?.as(MemberAccessExprSyntax.self), member.declName.baseName == token,
               let base = member.base?.as(DeclReferenceExprSyntax.self)?.baseName {
                let location = converter.location(for: base.positionAfterSkippingLeadingTrivia)
                explicitBases[site] = SourceSite(file: path, line: location.line, column: location.column)
            }
            guard Self.isIdentifier(token, allowsKeywordReferences: strictCandidates == nil)
                    || strictCandidates == nil && isLabelToken && token.text != "_" else { continue }
            macroPeers.collect(token, at: site, locations: converter)
            spellings[spelling, default: []].insert(site)
            if !isArgumentLabel && Self.couldReferenceDeclaration(token, declarationName: declarationName) {
                possibleReferences[spelling, default: []].insert(site)
                referenceForms[site] = ReferenceForm.of(token)
            }
            if let pattern = token.parent?.as(IdentifierPatternSyntax.self),
               let binding = pattern.parent?.as(OptionalBindingConditionSyntax.self), binding.initializer == nil {
                shorthandSites[spelling, default: []].insert(site)
            }
            guard isEditable, strictCandidates == nil || token.text == spelling else { continue }
            file.offsets[site] = position.utf8Offset..<token.endPositionBeforeTrailingTrivia.utf8Offset
            collectEditableName(token, declarationName: declarationName, at: site, locations: converter)
        }
        files[path] = file
    }

    private mutating func collectExpansion(_ token: TokenSyntax, at site: SourceSite,
                                           locations converter: SourceLocationConverter, sourceTextMacros: Set<String>) {
        regeneratedSites.insert(site)
        macroIdentifiers.collectInvocation(token, at: site, locations: converter)
        if token.tokenKind == .atSign, let declaration = token.parent?.parent?.parent,
           declaration.is(VariableDeclSyntax.self) || declaration.isProtocol((any DeclGroupSyntax).self) {
            annotatedDeclarations[site] = SourceExtent(declaration, locations: converter)
        }
        if token.tokenKind == .pound, let expansion = token.parent,
           expansion.is(MacroExpansionExprSyntax.self) || expansion.is(MacroExpansionDeclSyntax.self) {
            freestandingMacros[site] = SourceExtent(expansion, locations: converter)
        }
        if let macro = token.parent?.as(MacroExpansionExprSyntax.self), sourceTextMacros.contains(macro.macroName.text) {
            for argumentToken in macro.arguments.tokens(viewMode: .sourceAccurate) {
                let argument = converter.location(for: argumentToken.positionAfterSkippingLeadingTrivia)
                sourceTextSites.insert(SourceSite(file: site.file, line: argument.line, column: argument.column))
            }
        }
    }

    private mutating func collectLookupContext(_ token: TokenSyntax, at site: SourceSite,
                                               locations converter: SourceLocationConverter) {
        lexicalBindings.collect(token, at: site, locations: converter)
        if let member = token.parent?.as(MemberTypeSyntax.self), member.name == token,
           let base = member.baseType.as(IdentifierTypeSyntax.self)?.name {
            let location = converter.location(for: base.positionAfterSkippingLeadingTrivia)
            qualifiedTypes[site] = SourceSite(file: site.file, line: location.line, column: location.column)
        }
        if let primary = token.parent?.as(PrimaryAssociatedTypeSyntax.self),
           let owner = primary.parent?.parent?.parent?.as(ProtocolDeclSyntax.self) {
            let location = converter.location(for: owner.name.positionAfterSkippingLeadingTrivia)
            primaryAssociatedTypes[site] = SourceSite(file: site.file, line: location.line, column: location.column)
        }
        if token.parent?.parent?.is(KeyPathPropertyComponentSyntax.self) == true {
            valueProjections.insert(site)
        } else if let member = token.parent?.parent?.as(MemberAccessExprSyntax.self),
                  let sequence = member.parent?.parent?.as(SequenceExprSyntax.self),
                  sequence.elements.count == 3,
                  sequence.elements.dropFirst().first?.as(BinaryOperatorExprSyntax.self)?.operator.text == "<" {
            // A strict ordering comparison in a sort uses values, not bound methods.
            valueProjections.insert(site)
        }
        if token.text == "type", let call = token.parent?.parent?.as(FunctionCallExprSyntax.self),
           call.arguments.count == 1, call.arguments.first?.label?.text == "of" {
            compilerCalls.insert(site)
        }
    }

    private mutating func collectEditableName(_ token: TokenSyntax, declarationName: DeclarationName?,
                                              at site: SourceSite, locations converter: SourceLocationConverter) {
        if let macro = token.parent?.as(MacroDeclSyntax.self), macro.name == token {
            macroIdentifiers.collectDeclaration(macro, at: site, locations: converter)
        }
        if strictCandidates == nil, let projection = ProjectedReference(token: token, site: site) {
            projectedReferences[projection.propertyStart] = projection
        }
        if DeclarationPolicy.preservesOnlyFunctionName(at: token) {
            functionsKeepingBaseName.insert(site)
        }
        declarations[site] = declarationName
        if declarationName != nil, strictCandidates == nil, let result = AssociatedTypeInference.resultType(of: token) {
            let position = converter.location(for: result.positionAfterSkippingLeadingTrivia)
            directResultTypes.insert(SourceSite(file: site.file, line: position.line, column: position.column))
        }
        if declarationName != nil, let scope = DeclarationPolicy.enclosingCallable(of: token) {
            callableScopes[site] = SourceExtent(scope, locations: converter)
        }
        if declarationName != nil && DeclarationPolicy.mayGenerateStorage(for: token) {
            possibleGeneratedStorage.insert(site)
        }
        if declarationName != nil, DeclarationPolicy.isFileScoped(token.parent) {
            fileScopedDeclarations.insert(site)
        }
        if declarationName == .storedMemberwiseParameter, DeclarationPolicy.hasFileScopedMemberwiseInitializer(token) {
            fieldsInFileScopedTypes.insert(site)
        }
        if strictCandidates != nil && StrictSpellingPolicy.accepts(token) { strictCandidates?.insert(site) }
    }

    private static func isIdentifier(_ token: TokenSyntax, allowsKeywordReferences: Bool) -> Bool {
        if case .identifier = token.tokenKind { return true }
        guard allowsKeywordReferences, case .keyword = token.tokenKind else { return false }
        return token.parent?.as(DeclReferenceExprSyntax.self)?.baseName == token
    }

    private static func couldReferenceDeclaration(_ token: TokenSyntax, declarationName: DeclarationName?) -> Bool {
        guard let parent = token.parent else { return false }
        if let parameter = parent.as(FunctionParameterSyntax.self) { return parameter.secondName != token && parameter.firstName != token }
        if parent.is(DeclNameArgumentSyntax.self) || parent.is(TupleTypeElementSyntax.self) || parent.is(EnumCaseParameterSyntax.self) {
            return false
        }
        if parent.is(DeclModifierDetailSyntax.self) || parent.is(DeclModifierSyntax.self) { return false }
        if parent.as(MacroExpansionExprSyntax.self)?.macroName == token || parent.as(MacroExpansionDeclSyntax.self)?.macroName == token {
            return false
        }
        if parent.asProtocol((any NamedDeclSyntax).self)?.name == token { return false }
        // A shorthand conditional binding also reads the previously visible declaration.
        if let binding = parent.parent?.as(OptionalBindingConditionSyntax.self), binding.initializer == nil { return true }
        return declarationName == nil
    }

    private mutating func collectRuntimeNames(in token: TokenSyntax, reservesMacroLiterals: Bool) {
        let segment = token.text
        let words = segment.split { !$0.isLetter && !$0.isNumber && $0 != "_" }
        if strictCandidates != nil || Self.namesRuntimeSymbol(token) || reservesMacroLiterals {
            runtimeNames.formUnion(words.map(String.init))
        } else if literalNames == .conservative, words.count == 1, words.first?.count == segment.count {
            runtimeNames.insert(segment)
        }
    }

    private static func namesRuntimeSymbol(_ token: TokenSyntax) -> Bool {
        guard let literal = token.parent?.parent?.parent?.as(StringLiteralExprSyntax.self),
              let argument = literal.parent?.as(LabeledExprSyntax.self) else { return false }
        let owner = argument.parent?.parent
        if let macro = owner?.as(MacroExpansionExprSyntax.self) {
            return macro.macroName.text == "externalMacro" && argument.label?.text == "type"
        }
        guard let call = owner?.as(FunctionCallExprSyntax.self) else { return false }
        let callee = call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
            ?? call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text
        let runtimeFunctions: Set<String> = ["NSClassFromString", "NSProtocolFromString", "NSSelectorFromString", "Selector",
                                             "NSSortDescriptor", "NSExpression", "NSPredicate", "descendant", "addObserver"]
        if let callee, runtimeFunctions.contains(callee) { return true }
        return ["forKeyPath", "forUndefinedKey"].contains(argument.label?.text) ||
            (argument.label?.text == "forKey" && ["value", "setValue"].contains(callee))
    }

    func canEdit(_ site: SourceSite, spelling: String) -> Bool {
        files[site.file]?.offsets[site] != nil && spellings[spelling]?.contains(site) == true
    }

    func digest(of file: URL) throws -> Data {
        guard let parsed = files[file.canonical.path] else { throw Failure("Missing parsed source: \(file.path)") }
        let digest = Data(SHA256.hash(data: parsed.bytes))
        return digest
    }

    func requireUnchangedSources() throws {
        for (path, file) in files {
            guard try Data(contentsOf: URL(fileURLWithPath: path)) == file.bytes else {
                throw Failure("Swift source changed during indexing: \(path)")
            }
        }
    }

    func apply(_ plan: RenamePlan, literalEdits: [String: LiteralEdits], from original: StagedRelease,
               to copy: StagedRelease) throws {
        let definitions = Dictionary(grouping: authoredNames.keys, by: \.file)
        let byFile = Dictionary(grouping: plan.editedSites, by: \.file)
        for path in Set(byFile.keys).union(literalEdits.keys).sorted() {
            let sites = byFile[path, default: []]
            guard let file = files[path] else { throw Failure("Missing parsed source: \(path)") }
            let input = URL(fileURLWithPath: path)
            let url = copy.source.appendingPathComponent(original.relativePath(input))
            guard input.isInside(original.source), url.isInside(copy.source) else {
                throw Failure("Source outside the staged workspace: \(path)")
            }
            guard try Data(contentsOf: url) == file.bytes else { throw Failure("Source changed after indexing: \(path)") }
            var edits = try sites.map { site -> (Range<Int>, String) in
                guard let range = file.offsets[site] else { throw Failure("Missing edit location in \(path)") }
                if case .preserved = declarations[site] { throw Failure("Attempted to edit a preserved declaration at \(site).") }
                if let definition = plan.expandedBindings[site] {
                    let original = String(decoding: file.bytes[range], as: UTF8.self)
                    let local = plan.edits[site] ?? original
                    let value = plan.edits[definition] ?? original
                    return (range, "\(local) = \(value)")
                }
                guard let name = plan.edits[site] else { throw Failure("Missing replacement at \(site)") }
                if lexicalBindings.implicitParameters.contains(site), declarations[site] != nil {
                    let parameter = String(decoding: file.bytes[range], as: UTF8.self)
                    if shorthandSites[parameter]?.contains(site) == true { return (range, "\(name) = \(parameter)") }
                }
                if declarations[site] == .implicitStringRawValue {
                    // Swift otherwise derives a different persisted value from the new case name.
                    let spelling = String(decoding: file.bytes[range], as: UTF8.self)
                    let rawValue = spelling.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
                    return (range, "\(name) = \"\(rawValue)\"")
                }
                if declarations[site] == .parameterKeepingLabel {
                    let label = plan.labelNames[site] ?? String(decoding: file.bytes[range], as: UTF8.self)
                    if label != name { return (range, "\(label) \(name)") }
                }
                return (range, name)
            }
            let literals = literalEdits[path, default: LiteralEdits()]
            edits += literals.replacements.map { ($0.range, $0.replacement) }
            edits.sort { $0.0.lowerBound < $1.0.lowerBound }

            var transformed = Data()
            var start = 0
            for (range, replacement) in edits {
                guard range.lowerBound >= start, range.upperBound <= file.bytes.count else {
                    throw Failure("Overlapping or invalid source edits at byte \(range.lowerBound) in \(path).")
                }
                transformed.append(file.bytes[start..<range.lowerBound])
                transformed.append(contentsOf: replacement.utf8)
                start = range.upperBound
            }
            transformed.append(file.bytes[start...])
            try verifyAuthoredNames(in: transformed, path: path, sites: definitions[path] ?? [], plan: plan)
            transformed.append(contentsOf: literals.declarations.utf8)
            try transformed.write(to: url, options: .atomic)
        }
    }

    /// A split parameter or optional binding must preserve every declaration role.
    private func verifyAuthoredNames(in rewritten: Data, path: String, sites: [SourceSite], plan: RenamePlan) throws {
        let ordered = sites.sorted { ($0.line, $0.column) < ($1.line, $1.column) }
        let expected = ordered.flatMap { site in
            (authoredNames[site] ?? []).map { original in
                var name = original
                let replacement = name.isLabel ? plan.labelNames[site] : plan.edits[site]
                name.spelling = replacement ?? original.spelling
                return name
            }
        }
        let actual = AuthoredName.read(in: String(decoding: rewritten, as: UTF8.self))
        guard actual == expected else { throw Failure("Rewritten declaration or argument label disagrees with the name plan in \(path)") }
    }
}
