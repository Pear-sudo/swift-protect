import Foundation

/// A product keeps the same logical path in both builds. Xcode can put its
/// executable, matching dSYM and linker inputs in different directories.
struct BuiltProduct {
    let path: String
    let executable: URL
    let application: URL?
    let symbolsDirectory: URL
    let configurationDirectory: URL
    let intermediates: URL
}

struct BuildProducts {
    let derivedData: URL

    func locate(_ path: String) throws -> BuiltProduct {
        let build = derivedData.appendingPathComponent("Build")
        let products = build.appendingPathComponent("Products")
        let executable = products.appendingPathComponent(path).canonical
        guard executable.isInside(products), let configuration = path.split(separator: "/").first else {
            throw Failure("Product resolves outside build directory: \(path)")
        }

        let directory = products.appendingPathComponent(String(configuration))
        var application: URL?
        let components = path.split(separator: "/")
        if let app = components.firstIndex(where: { $0.hasSuffix(".app") }) {
            application = products.appendingPathComponent(components[...app].joined(separator: "/"))
            guard application?.isInside(products) == true else { throw Failure("Invalid bundle \(path).") }
        }
        let product = BuiltProduct(path: path, executable: executable, application: application,
                                   symbolsDirectory: directory, configurationDirectory: directory,
                                   intermediates: build.appendingPathComponent("Intermediates.noindex"))
        return product
    }
}
