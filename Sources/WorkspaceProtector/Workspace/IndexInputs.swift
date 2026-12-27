import CryptoKit
import Foundation

/// Xcode tracks edits within a build. Its index can also retain units from
/// sources and modules that a later build no longer compiles. Reuse those
/// units only while target membership and the compilation context agree.
struct IndexInputs: Codable {
    private let context: Data
    private let sourceDigests: [String: Data]

    static func capture(for build: WorkspaceBuild, catalog: SourceCatalog) throws -> Self {
        var hash = SHA256()
        hash.update(data: try build.discovery.encoded())
        hash.update(data: try Command.run("xcodebuild", ["-version"], capture: true))
        hash.update(data: try Command.run("--find", ["swiftc"], capture: true))
        hash.update(data: Data((build.policy.packageCache ?? build.cache.packages).path.utf8))
        try hashSettings(in: build.stage.source, into: &hash)
        // Changing a macro implementation can change the index of any caller
        // even when none of the application's own source files changed.
        for path in build.discovery.buildDependencyFiles.sorted() {
            let file = build.stage.source.appendingPathComponent(path)
            hash.update(data: Data(SHA256.hash(data: try Data(contentsOf: file))))
        }

        var digests: [String: Data] = [:]
        for path in build.discovery.productionSources {
            let file = build.stage.source.appendingPathComponent(path)
            digests[path] = try catalog.digest(of: file)
        }
        let inputs = Self(context: Data(hash.finalize()), sourceDigests: digests)
        return inputs
    }

    private static func hashSettings(in directory: URL, into hash: inout SHA256) throws {
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for entry in entries.sorted(by: { $0.path < $1.path }) {
            let info = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isSymbolicLink != true else { throw Failure("Unexpected link in staged inputs: \(entry.path)") }
            if info.isDirectory == true {
                try hashSettings(in: entry, into: &hash)
            } else if ["Package.resolved", "Package.swift", "contents.xcworkspacedata"].contains(entry.lastPathComponent)
                        || ["pbxproj", "xcconfig", "xcscheme"].contains(entry.pathExtension) {
                hash.update(data: Data(entry.path.utf8))
                hash.update(data: Data(SHA256.hash(data: try Data(contentsOf: entry))))
            }
        }
    }

    /// Removing the stamp first prevents a cancelled build from authorizing
    /// reuse. Files restored with old timestamps still need fresh records.
    func prepare(_ cache: WorkspaceCache) throws -> Set<String> {
        let stamp = cache.indexInputs
        let previous = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: stamp))
        let files = FileManager.default
        if files.fileExists(atPath: stamp.path) { try files.removeItem(at: stamp) }
        guard let previous, previous.context == context,
              files.fileExists(atPath: cache.indexBuild.path), files.fileExists(atPath: cache.indexStore.path) else {
            for path in [cache.indexBuild, cache.indexStore, cache.verifiedBuild] where files.fileExists(atPath: path.path) {
                try files.removeItem(at: path)
            }
            print("Preparing fresh compilation caches.")
            return []
        }

        let changed = try refreshEditedFiles(since: previous, in: cache.original)
        print("Reusing compilation caches. Changed Swift files: \(changed.count).")
        return changed
    }

    private func refreshEditedFiles(since previous: Self, in original: URL) throws -> Set<String> {
        var changed = Set<String>()
        for (path, digest) in sourceDigests where previous.sourceDigests[path] != digest {
            let file = original.appendingPathComponent(path)
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            changed.insert(file.canonical.path)
        }
        return changed
    }

    func markIndexed(in cache: WorkspaceCache) throws {
        try JSONEncoder().encode(self).write(to: cache.indexInputs, options: .atomic)
    }
}
