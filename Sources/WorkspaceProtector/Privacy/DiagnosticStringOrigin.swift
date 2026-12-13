import Foundation

/// A diagnostic can have the same spelling as runtime metadata or a message
/// compiled into a linked package. Require evidence from this product before
/// attributing a match to either source.
struct DiagnosticStringOrigin {
    private let executable: URL
    private let products: URL
    private let ownedModules: Set<String>
    private var metadataRanges: [Range<Int>]?

    init(executable: URL, products: URL, ownedModules: Set<String>) {
        self.executable = executable
        self.products = products
        self.ownedModules = ownedModules
    }

    mutating func isMetadata(_ range: Range<Int>, in bytes: Data) throws -> Bool {
        if metadataRanges == nil { metadataRanges = try readMetadataRanges(in: bytes) }
        let contained = metadataRanges?.contains(where: { $0.contains(range) }) == true
        return contained
    }

    private func readMetadataRanges(in bytes: Data) throws -> [Range<Int>] {
        let file = BinaryContents(bytes: bytes, name: executable.lastPathComponent)
        let image = try MachOImage.read(file)
        let ranges = image?.regions.filter(\.isRuntimeName).map(\.bytes) ?? []
        return ranges
    }

    /// A match in an owned object, an unknown input, or an ambiguous link
    /// manifest prevents an exemption. Only record the package object names.
    func dependencyObjects(containing text: Data) throws -> [String] {
        let build = products.deletingLastPathComponent()
        let intermediates = build.appendingPathComponent("Intermediates.noindex")
        let relative = executable.canonical.pathComponents.dropFirst(products.canonical.pathComponents.count)
        guard let configuration = relative.first, let list = linkFileList(in: intermediates, configuration: configuration)
        else { return [] }
        // Xcode writes one path per line for native targets. Package targets
        // can use a single line. Keep spaces within individual paths intact.
        let contents = try String(contentsOf: list, encoding: .utf8)
        let inputs = contents.replacingOccurrences(of: ".o /", with: ".o\n/").split(whereSeparator: \.isNewline)
        let packageDirectory = products.canonical.appendingPathComponent(configuration)
        var dependencies: Set<String> = []
        var hasLocalInput = false
        for input in inputs {
            let object = URL(fileURLWithPath: String(input)).canonical
            guard object.pathExtension == "o", object.isInside(build),
                  FileManager.default.fileExists(atPath: object.path) else { return [] }
            let local = object.isInside(intermediates)
            hasLocalInput = hasLocalInput || local
            let objectBytes = try Data(contentsOf: object, options: .mappedIfSafe)
            guard objectBytes.range(of: text) != nil else { continue }
            let module = object.deletingPathExtension().lastPathComponent
            guard !local, !ownedModules.contains(module), object.deletingLastPathComponent().path == packageDirectory.path
            else { return [] }
            dependencies.insert(object.lastPathComponent)
        }
        return hasLocalInput ? dependencies.sorted() : []
    }

    private func linkFileList(in intermediates: URL, configuration: String) -> URL? {
        let expected = executable.lastPathComponent + ".LinkFileList"
        guard let files = FileManager.default.enumerator(at: intermediates, includingPropertiesForKeys: nil) else {
            return nil
        }
        var match: URL?
        for case let file as URL in files where file.lastPathComponent == expected {
            guard file.pathComponents.contains(configuration), file.isInside(intermediates) else { continue }
            if match != nil { return nil }
            match = file
        }
        return match
    }
}
