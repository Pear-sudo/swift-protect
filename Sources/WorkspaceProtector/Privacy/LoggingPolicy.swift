import Foundation
import SwiftSyntax

/// Cooperating macros are selected by their implementation, so new convenience
/// macros inherit the policy without registering each spelling in a profile.
struct LoggingPolicy: Decodable {
    let loggerImplementation: String
    let messageImplementation: String
    let messageLabels: [String: String]?
    let disallowedCalls: Set<String>?

    private enum CodingKeys: String, CodingKey {
        case loggerImplementation, messageImplementation, disallowedCalls
        case messageLabels = "levelAliases"
    }

    struct Declarations {
        private var logger: String?
        private var message: String?
        private var labels: [String: String] = [:]

        mutating func registerLogger(_ implementation: String) throws {
            guard logger == nil || logger == implementation else {
                throw Failure("All @ProtectLogger declarations must use the same implementation.")
            }
            logger = implementation
        }

        mutating func registerMessage(_ implementation: String, name: String, label: String?) throws {
            guard message == nil || message == implementation else {
                throw Failure("All @ProtectLogMessage declarations must use the same implementation.")
            }
            if let label {
                guard labels[name] == nil || labels[name] == label else {
                    throw Failure("Conflicting log labels for #\(name).")
                }
                labels[name] = label
            }
            message = implementation
        }

        func resolve(configured: LoggingPolicy?) throws -> LoggingPolicy? {
            guard logger != nil || message != nil else { return configured }
            guard configured == nil else {
                throw Failure("Choose either SwiftProtect logging annotations or protectedLogging in the configuration file.")
            }
            guard let logger, let message else {
                throw Failure("Custom logging needs both @ProtectLogger and @ProtectLogMessage.")
            }
            let policy = LoggingPolicy(loggerImplementation: logger, messageImplementation: message,
                                       messageLabels: labels, disallowedCalls: nil)
            try policy.validate()
            return policy
        }
    }

    func validate() throws {
        let names = [loggerImplementation, messageImplementation]
        guard Set(names).count == 2, names.allSatisfy({ $0.split(separator: ".").count == 2 }) else {
            throw Failure("Specify distinct module-qualified logger and message implementations.")
        }
    }

    enum Role { case logger, message }

    func roles(in catalog: SourceCatalog, evidence: SemanticEvidence) throws -> [SourceSite: Role] {
        var roles: [SourceSite: Role] = [:]
        for (name, declarations) in catalog.macroIdentifiers.implementations {
            let owned = declarations.filter { evidence.modulesByPath[$0.key.file]?.isEmpty == false }
            guard owned.values.contains(loggerImplementation) || owned.values.contains(messageImplementation) else { continue }
            for site in catalog.macroUses[name] ?? [] {
                let choices = possibleRoles(at: site, declarations: owned, evidence: evidence)
                guard choices.contains(.logger) || choices.contains(.message) else { continue }
                guard choices.count == 1 else { throw Failure("Ambiguous logging macro #\(name) at \(site.file):\(site.line).") }
                roles[site] = choices.contains(.logger) ? .logger : .message
            }
        }
        guard roles.values.contains(.logger), roles.values.contains(.message) else {
            throw Failure("Missing logger or message calls. Check the logging annotations or protectedLogging settings.")
        }
        return roles
    }

    /// Inactive branches have no binding. All declarations with this name
    /// must then agree. A known external call keeps its own behavior.
    private func possibleRoles(at site: SourceSite, declarations: [SourceSite: String],
                               evidence: SemanticEvidence) -> Set<Role?> {
        guard let identities = evidence.bindings[site] else { return Set(declarations.values.map(role)) }
        let roles = identities.map { usr -> Role? in
            guard let declaration = evidence.declarations[usr],
                  let implementation = declarations[declaration.definition] else { return nil }
            return role(of: implementation)
        }
        return Set(roles)
    }

    private func role(of implementation: String) -> Role? {
        switch implementation {
        case loggerImplementation: .logger
        case messageImplementation: .message
        default: nil
        }
    }

    func checkCall(_ call: FunctionCallExprSyntax, in file: String) throws {
        guard let disallowedCalls else { return }
        let name: String
        if let member = call.calledExpression.as(MemberAccessExprSyntax.self),
           let receiver = member.base?.lastToken(viewMode: .sourceAccurate) {
            name = receiver.text + "." + member.declName.baseName.text
        } else {
            name = call.calledExpression.trimmedDescription
        }
        let receiver = name.split(separator: ".").first.map(String.init)
        let blockedReceiver = receiver.map { disallowedCalls.contains($0 + ".*") } ?? false
        if disallowedCalls.contains(name) || blockedReceiver {
            throw Failure("Direct logging call \(name) in \(file). Use a protected macro.")
        }
    }
}
