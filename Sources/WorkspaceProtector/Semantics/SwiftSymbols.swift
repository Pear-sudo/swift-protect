import Foundation

/// Read Swift identities with the same toolchain that produced the index.
struct SwiftSymbols {
    private let signatures: [String: String]

    /// The index and the linker use different prefixes for the same symbol.
    static func linkageName(for usr: String) -> String? {
        guard usr.hasPrefix("s:") else { return nil }
        let name = "$s" + usr.dropFirst(2)
        return name
    }

    /// Unrecognized symbols cannot establish a protocol requirement.
    static func decode(_ identities: Set<String>) throws -> Self {
        let symbols = identities.sorted().compactMap { usr in
            linkageName(for: usr).map { (usr, $0) }
        }
        guard !symbols.isEmpty else { return Self(signatures: [:]) }
        let input = symbols.map(\.1).joined(separator: "\n") + "\n"
        let output = try demangle(Data(input.utf8))
        let lines = output.split(separator: "\n")
        guard lines.count == symbols.count else { return Self(signatures: [:]) }

        var signatures: [String: String] = [:]
        for ((usr, name), line) in zip(symbols, lines) where line != name {
            signatures[usr] = String(line)
        }
        let decoded = Self(signatures: signatures)
        return decoded
    }

    /// swift-demangle prints Self as A in protocol requirements. For
    /// "Library.Catalog.Item" the requirement must belong to Library.Catalog
    /// and return exactly A.Item. Unknown signature formats keep the link.
    func member(_ memberID: String, returns associatedTypeID: String) -> Bool {
        guard let signature = signatures[memberID], let associatedType = signatures[associatedTypeID],
              let separator = associatedType.lastIndex(of: ".") else { return false }
        let owner = associatedType[...separator]
        let result = "A" + associatedType[separator...]
        let member = signature.hasPrefix("static ") ? signature.dropFirst("static ".count) : signature[...]
        guard member.hasPrefix(owner) else { return false }

        let remainder = member.dropFirst(owner.count)
        let name = remainder.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        guard !name.isEmpty else { return false }
        let declaration = remainder.dropFirst(name.count)
        if declaration == " : " + result { return true }

        let suffix = " -> " + result
        guard declaration.hasPrefix("("), declaration.hasSuffix(suffix) else { return false }
        let parameters = declaration.dropLast(suffix.count)
        return !parameters.contains(" -> ")
    }

    static func demangle(_ symbols: Data) throws -> String {
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try symbols.write(to: input, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: input) }
        let output = try Command.run("swift-demangle", ["--compact"], input: input, capture: true)
        let text = String(decoding: output, as: UTF8.self)
        return text
    }
}
