import Foundation

/// The index and the linker use different prefixes for the same Swift symbol.
enum SwiftSymbols {
    static func linkageName(for usr: String) -> String? {
        guard usr.hasPrefix("s:") else { return nil }
        let name = "$s" + usr.dropFirst(2)
        return name
    }

    /// Decode a batch with the toolchain that produced the index. If a symbol
    /// cannot be decoded, it cannot establish a protocol requirement.
    static func signatures(for identities: Set<String>) throws -> [String: String] {
        let symbols = identities.sorted().compactMap { usr in
            linkageName(for: usr).map { (usr, $0) }
        }
        guard !symbols.isEmpty else { return [:] }
        let input = symbols.map(\.1).joined(separator: "\n") + "\n"
        let output = try demangle(Data(input.utf8))
        let lines = output.split(separator: "\n")
        guard lines.count == symbols.count else { return [:] }

        var signatures: [String: String] = [:]
        for ((usr, name), line) in zip(symbols, lines) where line != name {
            signatures[usr] = String(line)
        }
        return signatures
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
