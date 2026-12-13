import Foundation

/// Private evidence from the release. Older mappings can still identify
/// renamed spellings and log text, but lack the full source inventory.
struct AuditReference {
    enum Coverage: String, Codable { case artifactOnly, namesAndDiagnostics, sourceInventory }
    let coverage: Coverage
    private(set) var sources = AuditSources()
    private(set) var filenames: SourceFilenameIndex?
    private var anchors = Set<String>()
    private var originalSymbols: [String: String] = [:]
    private var symbolLengths: [Int] = []

    init() { coverage = .artifactOnly }

    init(mapping: URL) throws {
        struct Payload: Decodable {
            let version: Int
            let entries: [RenameEntry]
            let diagnostics: DiagnosticMapping?
            let auditSources: AuditSources?
        }
        let data = try ReleaseMapping.read(at: mapping)
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard (1...2).contains(payload.version), !payload.entries.isEmpty else { throw Failure("Unsupported audit mapping.") }
        coverage = payload.auditSources == nil ? .namesAndDiagnostics : .sourceInventory
        sources = payload.auditSources ?? AuditSources()
        for entry in payload.entries {
            anchors.insert(entry.replacement)
            if coverage == .namesAndDiagnostics {
                sources.record(entry.original, origin: SourceOrigin(.renamed, entry.module))
            }
            if let symbol = LinkedIdentityInspection.linkagePrefix(for: entry) { originalSymbols[symbol] = entry.original }
        }
        symbolLengths = Set(originalSymbols.keys.map(\.utf8.count)).sorted()
        if let diagnostics = payload.diagnostics {
            let modules = sources.modules ?? Set(payload.entries.map(\.module))
            filenames = SourceFilenameIndex.build(modules: modules, originals: diagnostics.sourceFiles.values)
            include(diagnostics)
        }
    }

    private mutating func include(_ diagnostics: DiagnosticMapping) {
        anchors.formUnion(diagnostics.events.keys)
        anchors.formUnion(diagnostics.categories.keys)
        anchors.formUnion(diagnostics.subsystems.keys)
        for (alias, file) in diagnostics.sourceFiles {
            anchors.insert(URL(fileURLWithPath: alias).deletingPathExtension().lastPathComponent)
            let basename = URL(fileURLWithPath: file).lastPathComponent
            sources.record(basename, origin: SourceOrigin(.filename, file))
        }
        for event in diagnostics.events.values {
            let site = SourceSite(file: event.file, line: event.line, column: event.column)
            for text in event.literals where text.utf8.count >= StringInspection.minimumFragmentBytes || event.literals.count == 1 {
                sources.record(text, origin: SourceOrigin(.logMessage, event.level, at: site))
            }
        }
    }

    /// Renamed identifiers and event IDs have one prefix byte and 24 hex digits.
    /// A mapping with no corresponding markers is inconclusive.
    func containsMarker(in value: String) -> Bool {
        guard !anchors.isEmpty, value.utf8.count >= 25 else { return false }
        let range = NSRange(value.startIndex..., in: value)
        for match in Self.marker.matches(in: value, range: range) {
            if let span = Range(match.range, in: value), anchors.contains(String(value[span])) { return true }
        }
        return false
    }

    private static let marker = try! NSRegularExpression(pattern: #"[pFECS][a-f0-9]{24}"#)

    func originalName(in symbol: String) -> String? {
        guard !originalSymbols.isEmpty else { return nil }
        let name: Substring
        if symbol.hasPrefix("_OBJC_CLASS_$__TtC") { name = symbol[...] }
        else if let start = symbol.range(of: "$s") { name = symbol[start.lowerBound...] }
        else { return nil }
        for length in symbolLengths {
            guard length <= name.utf8.count else { break }
            let prefix = String(decoding: name.utf8.prefix(length), as: UTF8.self)
            if let original = originalSymbols[prefix] { return original }
        }
        return nil
    }
}
