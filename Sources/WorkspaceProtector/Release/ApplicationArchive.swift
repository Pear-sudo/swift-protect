import Foundation

/// One top-level app per Xcode archive. Keep paths relative to the release
/// so they remain valid after publishing a replacement with --force.
struct ApplicationArchive: Encodable {
    let scheme: String
    let destination: String
    let product: String

    private var bundle: String { (product as NSString).lastPathComponent }
    var filename: String { (bundle as NSString).deletingPathExtension + ".xcarchive" }
    var applicationPath: String { filename + "/Products/Applications/" + bundle }

    func validate(alongside archives: [Self]) throws {
        try ReleasePolicy.validatePaths([product, scheme])
        guard !scheme.contains("/"), !archives.contains(where: { $0.scheme == scheme }) else {
            throw Failure("Choose a distinct archive scheme for each app. Check the scheme name \(scheme).")
        }
        guard !archives.contains(where: { $0.filename.caseInsensitiveCompare(filename) == .orderedSame }) else {
            throw Failure("Multiple apps would write \(filename). Use distinct product names.")
        }
    }

    /// Xcode can successfully produce a generic archive with no distributable
    /// app. Require the declared application and the planned bundle to agree.
    func validateOutput(in release: URL) throws {
        struct ArchiveInfo: Decodable {
            struct Properties: Decodable { let ApplicationPath: String }
            let ApplicationProperties: Properties?
        }
        let archive = release.appendingPathComponent(filename)
        let info = archive.appendingPathComponent("Info.plist")
        let app = release.appendingPathComponent(applicationPath)
        guard archive.isInside(release), info.isInside(archive), app.isInside(archive),
              let data = try? Data(contentsOf: info),
              let metadata = try? PropertyListDecoder().decode(ArchiveInfo.self, from: data),
              metadata.ApplicationProperties?.ApplicationPath == "Applications/" + bundle,
              FileManager.default.fileExists(atPath: app.path) else {
            throw Failure("Expected \(bundle) in \(filename). Check the Archive action and Skip Install settings for \(scheme).")
        }
    }
}
