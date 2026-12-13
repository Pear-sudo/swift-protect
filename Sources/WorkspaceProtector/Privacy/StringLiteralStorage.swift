import CryptoKit
import Foundation

enum LiteralLifetime: String, Encodable {
    case cached
    case onDemand
}

/// A private namespace per physical file works for shared sources without
/// introducing a new build target or an import between existing targets.
struct StringLiteralStorage {
    private let namespace = "p" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private let key = SymmetricKey(size: .bits256)
    private var references: [Data: String] = [:]
    private var members: [String] = []
    let lifetime: LiteralLifetime

    init(lifetime: LiteralLifetime) {
        self.lifetime = lifetime
    }

    /// Deduplicate byte-identical text only. Swift string equality treats some
    /// distinct UTF-8 sequences as equal, which could change SQL or search text.
    mutating func reference(to text: String) throws -> String {
        guard !text.isEmpty else { return "" }
        let bytes = Data(text.utf8)
        if let existing = references[bytes] { return existing }

        let encoded = try seal(bytes)
        let name = "s\(members.count)"
        let call = "open(\"\(encoded)\")"
        switch lifetime {
        case .cached: members.append("static let \(name) = \(call)")
        case .onDemand: members.append("static var \(name): Swift.String { \(call) }")
        }
        let expression = namespace + "." + name
        references[bytes] = expression
        return expression
    }

    private func seal(_ bytes: Data) throws -> String {
        let box = try AES.GCM.seal(bytes, using: key)
        guard let combined = box.combined else { throw Failure("Cannot encode a protected string.") }
        let encoded = combined.base64EncodedString()
        guard let data = Data(base64Encoded: encoded),
              try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key) == bytes else {
            throw Failure("Protected string did not round-trip.")
        }
        return encoded
    }

    /// Static let initialization supplies thread-safe first-use caching. A
    /// migration can use computed properties to release text after the call.
    func declarations() -> String {
        guard !members.isEmpty else { return "" }
        let keyBytes = key.withUnsafeBytes { Array($0) }
        let source = """


        import Foundation
        import CryptoKit

        private nonisolated enum \(namespace) {
            private static let key = CryptoKit.SymmetricKey(data: \(keyBytes) as [Swift.UInt8])

            private static func open(_ encoded: Swift.String) -> Swift.String {
                guard let bytes = Foundation.Data(base64Encoded: encoded),
                      let box = try? CryptoKit.AES.GCM.SealedBox(combined: bytes),
                      let plaintext = try? CryptoKit.AES.GCM.open(box, using: key),
                      let value = Swift.String(bytes: plaintext, encoding: .utf8) else {
                    Swift.fatalError()
                }
                return value
            }

            \(members.joined(separator: "\n    "))
        }

        """
        return source
    }
}
