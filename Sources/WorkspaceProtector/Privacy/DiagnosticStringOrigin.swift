import Foundation

/// A diagnostic can have the same spelling as runtime metadata or a message
/// compiled into a linked package. Require evidence from this product before
/// attributing a match to either source.
struct DiagnosticStringOrigin {
    private let product: BuiltProduct
    private let ownedModules: Set<String>
    private var metadataRanges: [Range<Int>]?

    init(product: BuiltProduct, ownedModules: Set<String>) {
        self.product = product
        self.ownedModules = ownedModules
    }

    mutating func isMetadata(_ range: Range<Int>, in bytes: Data) throws -> Bool {
        if metadataRanges == nil { metadataRanges = try readMetadataRanges(in: bytes) }
        let contained = metadataRanges?.contains(where: { $0.contains(range) }) == true
        return contained
    }

    private func readMetadataRanges(in bytes: Data) throws -> [Range<Int>] {
        let file = BinaryContents(bytes: bytes, name: product.executable.lastPathComponent)
        let image = try MachOImage.read(file)
        let ranges = image?.regions.filter(\.isRuntimeName).map(\.bytes) ?? []
        return ranges
    }

    /// A match in an owned object, an unknown input, or an ambiguous link
    /// manifest prevents an exemption. Only record the package object names.
    func dependencyObjects(containing text: Data) throws -> [String] {
        let intermediates = product.intermediates
        let build = intermediates.deletingLastPathComponent()
        let packageDirectory = product.configurationDirectory
        guard let list = linkFileList(in: intermediates, configuration: packageDirectory.lastPathComponent) else { return [] }
        // Xcode writes one path per line for native targets. Package targets
        // can use a single line. Keep spaces within individual paths intact.
        let contents = try String(contentsOf: list, encoding: .utf8)
        let inputs = contents.replacingOccurrences(of: ".o /", with: ".o\n/").split(whereSeparator: \.isNewline)
        var dependencies: Set<String> = []
        var hasLocalInput = false
        for input in inputs {
            // Archive builds link package objects through symlinks into
            // UninstalledProducts. Check the linker path and the resolved file.
            let linkInput = URL(fileURLWithPath: String(input)).standardizedFileURL
            let object = linkInput.canonical
            guard object.pathExtension == "o", object.isInside(build),
                  FileManager.default.fileExists(atPath: object.path) else { return [] }
            let package = linkInput.deletingLastPathComponent().canonical.path == packageDirectory.canonical.path
            let local = !package && object.isInside(intermediates)
            hasLocalInput = hasLocalInput || local
            let objectBytes = try Data(contentsOf: object, options: .mappedIfSafe)
            guard objectBytes.range(of: text) != nil else { continue }
            let module = object.deletingPathExtension().lastPathComponent
            guard package, !ownedModules.contains(module) else { return [] }
            dependencies.insert(object.lastPathComponent)
        }
        return hasLocalInput ? dependencies.sorted() : []
    }

    private func linkFileList(in intermediates: URL, configuration: String) -> URL? {
        let expected = product.executable.lastPathComponent + ".LinkFileList"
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
