import Foundation

/// Restores source locations, categories and message templates locally. Never
/// interpret a field as another event, even if its value contains an identifier.
struct LogDecoder {
    let mapping: DiagnosticMapping

    func decode(_ text: String) throws -> String {
        let aliases = try NSRegularExpression(pattern: #"\b[ESCF][0-9a-f]{24}\b"#)
        var cursor = text.startIndex
        var output = ""
        while let match = aliases.firstMatch(in: text, range: NSRange(cursor..., in: text)),
              let range = Range(match.range, in: text) {
            output += text[cursor..<range.lowerBound]
            let id = String(text[range])
            cursor = range.upperBound
            if let event = mapping.events[id] {
                let fields = try values(in: text, cursor: &cursor, id: id, count: event.literals.count - 1)
                output += try render(event, fields: fields, id: id)
            } else if let path = mapping.sourceFiles[id + ".swift"], text[cursor...].hasPrefix(".swift") {
                cursor = text.index(cursor, offsetBy: 6)
                output += path
            } else if let name = mapping.subsystems[id] ?? mapping.categories[id] {
                output += name
            } else {
                throw Failure("Unknown diagnostic ID \(id). Check the release mapping.")
            }
        }
        output += text[cursor...]
        return output
    }

    private func values(in text: String, cursor: inout String.Index, id: String, count: Int) throws -> [String]? {
        guard count >= 0 else { throw Failure("Invalid template for \(id).") }
        if text[cursor...].hasPrefix("[") {
            guard let end = text[cursor...].firstIndex(of: "]"),
                  let bytes = Data(base64Encoded: String(text[text.index(after: cursor)..<end])),
                  let fields = try? JSONDecoder().decode([String].self, from: bytes) else {
                throw Failure("Invalid file log payload for \(id).")
            }
            cursor = text.index(after: end)
            return fields
        }

        // OSLog supplies formatted fields, including its own privacy redactions.
        let boundary = DiagnosticMapping.fieldDelimiter(for: id)
        guard text[cursor...].hasPrefix(boundary) else { return nil }
        cursor = text.index(cursor, offsetBy: boundary.count)
        var fields: [String] = []
        for _ in 0..<count {
            guard let end = text[cursor...].range(of: boundary) else { throw Failure("Truncated log event \(id).") }
            fields.append(String(text[cursor..<end.lowerBound]))
            cursor = end.upperBound
        }
        return fields
    }

    private func render(_ event: DiagnosticMapping.Event, fields: [String]?, id: String) throws -> String {
        guard fields == nil || fields?.count == event.literals.count - 1 else {
            throw Failure("Field count does not match the template for \(id).")
        }
        var result = "[\(event.level) \(event.file):\(event.line):\(event.column)] "
        for (index, literal) in event.literals.enumerated() {
            if index > 0 { result += fields?[index - 1] ?? "{\(index - 1)}" }
            result += literal
        }
        return result
    }
}
