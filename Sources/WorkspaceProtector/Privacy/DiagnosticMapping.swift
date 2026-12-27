import CryptoKit
import Foundation

/// Only the private release mapping contains these spellings. A template with N
/// fields has N + 1 literal parts, including empty leading and trailing parts.
struct DiagnosticMapping: Codable {
    struct Event: Codable, Equatable {
        let file: String
        let line: Int
        let column: Int
        let label: String
        let literals: [String]

        // Existing mappings and the input to event ID generation use this key.
        private enum CodingKeys: String, CodingKey {
            case file, line, column, literals
            case label = "level"
        }
    }

    static func fieldDelimiter(for id: String) -> String {
        let delimiter = "|" + id.suffix(8) + "|"
        return delimiter
    }

    var sourceFiles: [String: String] = [:]
    var subsystems: [String: String] = [:]
    var categories: [String: String] = [:]
    var events: [String: Event] = [:]

    static func read(from url: URL) throws -> Self {
        struct Payload: Decodable {
            let version: Int
            let diagnostics: DiagnosticMapping?
        }
        let data = try ReleaseMapping.read(at: url)
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard payload.version == 2, let diagnostics = payload.diagnostics else {
            throw Failure("This mapping has no protected diagnostics. Use the mapping for the corresponding release.")
        }
        return diagnostics
    }
}

/// Domain separation keeps equal text in unrelated roles independent. Each
/// release uses a fresh random seed.
struct DiagnosticIDs {
    let seed: SymmetricKey

    enum Kind: String {
        case file = "F", subsystem = "S", category = "C", event = "E"
    }

    func identifier(_ kind: Kind, for value: String) -> String {
        let data = Data("diagnostics/v1/\(kind.rawValue)/\(value)".utf8)
        let digest = HMAC<SHA256>.authenticationCode(for: data, using: seed)
        let identifier = kind.rawValue + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return identifier
    }
}
