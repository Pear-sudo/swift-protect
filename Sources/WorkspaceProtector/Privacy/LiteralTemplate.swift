import Foundation
import SwiftParser
import SwiftSyntax

struct SourceEdit {
    let range: Range<Int>
    let replacement: String
}

struct LiteralEdits {
    var replacements: [SourceEdit] = []
    var declarations = ""
}

/// The literal parts of a string alternate with the original interpolation
/// expressions. Only the parts can be replaced, so compiler offsets inside
/// the expressions stay valid through the name rewrite.
struct LiteralTemplate {
    let literal: StringLiteralExprSyntax

    func parts() throws -> [String] {
        var parts: [String] = []
        var segments: [StringLiteralSegmentListSyntax.Element] = []
        for segment in literal.segments {
            if segment.is(ExpressionSegmentSyntax.self) {
                parts.append(try decode(segments))
                segments.removeAll(keepingCapacity: true)
            } else {
                segments.append(segment)
            }
        }
        parts.append(try decode(segments))
        return parts
    }

    /// Delegate escaping, raw delimiters and multiline indentation to SwiftParser.
    private func decode(_ segments: [StringLiteralSegmentListSyntax.Element]) throws -> String {
        var copy = literal
        copy.segments = StringLiteralSegmentListSyntax(segments)
        guard let value = copy.representedLiteralValue else { throw Failure("Cannot decode a string literal.") }
        return value
    }

    func edits(for id: String) -> [SourceEdit] {
        let changes = replaceParts { $0 == 0 ? "~sp1:" + id : "" }
        return changes
    }

    func directLogEdits(for id: String) -> [SourceEdit] {
        let hasFields = literal.segments.contains { $0.is(ExpressionSegmentSyntax.self) }
        let delimiter = hasFields ? DiagnosticMapping.fieldDelimiter(for: id) : ""
        let changes = replaceParts { ($0 == 0 ? id : "") + delimiter }
        return changes
    }

    func edits(referencing expressions: [String]) -> [SourceEdit] {
        if expressions.count == 1 {
            let range = literal.positionAfterSkippingLeadingTrivia.utf8Offset..<literal.endPositionBeforeTrailingTrivia.utf8Offset
            return [SourceEdit(range: range, replacement: expressions[0])]
        }
        let changes = replaceParts { expressions[$0].isEmpty ? "" : "\\(" + expressions[$0] + ")" }
        return changes
    }

    private func replaceParts(_ render: (Int) -> String) -> [SourceEdit] {
        let multiline = literal.openingQuote.tokenKind == .multilineStringQuote
        var prefix = multiline ? "\"\"\"\n" : "\""
        var edits: [SourceEdit] = []
        var start = literal.positionAfterSkippingLeadingTrivia.utf8Offset
        for field in literal.segments.compactMap({ $0.as(ExpressionSegmentSyntax.self) }) {
            let end = field.leftParen.endPositionBeforeTrailingTrivia.utf8Offset
            let replacement = prefix + render(edits.count) + "\\("
            edits.append(SourceEdit(range: start..<end, replacement: replacement))
            start = field.rightParen.endPositionBeforeTrailingTrivia.utf8Offset
            prefix = ""
        }
        let end = literal.endPositionBeforeTrailingTrivia.utf8Offset
        let suffix = multiline ? "\n\"\"\"" : "\""
        edits.append(SourceEdit(range: start..<end, replacement: prefix + render(edits.count) + suffix))
        return edits
    }
}
