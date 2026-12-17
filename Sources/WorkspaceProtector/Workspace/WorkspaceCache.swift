import CryptoKit
import Foundation

/// One writer owns a workspace's checkouts and Xcode state until its release
/// has been published. The kernel releases the lock even after a crash.
final class WorkspaceCache {
    static let folderName = ".swift-protect-cache"
    private let lock: FileHandle
    let directory: URL

    private init(directory: URL, lock: FileHandle) {
        self.directory = directory
        self.lock = lock
    }

    var packages: URL { directory.appendingPathComponent("SourcePackages") }
    var original: URL { directory.appendingPathComponent("Original") }
    var protected: URL { directory.appendingPathComponent("Protected") }
    var discoveryBuild: URL { directory.appendingPathComponent("DiscoveryBuild") }
    var indexBuild: URL { directory.appendingPathComponent("IndexBuild") }
    var indexStore: URL { directory.appendingPathComponent("IndexStore") }
    var verifiedBuild: URL { directory.appendingPathComponent("VerifiedBuild") }
    var indexInputs: URL { directory.appendingPathComponent("IndexInputs.json") }

    private var previousPins: URL { directory.appendingPathComponent("Package.resolved") }

    /// Let Xcode obtain missing revisions when the lockfile changes. Only
    /// suppress routine upstream checks after Xcode has resolved these pins.
    func hasResolved(_ pins: URL) -> Bool {
        let state = packages.appendingPathComponent("workspace-state.json")
        let files = FileManager.default
        return files.fileExists(atPath: state.path) && files.contentsEqual(atPath: pins.path, andPath: previousPins.path)
    }

    func recordResolution(_ pins: URL) throws {
        guard FileManager.default.fileExists(atPath: pins.path) else { return }
        try Data(contentsOf: pins).write(to: previousPins, options: .atomic)
    }

    static func acquire(for project: ProjectInput, beside release: URL, outside inputs: [URL]) throws -> WorkspaceCache {
        let parent = release.deletingLastPathComponent().appendingPathComponent(folderName)
        try ReleaseDestination.validate(parent, outside: inputs + [release])
        try prepareRoot(parent)

        let bundle = project.root.appendingPathComponent(project.policy.workspace)
        let key = SHA256.hash(data: Data(bundle.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let directory = parent.appendingPathComponent(key)
        try createPrivateDirectory(directory)
        let lock = try acquireLock(in: directory)
        let cache = WorkspaceCache(directory: directory, lock: lock)
        if let explicit = project.policy.packageCache {
            guard explicit.path == cache.packages.path || !explicit.isInside(directory) else {
                throw Failure("Choose a package cache outside the protector's working directories.")
            }
        } else {
            try createPrivateDirectory(cache.packages)
        }
        try cache.prepareWorkingDirectories()
        return cache
    }

    private static func prepareRoot(_ parent: URL) throws {
        try createPrivateDirectory(parent)
        let ignore = parent.appendingPathComponent(".gitignore")
        if !FileManager.default.fileExists(atPath: ignore.path) {
            do { try Data("*\n".utf8).write(to: ignore, options: .withoutOverwriting) }
            catch CocoaError.fileWriteFileExists { } // Another workspace created it concurrently.
        }
    }

    /// Recreate the inputs at the same paths, keeping file modification dates
    /// from the checkout. Removed files and old random names must disappear.
    private func prepareWorkingDirectories() throws {
        for path in [original, protected, discoveryBuild, indexBuild, indexStore, verifiedBuild, indexInputs, previousPins] {
            guard path.canonical.path == path.path else { throw Failure("Unexpected cache symlink at \(path.path).") }
        }
        for path in [original, protected] where FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
    }

    private static func createPrivateDirectory(_ directory: URL) throws {
        if mkdir(directory.path, 0o700) == 0 { return }
        var info = stat()
        guard errno == EEXIST, lstat(directory.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw Failure("Expected a private, owner-only cache directory at \(directory.path).")
        }
    }

    private static func acquireLock(in directory: URL) throws -> FileHandle {
        let path = directory.appendingPathComponent("lock").path
        let flags = O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
        let descriptor = open(path, flags, 0o600)
        guard descriptor >= 0 else {
            if errno == EWOULDBLOCK { throw Failure("Another release is using \(directory.path).") }
            throw Failure("Cannot lock \(path): \(String(cString: strerror(errno)))")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return handle
    }
}
