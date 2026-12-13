import Foundation

enum AuditSignal: String, Codable {
    case forbiddenText, protectedLiteral, logTemplate, originalSymbol, originalFilename, privateResource
    case sqlStatement, sqlFragment, sourceFilename, sourcePath, endpoint, diagnostic, resourceFile
    case databaseIdentifier, preferenceKey, notificationName, codingKey, literal, identifier
    case swiftReflection, objcSelector, objcClass, configuration, runtimeContract, dependency

    enum Priority: String, Codable { case high, medium, low }
    enum Action: String, Codable { case block, review, inform }

    var action: Action {
        switch self {
        case .forbiddenText, .protectedLiteral, .logTemplate, .originalSymbol, .originalFilename, .privateResource: .block
        case .sqlStatement, .sqlFragment, .sourcePath, .endpoint, .diagnostic, .resourceFile, .databaseIdentifier,
             .preferenceKey, .notificationName, .literal: .review
        default: .inform
        }
    }

    var priority: Priority {
        switch self {
        case .sqlStatement, .sourcePath: .high
        default: action == .block ? .high : action == .review ? .medium : .low
        }
    }
}

/// Byte offsets are zero-based. Decoded text lines are one-based, including
/// blank lines. Files and decoded resource fields may have no physical offset.
enum AuditPosition {
    case file, byte(Int), line(Int)
}

struct AuditLocation: Codable {
    let file: String
    let scope: AuditFile.Scope
    let section: String
    let firstByteOffset: Int?
    let firstLine: Int?
    var occurrences = 0

    init(file: String, scope: AuditFile.Scope, section: String, position: AuditPosition) {
        self.file = file
        self.scope = scope
        self.section = section
        switch position {
        case .file: (firstByteOffset, firstLine) = (nil, nil)
        case .byte(let offset): (firstByteOffset, firstLine) = (offset, nil)
        case .line(let line): (firstByteOffset, firstLine) = (nil, line)
        }
    }
}

struct AuditFinding: Codable {
    let id: String
    let signal: AuditSignal
    let priority: AuditSignal.Priority
    let action: AuditSignal.Action
    let preview: String?
    let locations: [AuditLocation]
    let sources: [SourceOrigin]
    let originCount: Int
    var change: Change
    var reviewReason: String?

    enum Change: String, Codable { case new, unchanged }
}

/// Aggregate the same observation across embedded copies. Byte and line
/// offsets are evidence, never identity. A different file, section, source
/// context or number of occurrences requires a new review.
struct AuditFindings {
    private struct Value: Hashable {
        let digest: String
        let signal: AuditSignal
    }

    private struct Location: Hashable {
        let file: String
        let section: String
    }

    private struct Group {
        let preview: String?
        var sources: Set<SourceOrigin>
        var locations: [Location: AuditLocation] = [:]
    }

    private var groups: [Value: Group] = [:]
    private var scopes: [String: AuditFile.Scope] = [:]

    mutating func register(_ file: String, scope: AuditFile.Scope) {
        scopes[file] = scope
    }

    mutating func record(_ signal: AuditSignal, digest: String, preview: String?, sources: Set<SourceOrigin>,
                         in file: String, section: String, position: AuditPosition) {
        let value = Value(digest: digest, signal: signal)
        let location = Location(file: file, section: section)
        let evidence = AuditLocation(file: file, scope: scopes[file] ?? .unknownImage, section: section, position: position)
        if signal == .dependency {
            // A shared diagnostic can come from distinct objects in each image.
            groups[value]?.sources.formUnion(sources)
        }
        groups[value, default: Group(preview: preview, sources: sources)]
            .locations[location, default: evidence].occurrences += 1
    }

    func makeFindings() throws -> [AuditFinding] {
        let findings = try groups.map { value, group in
            let locations = group.locations.values.sorted { ($0.file, $0.section) < ($1.file, $1.section) }
            let origins = group.sources.sorted {
                ($0.file ?? "", $0.line ?? 0, $0.column ?? 0, $0.role.rawValue, $0.reason) <
                ($1.file ?? "", $1.line ?? 0, $1.column ?? 0, $1.role.rawValue, $1.reason)
            }
            let identity = [["v1", value.digest, value.signal.rawValue, value.signal.action.rawValue]] +
                locations.map { [$0.file, $0.scope.rawValue, $0.section, String($0.occurrences)] } +
                origins.map { [$0.file ?? "", $0.role.rawValue, $0.reason] }.sorted { $0.lexicographicallyPrecedes($1) }
            let id = try AuditDigest.of(JSONEncoder().encode(identity))
            let finding = AuditFinding(id: id, signal: value.signal, priority: value.signal.priority,
                                       action: value.signal.action, preview: group.preview, locations: locations,
                                       sources: Array(origins.prefix(12)), originCount: origins.count, change: .new)
            return finding
        }
        return findings
    }
}
