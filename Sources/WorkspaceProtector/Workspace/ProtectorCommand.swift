import Foundation

enum ProtectorCommand: String, CaseIterable {
    case protect, inspect, audit, decodeLog = "decode-log", importMapping = "import-mapping", completions

    static let help = """
    Usage: swift-protect <command> [options]

      protect         Build and verify a protected copy of a workspace or project
      inspect         Show discovered inputs, targets and build plan as JSON
      audit           Check an app, archive or IPA before distribution
      decode-log      Restore a protected UTF-8 log from a file or standard input
      import-mapping  Convert an older encrypted mapping into private JSON
      completions     Print shell completion definitions

    Example: swift-protect protect MyApp.xcworkspace -o Protected
    Use swift-protect <command> -h or --help for command options.
    """

    private static let projectOptions = ["--scheme", "--configuration", "--source-root", "--platform", "--destination", "--config", "--package-cache"]
    private static let auditOptions = ["--baseline", "--reviews"]
    private static let mappingOptions = ["--release", "--mapping"]

    func parse(_ arguments: ArraySlice<String>) throws -> CommandOptions {
        let keys: [String]
        let flags: Set<String>
        switch self {
        case .protect:
            keys = Self.projectOptions + Self.auditOptions + ["--output", "--release-dir"]
            flags = ["--force", "--require-review", "--no-sign"]
        case .inspect:
            keys = Self.projectOptions
            flags = []
        case .audit:
            keys = Self.mappingOptions + Self.auditOptions + ["--output", "--config"]
            flags = ["--require-review"]
        case .decodeLog:
            keys = Self.mappingOptions
            flags = []
        case .importMapping:
            keys = ["--key-file", "--output"]
            flags = []
        case .completions:
            keys = []
            flags = []
        }
        let options = try CommandOptions(arguments, values: Set(keys), switches: flags)
        return options
    }

    var help: String {
        let project = """
          --scheme <name>          Limit protection to this scheme and its dependencies
          --configuration <name>   Build configuration (Release)
          --platform <platform>    Override the inferred distribution platform, e.g. iOS
          --destination <value>    Full Xcode destination instead of --platform
          --source-root <dir>      Common ancestor for extra sibling dependencies
          --package-cache <dir>    Use an existing resolved Xcode SourcePackages directory
          --config <file>          Optional overrides (otherwise adjacent .swift-protect.json)
        """
        let review = """
          --baseline <file>        Compare to an earlier audit and carry matching reviews
          --reviews <file>         Replace review decisions with a JSON list of IDs and reasons
          --require-review         Also fail on pending reviews. Confirmed violations always fail.
        """
        let mapping = """
          --release <dir>          Select the original release directory
          --mapping <file>         Select mapping.json directly instead of --release
        """
        switch self {
        case .protect:
            return """
            Usage: swift-protect protect <workspace.xcworkspace|project.xcodeproj> [options]
              -o, --output <parent>    Create Release-YYYYMMDD-HHMMSS here (current directory)
              --release-dir <dir>      Choose an exact directory instead of a parent
              -f, --force              Replace a protector release only after successful verification
              --no-sign                Disable signing for the protected build (default: project settings)
            \(project)
            \(review)
            Installable app schemes produce .xcarchive bundles containing the protected apps.
            Runs share package and build caches in .swift-protect-cache beside the releases.
            Keep archives, mapping.json and reports private.
            By default protect apps and their dependencies, or all non-test roots if there are no apps.
            Keep names used by saved data or runtime lookups with @PreserveName from
            the optional SwiftProtect library or the preserve list in .swift-protect.json.
            Use @ProtectLiteralArgument on a function or initializer to protect string
            literals passed by callers. Use @ProtectLiteralArgument("key") to select a parameter.
            Put #protectDirectory(cacheDecryptedStrings: false) in its own Swift file
            to decrypt protected strings on each access in that folder and its subfolders.
            Mark compatible custom logging macros with @ProtectLogger and @ProtectLogMessage.
            See the README migration guide for replacements for older comment settings.
            """
        case .inspect:
            return "Usage: swift-protect inspect <workspace.xcworkspace|project.xcodeproj> [options]\n" + project
        case .audit:
            return """
            Usage: swift-protect audit <app|xcarchive|ipa> [options]
              -o, --output <file>      New report file (default stdout)
              --config <file>          Apply custom semantic audit settings
            \(mapping)
            \(review)
            Without a mapping only artifact inspection is available.
            """
        case .decodeLog:
            return "Usage: swift-protect decode-log [log-file] (--release <dir> | --mapping <file>)\n" +
                mapping + "\nOmit log-file to read stdin. Use one build per input."
        case .importMapping:
            return "Usage: swift-protect import-mapping <mapping.aesgcm> --key-file <Base64-key-file> -o <new-mapping.json>"
        case .completions:
            return "Usage: swift-protect completions zsh\nAfter compinit run: source <(swift-protect completions zsh)"
        }
    }
}
