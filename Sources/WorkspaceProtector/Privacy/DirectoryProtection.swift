import Foundation
import SwiftParser
import SwiftProtectSyntax
import SwiftSyntax

/// A setting applies to the physical folder containing its declaration.
struct DirectoryProtection {
    private var filesByDirectory: [String: String] = [:]
    private var lifetimes: [String: LiteralLifetime] = [:]

    var configurationFiles: Set<String> { Set(filesByDirectory.values) }

    static func resolve(in build: WorkspaceBuild, catalog: SourceCatalog, using evidence: SemanticEvidence) throws -> Self {
        var settings = Self()
        for directory in build.policy.protectedStrings?.onDemandDirectories ?? [] {
            settings.lifetimes[directory] = .onDemand
        }

        let sites = catalog.macroUses["protectDirectory", default: []].sorted { $0.file < $1.file }
        for site in sites {
            guard evidence.modulesByPath[site.file]?.isEmpty == false,
                  try evidence.isSwiftProtectMarker(at: site) else { continue }
            let file = URL(fileURLWithPath: site.file)
            let path = build.stage.relativePath(file)
            let options = try readConfiguration(file, path: path)
            try settings.record(options, at: path)
        }
        return settings
    }

    /// The nearest explicit choice wins, including an opt-in to caching
    /// below a folder that decrypts on every access.
    func lifetime(for path: String) -> LiteralLifetime {
        guard !lifetimes.isEmpty else { return .cached }
        var directory = (path as NSString).deletingLastPathComponent
        while !directory.isEmpty {
            if let lifetime = lifetimes[directory] { return lifetime }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return lifetimes[""] ?? .cached
    }

    private mutating func record(_ options: DirectoryOptions, at path: String) throws {
        let directory = (path as NSString).deletingLastPathComponent
        if let previous = filesByDirectory[directory] {
            throw Failure("Use one #protectDirectory per directory. Found both \(previous) and \(path).")
        }
        filesByDirectory[directory] = path
        if let cache = options.cacheDecryptedStrings {
            lifetimes[directory] = cache ? .cached : .onDemand
        }
    }

    /// Removing a file is safe only when the entire file is configuration.
    /// Imports that re-export a module can affect other source files.
    private static func readConfiguration(_ file: URL, path: String) throws -> DirectoryOptions {
        let tree = Parser.parse(source: try String(contentsOf: file, encoding: .utf8))
        let statements = tree.statements.filter { statement in
            guard let imported = statement.item.as(ImportDeclSyntax.self) else { return true }
            return !imported.attributes.isEmpty || !imported.modifiers.isEmpty
        }
        guard !tree.hasError, statements.count == 1,
              let marker = statements.first?.item.asProtocol((any FreestandingMacroExpansionSyntax).self),
              marker.macroName.identifier?.name == "protectDirectory" else {
            throw Failure("\(path) must contain only plain imports, comments and one top-level #protectDirectory. Move other code to a separate file.")
        }
        do {
            let options = try DirectoryOptions.read(marker)
            return options
        } catch {
            throw Failure("\(path): \(error)")
        }
    }
}
