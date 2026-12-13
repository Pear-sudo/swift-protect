import Foundation
import SwiftSyntax

/// Cooperating macros are selected by their implementation, so new convenience
/// macros inherit the policy without registering each spelling in a profile.
struct LoggingPolicy: Decodable {
    let loggerImplementation: String
    let messageImplementation: String
    let levelAliases: [String: String]?
    let disallowedCalls: Set<String>?

    func validate() throws {
        let names = [loggerImplementation, messageImplementation]
        guard Set(names).count == 2, names.allSatisfy({ $0.split(separator: ".").count == 2 }) else {
            throw Failure("Specify distinct module-qualified logger and message implementations.")
        }
    }

    enum Role { case logger, message }

    func roles(in identifiers: MacroIdentifiers, evidence: SemanticEvidence) throws -> [String: Role] {
        var roles: [String: Role] = [:]
        for (name, declarations) in identifiers.implementations {
            let owned = declarations.filter { evidence.modulesByPath[$0.key.file]?.isEmpty == false }
            let implementations = Set(owned.values)
            let logger = implementations.contains(loggerImplementation)
            guard logger || implementations.contains(messageImplementation) else { continue }
            guard implementations.count == 1 else { throw Failure("Ambiguous logging macro #\(name).") }
            roles[name] = logger ? .logger : .message
        }
        guard roles.values.contains(.logger), roles.values.contains(.message) else {
            throw Failure("Missing indexed logger or message implementation. Check protectedLogging.")
        }
        return roles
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
