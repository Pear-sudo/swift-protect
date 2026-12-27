import CryptoKit
import Foundation
import SwiftSyntax

enum AuditDigest {
    static func of(_ text: String) -> String {
        let bytes = Data(text.utf8)
        let digest = of(bytes)
        return digest
    }

    static func of(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        let digits = Array("0123456789abcdef".utf8)
        let bytes = digest.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// A spelling may have several origins. A match alone never proves that a
/// particular renamed declaration leaked into the binary.
struct SourceOrigin: Codable, Hashable {
    enum Role: String, Codable {
        case renamed, retained, literal, database, preference, notification, codingKey, localized
        case protectedString, logMessage, filename, linkedObject, additionalImage, unchangedResource
    }

    let role: Role
    let reason: String
    let file: String?
    let line: Int?
    let column: Int?

    var isLiteralArgument: Bool {
        role == .protectedString && reason == LiteralSelection.literalArgument.rawValue
    }

    init(_ role: Role, _ reason: String, at site: SourceSite? = nil) {
        self.role = role
        self.reason = reason
        file = site?.file
        line = site?.line
        column = site?.column
    }
}

/// Digest keys preserve exact UTF-8 distinctions and avoid adding literal
/// contents to the release mapping. Treat the index as private release data.
struct AuditSources: Codable {
    private var origins: [String: Set<SourceOrigin>] = [:]
    private var products: Set<String> = []
    private(set) var modules: Set<String>?
    private var linkedObjects: [String: [Int: [String]]] = [:]
    private var dependencySQL: [String: [String: Int]]?
    private var originalResources: [String: String]?

    mutating func recordProducts(_ plan: BuildPlan) {
        modules = Set(plan.modules)
        for path in plan.products {
            let parts = path.split(separator: "/")
            if let app = parts.firstIndex(where: { $0.hasSuffix(".app") }) {
                products.insert(parts[app...].joined(separator: "/"))
            } else if let name = parts.last { products.insert(String(name)) }
        }
    }

    func scope(of path: String, isImage: Bool) -> AuditFile.Scope {
        if !isImage { return path.contains(".bundle/") ? .nestedBundle : .resource }
        if products.isEmpty { return .unknownImage }
        return products.contains(path) ? .ownedImage : .additionalImage
    }

    /// Retain evidence from the original build for strings that may also
    /// occur in independently compiled libraries or unchanged resources.
    mutating func recordBaseline(in baseline: Distribution) throws {
        let arguments = Set(origins.compactMap { digest, sites in
            sites.contains(where: \.isLiteralArgument) ? digest : nil
        })
        let automaticSQL = automaticSQLDigests()
        guard !arguments.isEmpty || !automaticSQL.isEmpty else { return }

        var resources: [String: String] = [:]
        try baseline.visit { file, image in
            guard let image else {
                if !arguments.isEmpty, try Self.containsArgument(in: file, digests: arguments) {
                    resources[file.name] = AuditDigest.of(file.bytes)
                }
                return
            }
            guard !automaticSQL.isEmpty, scope(of: file.name, isImage: true) == .additionalImage else { return }
            var counts: [String: Int] = [:]
            try DistributionText(file: file).visitImage(image) { value, section, _ in
                guard section != "symbols" else { return }
                let digest = AuditDigest.of(value)
                if automaticSQL.contains(digest) { counts[section + "/" + digest, default: 0] += 1 }
            }
            if !counts.isEmpty {
                if dependencySQL == nil { dependencySQL = [:] }
                dependencySQL?[file.name] = counts
            }
        }
        originalResources = resources.isEmpty ? nil : resources
    }

    private static func containsArgument(in file: BinaryContents, digests: Set<String>) throws -> Bool {
        var found = false
        _ = try DistributionText(file: file).visitStructuredResource { value, _, _ in
            guard !found, value.utf8.count < StringInspection.minimumFragmentBytes else { return }
            found = digests.contains(AuditDigest.of(value))
        }
        return found
    }

    /// A database driver and its callers can use the same SQL. An explicit
    /// protection request always takes precedence over this automatic rule.
    private func automaticSQLDigests() -> Set<String> {
        let digests = Set(origins.compactMap { digest, sites -> String? in
            let protections = sites.filter { $0.role == .protectedString }
            guard !protections.isEmpty, protections.allSatisfy({
                $0.reason == LiteralSelection.sqlStatement.rawValue || $0.reason == LiteralSelection.sqlFragment.rawValue
            }) else { return nil }
            return digest
        })
        return digests
    }

    func isUnchangedResource(_ path: String, digest: String) -> Bool {
        originalResources?[path] == digest
    }

    func baselineSQL(for file: String) -> [String: Int] {
        dependencySQL?[file] ?? [:]
    }

    /// Preserve the linker evidence only for the exact bytes that were inspected.
    mutating func recordDependencies(_ inspections: [StringInspection], products: BuildProducts) throws {
        for inspection in inspections where !inspection.dependencyMatches.isEmpty {
            let file = try products.locate(inspection.product).executable
            let digest = try AuditDigest.of(Data(contentsOf: file, options: .mappedIfSafe))
            for item in inspection.dependencyMatches {
                linkedObjects[digest, default: [:]][item.match.offset] = item.objects
            }
        }
    }

    func dependencies(in digest: String) -> [Int: [String]] {
        linkedObjects[digest] ?? [:]
    }

    func matches(for digest: String) -> Set<SourceOrigin> {
        origins[digest] ?? []
    }

    mutating func record(_ spelling: String, origin: SourceOrigin) {
        guard !spelling.isEmpty else { return }
        origins[AuditDigest.of(spelling), default: []].insert(origin)
    }

    mutating func recordNames(_ plan: RenamePlan, retained: RetainedNameReport,
                              evidence: SemanticEvidence, stage: StagedRelease) {
        let root = stage.source.canonical.path + "/"
        for entry in plan.entries {
            guard let declaration = evidence.declarations[entry.usr], !declaration.local else { continue }
            let site = declaration.definition
            guard site.file.hasPrefix(root) else { continue }
            let original = SourceSite(file: String(site.file.dropFirst(root.count)), line: site.line, column: site.column)
            record(entry.original, origin: SourceOrigin(.renamed, declaration.kind, at: original))
        }
        for row in retained.names where !row.modules.isEmpty {
            let site = SourceSite(file: row.file, line: row.line, column: row.column)
            let role: SourceOrigin.Role = row.reason == "coding key" ? .codingKey : .retained
            record(row.name, origin: SourceOrigin(role, row.reason, at: site))
        }
    }

    mutating func recordLiteral(_ literal: StringLiteralExprSyntax, at site: SourceSite,
                                parts: [String], selection: LiteralSelection) {
        guard selection != .protectedLogging else { return }
        let role: SourceOrigin.Role
        if selection.isProtected { role = .protectedString }
        else if selection == .localized { role = .localized }
        else { role = Self.context(of: literal) }
        let origin = SourceOrigin(role, selection.rawValue, at: site)
        for part in parts where parts.count == 1 || part.utf8.count >= StringInspection.minimumFragmentBytes {
            record(part, origin: origin)
        }
    }

    private static func context(of literal: StringLiteralExprSyntax) -> SourceOrigin.Role {
        var ancestor = literal.parent
        while let node = ancestor {
            if let argument = node.as(LabeledExprSyntax.self) {
                switch argument.label?.text {
                case "sql", "arguments", "column", "table": return .database
                case "forKey", "suiteName": return .preference
                case "localized": return .localized
                default: break
                }
            }
            if let call = node.as(FunctionCallExprSyntax.self) {
                let name = ArgumentCallee.calleeName(call.calledExpression)?.text
                if ["UserDefaults", "AppStorage", "SceneStorage"].contains(name) { return .preference }
                if ["Notification", "NSNotificationName", "NSNotification"].contains(name) ||
                    call.calledExpression.trimmedDescription.hasSuffix("Notification.Name") { return .notification }
                if ["column", "Column", "createIndex", "create", "ForeignKey", "Table"].contains(name) {
                    return .database
                }
            }
            if let type = node.as(EnumDeclSyntax.self), type.name.text == "CodingKeys" { return .codingKey }
            if let binding = node.as(PatternBindingSyntax.self) {
                if binding.pattern.trimmedDescription == "databaseTableName" { return .database }
                if binding.typeAnnotation?.type.trimmedDescription == "Notification.Name" { return .notification }
            }
            if node.is(CodeBlockSyntax.self) { break }
            ancestor = node.parent
        }
        return .literal
    }
}
