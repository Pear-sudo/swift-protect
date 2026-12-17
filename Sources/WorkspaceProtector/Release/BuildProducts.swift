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
    let release: URL
    var archives: [ApplicationArchive] = []

    private var build: URL { derivedData.appendingPathComponent("Build") }
    private var intermediates: URL { build.appendingPathComponent("Intermediates.noindex") }

    /// Archives already live in the release. Preserve regular build products
    /// (including their resource bundles and dSYMs) without the intermediates.
    func saveStandaloneBuilds(for plan: BuildPlan) throws {
        let schemes = plan.builds.flatMap(\.schemes)
        guard schemes.count > archives.count else { return }
        let products = build.appendingPathComponent("Products")
        let destination = release.appendingPathComponent("VerifiedBuild/Build/Products")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: products, to: destination)
    }

    func locate(_ path: String) throws -> BuiltProduct {
        let components = path.split(separator: "/")
        guard let configuration = components.first else { throw Failure("Missing product path.") }
        let app = components.firstIndex(where: { $0.hasSuffix(".app") }).map { components[...$0].joined(separator: "/") }
        if let app, let archive = archives.first(where: { $0.product == app }) {
            let binary = try archivedProduct(path, configuration: String(configuration), archive: archive)
            return binary
        }

        let products = build.appendingPathComponent("Products")
        let executable = products.appendingPathComponent(path).canonical
        if app == nil, !archives.isEmpty, !FileManager.default.fileExists(atPath: executable.path) {
            let binary = try archiveDependency(path, configuration: String(configuration))
            return binary
        }
        let application = app.map { products.appendingPathComponent($0) }
        guard executable.isInside(products), application?.isInside(products) != false else {
            throw Failure("Product resolves outside build directory: \(path)")
        }
        let directory = products.appendingPathComponent(String(configuration))
        let product = BuiltProduct(path: path, executable: executable, application: application,
                                   symbolsDirectory: directory, configurationDirectory: directory,
                                   intermediates: intermediates)
        return product
    }

    /// Read every executable inside the app from the archive, including
    /// embedded extensions and frameworks. Only link evidence comes from DerivedData.
    private func archivedProduct(_ path: String, configuration: String, archive: ApplicationArchive) throws -> BuiltProduct {
        let application = release.appendingPathComponent(archive.applicationPath)
        let suffix = path.dropFirst(archive.product.count + 1)
        let executable = application.appendingPathComponent(String(suffix)).canonical
        let symbols = release.appendingPathComponent(archive.filename + "/dSYMs")
        guard executable.isInside(application), symbols.isInside(release.appendingPathComponent(archive.filename)) else {
            throw Failure("Invalid archived product \(path).")
        }
        let work = try archiveIntermediates(for: archive)
        let product = BuiltProduct(path: path, executable: executable, application: application, symbolsDirectory: symbols,
                                   configurationDirectory: work.appendingPathComponent("BuildProductsPath/" + configuration),
                                   intermediates: work.appendingPathComponent("IntermediateBuildFilesPath"))
        return product
    }

    /// Xcode retains standalone copies of skipped-install targets in the
    /// archive build directory. They have their own baseline identity checks.
    private func archiveDependency(_ path: String, configuration: String) throws -> BuiltProduct {
        var match: BuiltProduct?
        for archive in archives {
            let work = try archiveIntermediates(for: archive)
            let products = work.appendingPathComponent("BuildProductsPath")
            let executable = products.appendingPathComponent(path).canonical
            guard FileManager.default.fileExists(atPath: executable.path) else { continue }
            guard executable.isInside(work) else { throw Failure("Invalid archive dependency \(path).") }
            if let match {
                guard FileManager.default.contentsEqual(atPath: match.executable.path, andPath: executable.path) else {
                    throw Failure("Multiple archive builds produced different copies of \(path).")
                }
                continue
            }
            let directory = products.appendingPathComponent(configuration)
            match = BuiltProduct(path: path, executable: executable, application: nil, symbolsDirectory: directory,
                                 configurationDirectory: directory, intermediates: work.appendingPathComponent("IntermediateBuildFilesPath"))
        }
        guard let product = match else { throw Failure("Missing archive dependency \(path).") }
        return product
    }

    private func archiveIntermediates(for archive: ApplicationArchive) throws -> URL {
        let work = intermediates.appendingPathComponent("ArchiveIntermediates/" + archive.scheme)
        guard work.isInside(derivedData) else { throw Failure("Invalid archive intermediates for \(archive.scheme).") }
        return work
    }
}
