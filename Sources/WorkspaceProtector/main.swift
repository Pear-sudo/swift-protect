import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())

private func decodeLog(_ mappingFile: URL, inputFile: String?) throws {
    let mapping = try DiagnosticMapping.read(from: mappingFile)
    let input = try inputFile.map { try Data(contentsOf: URL(fileURLWithPath: $0)) } ?? FileHandle.standardInput.readDataToEndOfFile()
    guard let text = String(data: input, encoding: .utf8) else { throw Failure("Expected a UTF-8 log.") }
    let decoded = try LogDecoder(mapping: mapping).decode(text)
    try FileHandle.standardOutput.write(contentsOf: Data(decoded.utf8))
}

private func execute(_ command: ProtectorCommand, arguments: ArraySlice<String>) async throws {
    let options = try command.parse(arguments)
    switch command {
    case .protect, .inspect:
        let input = try options.input("Xcode workspace or project")
        let project = try ProjectInput.resolve(input, options: options)
        if command == .inspect {
            let data = try WorkspaceBuild.preview(project)
            try FileHandle.standardOutput.write(contentsOf: data + Data("\n".utf8))
            return
        }
        let destination = try ReleaseDestination.choose(options)
        let audit = try options.audit(policy: project.policy.semanticAudit, config: project.config)
        try await ReleasePipeline.run(project, output: destination, audit: audit)
    case .audit:
        try AuditCommand.run(options)
    case .decodeLog:
        guard let mapping = try options.mapping(), options.operands.count <= 1 else {
            throw Failure("Specify --release or --mapping and at most one UTF-8 log.")
        }
        try decodeLog(mapping, inputFile: options.operands.first)
    case .importMapping:
        guard let key = options.file("--key-file"), let output = options.file("--output") else {
            throw Failure("Specify --key-file and -o for legacy import.")
        }
        try ReleaseMapping.importLegacy(options.input("encrypted mapping"), keyFile: key, output: output)
    case .completions:
        guard options.operands == ["zsh"] else { throw Failure("Expected completions zsh.") }
        print(ProtectorCommand.zshCompletion)
    }
}

do {
    if arguments.isEmpty || arguments == ["-h"] || arguments == ["--help"] || arguments == ["help"] {
        print(ProtectorCommand.help)
    } else if let name = arguments.first, let command = ProtectorCommand(rawValue: name) {
        let tail = arguments.dropFirst()
        if tail.contains("--help") || tail.contains("-h") {
            print(command.help)
        } else {
            try await execute(command, arguments: tail)
        }
    } else if arguments.count == 2 && arguments.first == "help", let command = ProtectorCommand(rawValue: arguments[1]) {
        print(command.help)
    } else {
        throw Failure("Unknown command. Run swift-protect --help.")
    }
} catch {
    FileHandle.standardError.write(Data("swift-protect: \(error)\n".utf8))
    exit(1)
}
