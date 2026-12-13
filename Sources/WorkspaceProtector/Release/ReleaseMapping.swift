import CryptoKit
import Foundation

/// Release mappings stay on the developer's machine, outside the staged workspace.
enum ReleaseMapping {
    static let filename = "mapping.json"

    static func read(at url: URL) throws -> Data {
        guard url.pathExtension != "aesgcm" else {
            throw Failure("Convert the old encrypted file with swift-protect import-mapping first.")
        }
        let data = try Data(contentsOf: url)
        return data
    }

    static func write(_ plan: RenamePlan, diagnostics: DiagnosticMapping?, auditSources: AuditSources?,
                      to url: URL) throws {
        struct Payload: Encodable {
            let version: Int
            let entries: [RenameEntry]
            let argumentLabels: [RenamedFunctionLabel]
            let tupleLabels: [RenamedFunctionLabel]
            let diagnostics: DiagnosticMapping?
            let auditSources: AuditSources?
        }
        let payload = Payload(version: diagnostics == nil ? 1 : 2, entries: plan.entries,
                              argumentLabels: plan.argumentLabels, tupleLabels: plan.tupleLabels,
                              diagnostics: diagnostics, auditSources: auditSources)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(payload)
        try writePrivate(data, to: url, replacing: true)
    }

    /// Migration is explicit. No release operation reads a decryption key.
    static func importLegacy(_ input: URL, keyFile: URL, output: URL) throws {
        let encoded = try String(contentsOf: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let bytes = Data(base64Encoded: encoded), bytes.count == 32 else {
            throw Failure("Expected a Base64-encoded 32-byte legacy key.")
        }
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: input))
        let plaintext = try AES.GCM.open(box, using: SymmetricKey(data: bytes))
        struct Header: Decodable { let version: Int; let entries: [RenameEntry] }
        let header = try JSONDecoder().decode(Header.self, from: plaintext)
        guard (1...2).contains(header.version) else { throw Failure("Unsupported legacy mapping version.") }
        try writePrivate(plaintext, to: output, replacing: false)
    }

    private static func writePrivate(_ data: Data, to output: URL, replacing: Bool) throws {
        let temporary = output.deletingLastPathComponent().appendingPathComponent(".mapping-\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw Failure("Cannot create a private mapping in \(output.deletingLastPathComponent().path).") }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.close()
        let flags = replacing ? 0 : UInt32(RENAME_EXCL)
        guard renamex_np(temporary.path, output.path, flags) == 0 else {
            throw Failure("Cannot save \(output.path): \(String(cString: strerror(errno)))")
        }
    }
}
