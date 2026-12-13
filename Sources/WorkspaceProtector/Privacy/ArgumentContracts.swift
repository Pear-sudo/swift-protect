import SwiftSyntax

/// Binds a source contract to the exact overload selected by Swift. A receiver
/// named "read" or "write" conveys no protection policy by itself.
struct ArgumentContracts {
    private let selections: [String: [String: LiteralSelection]]
    private let calls: CompiledCalls

    static func bind(_ contracts: SourceContracts, to calls: CompiledCalls) throws -> Self {
        var selections: [String: [String: LiteralSelection]] = [:]
        var unmatched = Set(contracts.arguments.keys)
        if !unmatched.isEmpty {
            for (usr, sites) in calls.declarations {
                guard let site = sites.first(where: { contracts.arguments[$0] != nil }) else { continue }
                guard sites.count == 1 else { throw Failure("Ambiguous annotated overload at \(site.file):\(site.line).") }
                selections[usr] = contracts.arguments[site]
                unmatched.remove(site)
            }
        }
        if let site = unmatched.first {
            throw Failure("Missing compiler definition for an annotated parameter at \(site.file):\(site.line).")
        }
        let bindings = Self(selections: selections, calls: calls)
        return bindings
    }

    func selection(for literal: StringLiteralExprSyntax, file: String, locations: SourceLocationConverter) -> LiteralSelection? {
        guard let argument = literal.parent?.as(LabeledExprSyntax.self),
              let call = argument.parent?.parent?.as(FunctionCallExprSyntax.self),
              let usr = calls.identity(of: call, file: file, locations: locations) else { return nil }

        let label = argument.label?.text ?? "_"
        if label == "_", call.arguments.first != argument { return nil }
        if let rule = selections[usr]?[label] { return rule }
        switch label {
        case "_" where usr.hasPrefix("s:4GRDB16DatabaseMigratorV17registerMigration"): return .migrationIdentifier
        case "message" where usr.hasPrefix("s:4GRDB13DatabaseErrorV"): return .configuredArgument
        case "label" where usr.hasPrefix("s:So17OS_dispatch_queueC8DispatchE5label") || usr.hasPrefix("s:8Dispatch0A5QueueC"): return .configuredArgument
        default: return nil
        }
    }
}
