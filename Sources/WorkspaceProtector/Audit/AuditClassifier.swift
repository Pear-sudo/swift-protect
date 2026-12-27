import Foundation

/// Distinguish evidence of a broken protection contract from an opportunity to
/// hide more information. Framework and runtime names often have other owners.
enum AuditClassifier {
    static func resource(_ path: String) -> AuditSignal? {
        let name = (path as NSString).lastPathComponent
        let ext = (path as NSString).pathExtension.lowercased()
        if [ReleaseMapping.filename, "mapping.aesgcm", "retained-names.json", "semantic-audit.json"].contains(name) ||
            path.contains(".dSYM/") || path.contains("/.git/") || path.contains("/.release-keys/") {
            return .privateResource
        }
        if ["swift", "m", "mm", "py", "ts", "js", "sql", "sqlite", "db", "swiftinterface", "map"].contains(ext) {
            return .resourceFile
        }
        return nil
    }

    static func classify(_ value: String, section: String, origins: Set<SourceOrigin>) -> AuditSignal? {
        if section == "unparsedResource" { return .resourceFile }
        if origins.contains(where: { $0.role == .logMessage }) { return .logTemplate }
        if origins.contains(where: { $0.role == .protectedString }) {
            return protectedMatch(value, section: section, origins: origins)
        }
        if origins.contains(where: { $0.reason == LiteralSelection.explicitPreservation.rawValue }) { return .runtimeContract }
        if let content = recognizedContent(value) { return content }
        if let source = roleSignal(origins) { return source }
        return structuralSignal(value, section: section, origins: origins)
    }

    /// If the same text was selected by several rules, the strictest one wins.
    private static func protectedMatch(_ value: String, section: String, origins: Set<SourceOrigin>) -> AuditSignal {
        let protections = origins.filter { $0.role == .protectedString }
        guard protections.allSatisfy({ LiteralSelection(rawValue: $0.reason)?.allowsIndependentOrigin == true }) else {
            return .protectedLiteral
        }
        let diagnosticsOnly = protections.allSatisfy { $0.reason == LiteralSelection.diagnostic.rawValue }
        let short = value.utf8.count < StringInspection.minimumFragmentBytes
        if MachOImage.Region.isRuntimeName(section), diagnosticsOnly || short {
            return .runtimeContract
        }
        // A short argument can coincide with a key or value required by a
        // resource. Keep it visible for review only with exact file evidence.
        if !diagnosticsOnly, short, section == "resourceKey" || section == "resourceValue",
           origins.contains(where: { $0.role == .unchangedResource }) {
            return .resourceFile
        }
        if origins.contains(where: { $0.role == .linkedObject }) { return .dependency }
        return diagnosticsOnly ? .diagnostic : .protectedLiteral
    }

    private static func recognizedContent(_ text: String) -> AuditSignal? {
        if text.hasPrefix("/Users/") || text.contains("/DerivedData/") || text.hasPrefix("/private/var/folders/") {
            return .sourcePath
        }
        if text.hasSuffix(".swift") { return .sourceFilename }
        if text.contains("://"), endpoint.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
            return .endpoint
        }
        if text.utf8.count <= 65536, let sql = SQLText.recognize(text) {
            return sql == .statement ? .sqlStatement : .sqlFragment
        }
        return nil
    }

    private static func roleSignal(_ origins: Set<SourceOrigin>) -> AuditSignal? {
        let roles = Set(origins.map(\.role))
        if roles.contains(.database) { return .databaseIdentifier }
        if roles.contains(.preference) { return .preferenceKey }
        if roles.contains(.notification) { return .notificationName }
        if roles.contains(.codingKey) { return .codingKey }
        if roles.contains(.localized) { return .runtimeContract }
        if roles.contains(.literal) { return nil }
        if origins.contains(where: { $0.reason.hasPrefix("annotated ") || $0.reason == "external protocol or override" }) {
            return .runtimeContract
        }
        return nil
    }

    private static func structuralSignal(_ value: String, section: String,
                                         origins: Set<SourceOrigin>) -> AuditSignal? {
        switch section {
        case "__objc_methname": return .objcSelector
        case "__objc_classname": return .objcClass
        case "__swift5_reflstr": return .swiftReflection
        case "resourceKey": return .configuration
        default: break
        }
        let span = NSRange(value.startIndex..., in: value)
        if value.utf8.count >= 16, value.contains(" "), value.utf8.count <= 1024,
           diagnostic.firstMatch(in: value, range: span) != nil { return .diagnostic }
        guard value.utf8.count <= 200 else { return nil }
        let compound = identifier.firstMatch(in: value, range: span) != nil
        if origins.contains(where: { $0.role == .literal }), compound { return .literal }
        if compound || !origins.isEmpty { return .identifier }
        return nil
    }

    /// Do not print protected text, raw URLs, query text or diagnostic payloads.
    static func preview(_ value: String, signal: AuditSignal) -> String? {
        switch signal {
        case .forbiddenText, .protectedLiteral, .logTemplate, .sqlStatement, .sqlFragment, .diagnostic, .sourcePath, .dependency: return nil
        case .endpoint:
            guard let components = URLComponents(string: value), let host = components.host else { return nil }
            return host
        default:
            guard value.utf8.count <= 200, !value.contains("://"),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            return value
        }
    }

    static func generated(_ value: String) -> Bool {
        let span = NSRange(value.startIndex..., in: value)
        let generated = opaque.firstMatch(in: value, range: span) != nil
        return generated
    }

    private static let opaque = try! NSRegularExpression(pattern: #"(?:[pECSF][0-9a-f]{24}|^~sp1:|^[A-Za-z0-9+/]{40,}={0,2}$)"#)
    private static let identifier = try! NSRegularExpression(pattern: #"^(?=.{8,}$)(?=.*(?:[a-z][A-Z]|[a-zA-Z][_.][a-zA-Z]))[a-zA-Z_][a-zA-Z0-9_.-]+$"#)
    private static let endpoint = try! NSRegularExpression(pattern: #"(?i)\b(?:https?|wss?|ftp)://[a-z0-9]"#)
    private static let diagnostic = try! NSRegularExpression(pattern: #"(?i)\b(?:failed to|cannot|could not|unexpected|must be|invalid|fatal|assertion|has not been implemented)\b"#)
}
