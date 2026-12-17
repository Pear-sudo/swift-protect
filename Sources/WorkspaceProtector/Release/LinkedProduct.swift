import Foundation

/// A linked executable and, when Xcode produced one, the dSYM with the same build UUIDs.
struct LinkedProduct {
    let executable: URL
    let debugSymbols: URL?

    static func locate(_ productPath: String, in products: BuildProducts) throws -> Self {
        let location = try products.locate(productPath)
        let executable = location.executable
        let debugFile = debugSymbolFile(for: location).canonical
        var matchingSymbols: URL?
        if debugFile.isInside(location.symbolsDirectory), FileManager.default.fileExists(atPath: debugFile.path) {
            let executableIDs = try buildIDs(in: executable)
            let symbolIDs = try buildIDs(in: debugFile)
            if !executableIDs.isEmpty && executableIDs == symbolIDs { matchingSymbols = debugFile }
        }
        let product = Self(executable: executable, debugSymbols: matchingSymbols)
        return product
    }

    func linkedSymbols() throws -> [String] {
        var names: Set<String> = []
        for file in [executable, debugSymbols].compactMap({ $0 }) {
            let data = try Command.run("nm", ["-aj", file.path], capture: true)
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                if line.hasPrefix("_OBJC_CLASS_$__TtC") { names.insert(String(line)) }
                if let marker = line.range(of: "$s") { names.insert(String(line[marker.lowerBound...])) }
            }
        }
        let sortedNames = names.sorted()
        return sortedNames
    }

    private static func debugSymbolFile(for product: BuiltProduct) -> URL {
        let bundles = ["app", "appex", "framework", "xpc", "bundle"]
        let bundle = product.path.split(separator: "/").dropLast().last { component in
            bundles.contains((String(component) as NSString).pathExtension)
        }
        let productName = bundle.map(String.init) ?? product.executable.lastPathComponent
        let file = product.symbolsDirectory.appendingPathComponent(productName + ".dSYM/Contents/Resources/DWARF")
            .appendingPathComponent(product.executable.lastPathComponent)
        return file
    }

    private static func buildIDs(in file: URL) throws -> Set<UUID> {
        let data = try Command.run("dwarfdump", ["--uuid", file.path], capture: true)
        let identifiers = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line -> UUID? in
            let fields = line.split(separator: " ", maxSplits: 2)
            guard fields.count >= 2, fields[0] == "UUID:" else { return nil }
            return UUID(uuidString: String(fields[1]))
        }
        return Set(identifiers)
    }
}
