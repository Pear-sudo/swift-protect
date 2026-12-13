import Foundation
import SwiftParser
import SwiftSyntax

/// Only compiler-resolved APIs may change a call. A same-named user function
/// can write a file, return a value, or have a completely unrelated purpose.
enum StandardLogging {
    case console
    case formatted, levelThenFormat
    case message
    case category

    static func resolve(_ name: String, usr: String) -> Self? {
        if name == "print", usr.hasPrefix("s:s5print") { return .console }
        if name == "debugPrint", usr.hasPrefix("s:s10debugPrint") { return .console }
        if name == "NSLog", usr.hasPrefix("s:10Foundation5NSLog") || usr == "c:@F@NSLog" { return .formatted }
        if name == "os_log", usr.hasPrefix("s:2os0A4_log") {
            if usr.contains("OSLogMessage") { return .message }
            guard usr.contains("StaticString") else { return nil }
            return usr.contains("4type_") ? .formatted : .levelThenFormat
        }

        let logger = usr.hasPrefix("s:2os6LoggerV") || usr.hasPrefix("s:5OSLog6LoggerV")
        if logger, ["trace", "debug", "info", "notice", "warning", "error", "critical", "fault", "log"].contains(name) {
            return .message
        }
        let legacy = usr.hasPrefix("s:So9OS_os_logC0B0E9subsystem8category")
        if logger && ["Logger", "init"].contains(name) || legacy && ["OSLog", "init"].contains(name) {
            return .category
        }
        return nil
    }

    func arguments(of call: FunctionCallExprSyntax) -> [LabeledExprSyntax] {
        let unlabeled = call.arguments.filter { $0.label == nil }
        switch self {
        case .console: return Array(unlabeled)
        case .message: return Array(unlabeled.suffix(1))
        case .formatted: return Array(unlabeled.prefix(1))
        case .levelThenFormat: return Array(unlabeled.dropFirst().prefix(1))
        case .category:
            return call.arguments.compactMap { ["category", "subsystem"].contains($0.label?.text) ? $0 : nil }
        }
    }
}

/// Keep every conversion, including its OSLog privacy qualifiers and argument
/// ordering. An unrecognized conversion leaves the entire call unchanged.
struct LogFormat {
    let literals: [String]
    private let conversions: [String]

    static func parse(_ format: String) throws -> Self? {
        let conversion = try NSRegularExpression(
            pattern: #"%(\{[A-Za-z0-9_.,: =-]+\})?([0-9]+\$)?[-+ #0']*([0-9]+|\*([0-9]+\$)?)?(\.([0-9]+|\*([0-9]+\$)?)?)?(hh|ll|[hlqztjL])?[@diuoxXfFeEgGaAcCsSp]"#
        )
        var literals = [""]
        var conversions: [String] = []
        var cursor = format.startIndex
        while let percent = format[cursor...].firstIndex(of: "%") {
            literals[literals.count - 1] += format[cursor..<percent]
            if format[percent...].hasPrefix("%%") {
                literals[literals.count - 1] += "%"
                cursor = format.index(percent, offsetBy: 2)
                continue
            }
            guard let match = conversion.firstMatch(in: format, options: .anchored, range: NSRange(percent..., in: format)),
                  let range = Range(match.range, in: format) else { return nil }
            conversions.append(String(format[range]))
            literals.append("")
            cursor = range.upperBound
        }
        literals[literals.count - 1] += format[cursor...]
        let result = Self(literals: literals, conversions: conversions)
        return result
    }

    func encoded(id: String) -> String {
        guard !conversions.isEmpty else { return id }
        let delimiter = DiagnosticMapping.fieldDelimiter(for: id)
        let format = id + delimiter + conversions.joined(separator: delimiter) + delimiter
        return format
    }
}

struct LoggingReport: Encodable {
    struct Unprotected: Encodable {
        let file: String
        let line: Int
        let column: Int
        let api: String
        let reason: String
    }

    var macroEvents = 0
    var standardEvents = 0
    var preservedCalls = 0
    var unprotected: [Unprotected] = []

    mutating func record(_ api: String, at site: SourceSite, reason: String) {
        let entry = Unprotected(file: site.file, line: site.line, column: site.column, api: api, reason: reason)
        unprotected.append(entry)
    }
}
