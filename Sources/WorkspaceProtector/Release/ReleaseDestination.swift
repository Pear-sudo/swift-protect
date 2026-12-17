import Foundation

/// Only verified replacements may displace an existing release. The temporary
/// build is a sibling so macOS can exchange both directories atomically.
enum ReleaseDestination {
    case timestamped(parent: URL)
    case exact(URL)
    case replace(URL)

    static func choose(_ options: CommandOptions) throws -> Self {
        if let exact = options.file("--release-dir") {
            guard options.file("--output") == nil else { throw Failure("Choose -o or --release-dir.") }
            let directory = exact.deletingLastPathComponent().canonical.appendingPathComponent(exact.lastPathComponent)
            guard directory.path != "/" else { throw Failure("Invalid release directory.") }
            return options.has("--force") ? .replace(directory) : .exact(directory)
        }
        guard !options.has("--force") else { throw Failure("-f requires --release-dir.") }
        let parent = options.file("--output") ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        return .timestamped(parent: parent.canonical)
    }

    private static let marker = ".swift-protect-release"

    func reserve(outside inputs: [URL]) throws -> URL {
        let candidate: URL
        switch self {
        case .timestamped(let parent):
            let date = DateFormatter()
            date.locale = Locale(identifier: "en_US_POSIX")
            date.dateFormat = "yyyyMMdd-HHmmss"
            candidate = parent.appendingPathComponent("Release-" + date.string(from: Date()))
        case .exact(let directory), .replace(let directory):
            try Self.validate(directory, outside: inputs)
            candidate = try workingDirectory(for: directory)
        }
        guard !candidate.pathComponents.contains(WorkspaceCache.folderName) else {
            throw Failure("Choose a release directory outside the workspace cache.")
        }
        try Self.validate(candidate, outside: inputs)
        try FileManager.default.createDirectory(at: candidate.deletingLastPathComponent(), withIntermediateDirectories: true)
        var directory = candidate
        var suffix = 1
        while mkdir(directory.path, 0o700) != 0 {
            guard errno == EEXIST, case .timestamped = self else {
                throw Failure("Cannot reserve \(directory.path): \(String(cString: strerror(errno))). Use --release-dir and -f to replace a release.")
            }
            suffix += 1
            directory = candidate.deletingLastPathComponent().appendingPathComponent(candidate.lastPathComponent + "-\(suffix)")
            try Self.validate(directory, outside: inputs)
        }
        try Data("*\n".utf8).write(to: directory.appendingPathComponent(".gitignore"), options: .withoutOverwriting)
        try Data("1\n".utf8).write(to: directory.appendingPathComponent(Self.marker), options: .withoutOverwriting)
        let reserved = directory.canonical
        return reserved
    }

    static func validate(_ directory: URL, outside inputs: [URL]) throws {
        for input in inputs {
            guard input.standardized.path == input.canonical.path else {
                throw Failure("A selected input traverses a symlink: \(input.path)")
            }
            guard directory.canonical.path != input.path, !directory.isInside(input), !input.isInside(directory) else {
                throw Failure("Choose an output directory outside every selected input.")
            }
        }
    }

    private func workingDirectory(for directory: URL) throws -> URL {
        guard case .replace = self, FileManager.default.fileExists(atPath: directory.path) else { return directory }
        try requireRelease(directory)
        let sibling = directory.deletingLastPathComponent().appendingPathComponent(".replacement-\(UUID().uuidString)")
        return sibling
    }

    private func requireRelease(_ directory: URL) throws {
        let marker = directory.appendingPathComponent(Self.marker)
        guard directory.canonical.path == directory.path, marker.canonical.path == marker.path,
              (try? Data(contentsOf: marker)) == Data("1\n".utf8) else {
            throw Failure("Refusing to replace a symlink or an unrelated directory at \(directory.path).")
        }
    }

    func publish(_ output: URL) throws -> URL {
        guard case .replace(let previous) = self, previous.canonical.path != output.canonical.path else { return output }
        try requireRelease(previous)
        guard renamex_np(output.path, previous.path, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure("Cannot exchange releases. The verified replacement remains at \(output.path).")
        }
        do { try FileManager.default.removeItem(at: output) }
        catch { FileHandle.standardError.write(Data("Previous release remains at \(output.path): \(error)\n".utf8)) }
        return previous
    }
}
