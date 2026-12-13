import Foundation

struct ProductInspection: Encodable {
    let product: String
    let byteCount: Int
    let rawMatches: [String]
    let symbolMatches: [String]

    var passed: Bool { rawMatches.isEmpty && symbolMatches.isEmpty }
}

struct BinaryVerifier {
    let productsDirectory: URL

    func inspect(_ path: String, names: Set<String>) throws -> ProductInspection {
        let binary = productsDirectory.appendingPathComponent(path).canonical
        guard binary.isInside(productsDirectory) else { throw Failure("Product resolves outside build directory: \(path)") }
        let bytes = try Data(contentsOf: binary, options: .mappedIfSafe)
        let magic = bytes.prefix(4).map { String(format: "%02x", $0) }.joined()
        let machO = ["feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca"]
        guard machO.contains(magic) else { throw Failure("Expected a linked Mach-O binary at \(path)") }

        let symbols = try Command.run("nm", ["-aj", binary.path], capture: true)
        let symbolFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: symbolFile) }
        try symbols.write(to: symbolFile, options: .withoutOverwriting)
        let demangled = try Command.run("swift-demangle", ["--compact"], input: symbolFile, capture: true)
        let words = String(decoding: demangled, as: UTF8.self).split { !$0.isLetter && !$0.isNumber && $0 != "_" }
        let rawMatches = names.filter { bytes.range(of: Data($0.utf8)) != nil }.sorted()
        return ProductInspection(product: path, byteCount: bytes.count, rawMatches: rawMatches,
                                 symbolMatches: names.intersection(words.map(String.init)).sorted())
    }
}

/// Several declarations may legitimately share a base name. Compare the actual Swift
/// linkage present in the baseline with the same product rebuilt from rewritten source.
struct LinkedIdentityInspection: Encodable {
    let product: String
    let baselineIdentities: Int
    let survivingIdentities: [String]
    let comparedDebugSymbols: Bool
    let comparedAppIntentsMetadata: Bool

    static func inspect(product: String, baseline: URL, transformed: URL,
                        entries: [RenameEntry]) throws -> Self {
        let original = try LinkedProduct.locate(product, in: baseline)
        let rewritten = try LinkedProduct.locate(product, in: transformed)
        let hasDebugSymbols = original.debugSymbols != nil
        guard hasDebugSymbols == (rewritten.debugSymbols != nil) else {
            throw Failure("Matching dSYM availability changed for \(product).")
        }
        let originalSymbols = try original.linkedSymbols()
        let transformedSymbols = try rewritten.linkedSymbols()
        let manglings = entries.compactMap(linkagePrefix)
        let observed = manglings.filter { contains(prefix: $0, in: originalSymbols) }
        let surviving = observed.filter { contains(prefix: $0, in: transformedSymbols) }.sorted()
        let metadata = try compareAppIntentsMetadata(original: original.executable, rewritten: rewritten.executable)
        let inspection = Self(product: product, baselineIdentities: observed.count, survivingIdentities: surviving,
                              comparedDebugSymbols: hasDebugSymbols, comparedAppIntentsMetadata: metadata)
        return inspection
    }

    static func linkagePrefix(for entry: RenameEntry) -> String? {
        if entry.usr.hasPrefix("s:") { return "$s" + entry.usr.dropFirst(2) }

        // A top-level Swift class visible to Objective-C is indexed under a
        // Clang USR. Its class symbol encodes the module and type separately.
        let module = entry.module
        let name = entry.original
        guard entry.usr == "c:@M@\(module)@objc(cs)\(name)" else { return nil }
        let classSymbol = "_OBJC_CLASS_$__TtC\(module.utf8.count)\(module)\(name.utf8.count)\(name)"
        return classSymbol
    }

    private static func compareAppIntentsMetadata(original: URL, rewritten: URL) throws -> Bool {
        let metadata = "Metadata.appintents/extract.actionsdata"
        let originalFile = original.deletingLastPathComponent().appendingPathComponent(metadata)
        let rewrittenFile = rewritten.deletingLastPathComponent().appendingPathComponent(metadata)
        let files = FileManager.default
        guard files.fileExists(atPath: originalFile.path) || files.fileExists(atPath: rewrittenFile.path) else { return false }
        let before = try intentMetadata(at: originalFile)
        let after = try intentMetadata(at: rewrittenFile)
        guard before.isEqual(after) else { throw Failure("App Intents metadata changed in \(rewritten.path).") }
        return true
    }

    private static func intentMetadata(at url: URL) throws -> NSDictionary {
        guard var metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              var actions = metadata["actions"] as? [String: [String: Any]] else {
            throw Failure("Unreadable App Intents metadata: \(url.path)")
        }
        for (identifier, var action) in actions {
            if let protocols = action["systemProtocols"] as? [String] { action["systemProtocols"] = protocols.sorted() }
            for key in ["systemProtocolMetadata", "systemProtocolMetadataV2"] {
                if let pairs = action[key] as? [Any], let orderedPairs = orderedProtocolMetadata(pairs) {
                    action[key] = orderedPairs
                }
            }
            actions[identifier] = action
        }
        metadata["actions"] = actions
        return metadata as NSDictionary
    }

    // Xcode encodes this dictionary as alternating protocol names and payloads.
    // Keep each payload with its protocol. Other array formats retain their original order.
    private static func orderedProtocolMetadata(_ pairs: [Any]) -> [Any]? {
        guard pairs.count.isMultiple(of: 2) else { return nil }
        var payloads: [String: Any] = [:]
        for index in stride(from: 0, to: pairs.count, by: 2) {
            guard let name = pairs[index] as? String, payloads[name] == nil else { return nil }
            payloads[name] = pairs[index + 1]
        }
        let ordered = payloads.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] as [Any] }
        return ordered
    }

    private static func contains(prefix: String, in sortedSymbols: [String]) -> Bool {
        var start = 0
        var end = sortedSymbols.count
        while start < end {
            let middle = start + (end - start) / 2
            if sortedSymbols[middle] < prefix { start = middle + 1 } else { end = middle }
        }
        let present = start < sortedSymbols.count && sortedSymbols[start].hasPrefix(prefix)
        return present
    }
}
