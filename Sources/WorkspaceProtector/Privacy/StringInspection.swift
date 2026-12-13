import Foundation

/// Matches refer back to entries in strings.json, never to a copy of the text.
/// SQL detected independently may belong to a dependency such as a database driver.
struct StringInspection: Encodable {
    struct LiteralMatch: Encodable {
        let offset: Int
        let literalIndices: [Int]
    }

    struct SQLMatch: Encodable {
        let offset: Int
        let byteCount: Int
        let kind: SQLText.Kind
    }

    struct DependencyMatch: Encodable {
        let match: LiteralMatch
        let objects: [String]
    }

    static let minimumFragmentBytes = 16

    let product: String
    private(set) var remainingProtectedText: [LiteralMatch] = []
    private(set) var metadataMatches: [LiteralMatch] = []
    private(set) var dependencyMatches: [DependencyMatch] = []
    let remainingSQL: [SQLMatch]

    static func inspect(product: String, directory: URL, modules: Set<String>, protectedParts: [Data: [Int]],
                        literals: [StringAudit.Entry]) throws -> Self {
        let executable = directory.appendingPathComponent(product)
        guard executable.isInside(directory) else { throw Failure("Invalid executable path \(product).") }
        let bytes = try Data(contentsOf: executable, options: .mappedIfSafe)
        let sql = bytes.withUnsafeBytes { findSQL(in: $0) }
        var inspection = Self(product: product, remainingSQL: sql)
        var origin = DiagnosticStringOrigin(executable: executable, products: directory, ownedModules: modules)
        for (text, indices) in protectedParts {
            let offsets = find(text, in: bytes)
            guard !offsets.isEmpty else { continue }
            let occurrences = offsets.map { LiteralMatch(offset: $0, literalIndices: indices) }
            if indices.allSatisfy({ literals[$0].selection == .diagnostic }) {
                try inspection.recordDiagnostic(occurrences, text: text, in: bytes, origin: &origin)
            } else {
                inspection.remainingProtectedText += occurrences
            }
        }
        inspection.remainingProtectedText.sort { $0.offset < $1.offset }
        inspection.metadataMatches.sort { $0.offset < $1.offset }
        inspection.dependencyMatches.sort { $0.match.offset < $1.match.offset }
        return inspection
    }

    private mutating func recordDiagnostic(_ occurrences: [LiteralMatch], text: Data, in bytes: Data,
                                           origin: inout DiagnosticStringOrigin) throws {
        if text.count < Self.minimumFragmentBytes {
            for match in occurrences {
                let range = match.offset..<(match.offset + text.count)
                if try origin.isMetadata(range, in: bytes) { metadataMatches.append(match) }
                else { remainingProtectedText.append(match) }
            }
            return
        }

        let objects = try origin.dependencyObjects(containing: text)
        if objects.isEmpty { remainingProtectedText += occurrences }
        else { dependencyMatches += occurrences.map { DependencyMatch(match: $0, objects: objects) } }
    }

    /// Match a short value as a complete string. Searching for a short word
    /// anywhere in a binary would also flag unrelated symbols and longer values.
    private static func find(_ text: Data, in bytes: Data) -> [Int] {
        let short = text.count < minimumFragmentBytes
        let needle = short ? Data([0]) + text + Data([0]) : text
        var offsets: [Int] = []
        var start = bytes.startIndex
        while let range = bytes.range(of: needle, in: start..<bytes.endIndex) {
            offsets.append(range.lowerBound + (short ? 1 : 0))
            start = range.upperBound - (short ? 1 : 0)
        }
        return offsets
    }

    /// Walk NUL-terminated UTF-8 strings without copying an entire executable
    /// into a Swift string or losing the offsets of matches in the image.
    private static func findSQL(in bytes: UnsafeRawBufferPointer) -> [SQLMatch] {
        guard let base = bytes.baseAddress else { return [] }
        var cursor = 0
        var matches: [SQLMatch] = []
        while cursor < bytes.count, let end = memchr(base + cursor, 0, bytes.count - cursor) {
            let start = cursor
            cursor = base.distance(to: UnsafeRawPointer(end)) + 1
            let count = cursor - start - 1
            guard count >= 7, bytes[start] >= 9, bytes[start] <= 126 else { continue }
            let span = UnsafeRawBufferPointer(start: base + start, count: count)
            guard let text = String(bytes: span, encoding: .utf8), let kind = SQLText.recognize(text) else { continue }
            matches.append(SQLMatch(offset: start, byteCount: count, kind: kind))
        }
        return matches
    }
}
