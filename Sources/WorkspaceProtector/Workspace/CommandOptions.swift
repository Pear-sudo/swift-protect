import Foundation

/// Each command explicitly declares which paths, switches and values it accepts.
struct CommandOptions {
    private var values: [String: String] = [:]
    private var switches: Set<String> = []
    private(set) var operands: [String] = []

    init(_ arguments: ArraySlice<String>, values allowed: Set<String>, switches flags: Set<String> = []) throws {
        var remaining = arguments
        while let argument = remaining.popFirst() {
            if argument == "--" {
                operands += remaining
                break
            }
            if !argument.hasPrefix("-") {
                operands.append(argument)
                continue
            }
            let option = Self.aliases[argument] ?? argument
            if flags.contains(option), switches.insert(option).inserted { continue }
            guard allowed.contains(option), values[option] == nil,
                  let value = remaining.popFirst(), !value.isEmpty, !value.hasPrefix("-") else {
                throw Failure("Unknown, incomplete or repeated option \(argument). See --help.")
            }
            values[option] = value
        }
    }

    private static let aliases = ["-o": "--output", "-f": "--force"]

    func value(_ option: String) -> String? { values[option] }
    func has(_ flag: String) -> Bool { switches.contains(flag) }

    func file(_ option: String) -> URL? {
        let url = values[option].map { URL(fileURLWithPath: $0).standardizedFileURL }
        return url
    }

    func input(_ description: String) throws -> URL {
        guard operands.count == 1, let path = operands.first, !path.isEmpty else {
            throw Failure("Expected one \(description). See --help.")
        }
        let url = URL(fileURLWithPath: path).canonical
        return url
    }

    func mapping() throws -> URL? {
        guard let directory = file("--release") else { return file("--mapping") }
        guard file("--mapping") == nil else { throw Failure("Choose --mapping or --release.") }
        let url = directory.appendingPathComponent(ReleaseMapping.filename)
        return url
    }

    func audit(policy: AuditPolicy?, config: URL?) throws -> SemanticAudit {
        var policy = policy ?? AuditPolicy()
        if has("--require-review") { policy.enforcement = .requireReview }
        if let path = file("--baseline") { policy.baseline = path.path }
        if let path = file("--reviews") { policy.reviews = path.path }
        let directory = config?.deletingLastPathComponent() ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let audit = try SemanticAudit(policy: policy, relativeTo: directory)
        return audit
    }
}
