import Foundation

/// Scans runtime images independently of the symbol check. Matching debug
/// information is private and is intentionally excluded from this scan.
struct DiagnosticInspection: Encodable {
    let product: String
    let sourceAliases: Int
    let eventIDs: Int
    let categoryIDs: Int
    let remainingSourceFiles: [String]
    let remainingTemplates: [String]
    let possibleCategoryMatches: [String]

    var passed: Bool { remainingSourceFiles.isEmpty && remainingTemplates.isEmpty }

    static func inspect(product: String, directory: URL, mapping: DiagnosticMapping,
                        modules: Set<String>) throws -> Self {
        let binary = directory.appendingPathComponent(product)
        guard binary.isInside(directory) else { throw Failure("Invalid diagnostic product path \(product).") }
        let contents = try Data(contentsOf: binary, options: .mappedIfSafe)
        let index = SourceFilenameIndex.build(modules: modules, originals: mapping.sourceFiles.values)
        let filenames = Set(index.names(in: contents).values)
        let leaks = mapping.sourceFiles.filter { filenames.contains(URL(fileURLWithPath: $0.value).lastPathComponent) }
        let templates = mapping.events.filter { hasTemplate($0.value, in: contents) }
        // A category can also be a user-facing word or a database table.
        // Report exact string matches separately without labeling them leaks.
        let categories = mapping.categories.filter { contents.range(of: Data(("\0" + $0.value + "\0").utf8)) != nil }
        let result = Self(product: product, sourceAliases: filenames.intersection(mapping.sourceFiles.keys).count,
                          eventIDs: count(mapping.events.keys, in: contents),
                          categoryIDs: count(mapping.categories.keys, in: contents),
                          remainingSourceFiles: leaks.keys.sorted(), remainingTemplates: templates.keys.sorted(),
                          possibleCategoryMatches: categories.keys.sorted())
        return result
    }

    private static func count(_ ids: some Sequence<String>, in contents: Data) -> Int {
        let present = ids.filter { contents.range(of: Data($0.utf8)) != nil }
        return present.count
    }

    private static func hasTemplate(_ event: DiagnosticMapping.Event, in bytes: Data) -> Bool {
        // Ignore empty interpolation gaps and avoid treating a short fragment
        // such as " at " anywhere in the app as a message. Check short static
        // messages as whole strings and longer templates by their longest part.
        guard let longest = event.literals.max(by: { $0.utf8.count < $1.utf8.count }), !longest.isEmpty else { return false }
        if longest.utf8.count < 16 {
            guard event.literals.count == 1 else { return false }
            return bytes.range(of: Data(("\0" + longest + "\0").utf8)) != nil
        }
        let found = bytes.range(of: Data(longest.utf8)) != nil
        return found
    }
}

/// Swift file IDs, absolute paths and separate directory strings occur in
/// both build products and archived images. Apply the same ownership rules.
struct SourceFilenameIndex {
    private let modules: Set<String>
    private let paths: [String: [String]]

    static func build(modules: Set<String>, originals: some Sequence<String>) -> Self {
        let paths = Dictionary(grouping: originals, by: { URL(fileURLWithPath: $0).lastPathComponent })
        let index = Self(modules: modules, paths: paths)
        return index
    }

    func originalNames(in data: Data) -> [Int: String] {
        guard !paths.isEmpty else { return [:] }
        let originals = names(in: data).filter { paths[$0.value] != nil }
        return originals
    }

    /// Includes generated aliases so build verification can count their uses.
    func names(in data: Data) -> [Int: String] {
        var names: [Int: String] = [:]
        let suffix = Data(".swift\0".utf8)
        var cursor = data.startIndex
        while let range = data.range(of: suffix, in: cursor..<data.endIndex) {
            cursor = range.upperBound
            let start = stringStart(before: range.lowerBound, in: data)
            let string = String(decoding: data[start..<(cursor - 1)], as: UTF8.self)
            let parts = string.split(separator: "/", omittingEmptySubsequences: false)
            // Swift's short file IDs also include files from linked dependencies.
            if parts.count == 2 && !modules.contains(String(parts[0])) { continue }
            guard let last = parts.last else { continue }
            let name = String(last)
            if let candidates = paths[name],
               let path = absolutePath(of: string, startingAt: start, in: data),
               !candidates.contains(where: { path.hasSuffix("/" + $0) }) { continue }
            names[start] = name
        }
        return names
    }

    // The linker can store a source directory and its basename as two
    // consecutive NUL-terminated strings. A dependency may share the basename.
    private func absolutePath(of filename: String, startingAt start: Int, in data: Data) -> String? {
        if filename.hasPrefix("/") { return filename }
        guard !filename.contains("/"), start >= 2, data[start - 2] == 0x2F else { return nil }
        let directoryStart = stringStart(before: start - 1, in: data)
        guard data[directoryStart] == 0x2F else { return nil }
        let path = String(decoding: data[directoryStart..<(start - 1)], as: UTF8.self) + filename
        return path
    }

    private func stringStart(before offset: Int, in data: Data) -> Int {
        var start = offset
        while start > 0 && data[start - 1] != 0 { start -= 1 }
        return start
    }
}
