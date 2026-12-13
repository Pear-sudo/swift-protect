import Foundation

enum AuditCommand {
    static func run(_ options: CommandOptions) throws {
        let artifact = try options.input(".app, .xcarchive or .ipa")
        let config = options.file("--config")
        let policy = try config.map(ProjectOverrides.read)?.semanticAudit
        let audit = try options.audit(policy: policy, config: config)
        let report = try audit.inspect(Distribution(artifact: artifact), mapping: options.mapping())
        let bytes = try report.encoded()
        if let output = options.file("--output") {
            guard !output.isInside(artifact) else { throw Failure("Write the report outside the distribution.") }
            try writePrivateReport(bytes, to: output)
        } else {
            try FileHandle.standardOutput.write(contentsOf: bytes)
        }
        FileHandle.standardError.write(Data((report.description + "\n").utf8))
        try report.requirePass()
    }

    private static func writePrivateReport(_ bytes: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw Failure("Cannot create a fresh report at \(url.path): \(String(cString: strerror(errno)))") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try file.write(contentsOf: bytes)
            try file.close()
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
