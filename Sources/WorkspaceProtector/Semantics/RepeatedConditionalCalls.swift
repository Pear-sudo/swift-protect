import SwiftSyntax

/// Removing test builds can leave a second copy of an otherwise indexed call
/// in an inactive conditional branch. Only identical, declaration-free calls
/// in the same conditional can share a rewrite.
struct RepeatedConditionalCalls {
    private struct Branch {
        let callee: SourceSite
        let tokens: [SourceSite]
    }

    private var groups: [[Branch]] = []

    mutating func collect(_ conditional: IfConfigDeclSyntax, file: String, locations: SourceLocationConverter) {
        guard conditional.clauses.count > 1 else { return }
        let expressions = conditional.clauses.compactMap(Self.callExpression)
        guard expressions.count == conditional.clauses.count, let first = expressions.first,
              expressions.dropFirst().allSatisfy({ $0.trimmedDescription == first.trimmedDescription }) else { return }

        func site(of token: TokenSyntax) -> SourceSite {
            let position = locations.location(for: token.positionAfterSkippingLeadingTrivia)
            let site = SourceSite(file: file, line: position.line, column: position.column)
            return site
        }

        var branches: [Branch] = []
        for expression in expressions {
            let call = expression.as(TryExprSyntax.self)?.expression ?? expression
            guard let invocation = call.as(FunctionCallExprSyntax.self),
                  let name = ArgumentCallee.calleeName(invocation.calledExpression) else { return }
            let tokens = invocation.tokens(viewMode: .sourceAccurate).map(site)
            branches.append(Branch(callee: site(of: name), tokens: tokens))
        }
        groups.append(branches)
    }

    private static func callExpression(_ clause: IfConfigClauseSyntax) -> ExprSyntax? {
        guard let statements = clause.elements?.as(CodeBlockItemListSyntax.self), statements.count == 1,
              let expression = statements.first?.item.as(ExprSyntax.self) else { return nil }
        let body = expression.as(TryExprSyntax.self)?.expression ?? expression
        guard let call = body.as(FunctionCallExprSyntax.self),
              call.trailingClosure == nil, isReference(call.calledExpression),
              call.arguments.allSatisfy({ isReference($0.expression) }) else { return nil }
        return expression
    }

    private static func isReference(_ expression: ExprSyntax) -> Bool {
        if expression.is(DeclReferenceExprSyntax.self) { return true }
        guard let member = expression.as(MemberAccessExprSyntax.self), let base = member.base else { return false }
        return isReference(base)
    }

    func bind(in evidence: inout SemanticEvidence) {
        for group in groups {
            let indexed = group.filter { evidence.calls.targets(of: .named($0.callee)) != nil }
            guard indexed.count == 1, let active = indexed.first,
                  let targets = evidence.calls.targets(of: .named(active.callee)), targets.count == 1,
                  case .function(let usr) = targets.first, evidence.declarations[usr] != nil,
                  evidence.bindings[active.callee] == [usr] else { continue }

            for branch in group where branch.callee != active.callee {
                guard branch.tokens.count == active.tokens.count,
                      branch.tokens.allSatisfy({ evidence.bindings[$0] == nil }) else { continue }
                evidence.calls.recordEquivalentCall(at: branch.callee, to: active.callee)
                for (original, copy) in zip(active.tokens, branch.tokens) {
                    guard let identities = evidence.bindings[original] else { continue }
                    evidence.bindings[copy] = identities
                    for identity in identities { evidence.sites[identity, default: []].insert(copy) }
                }
            }
        }
    }
}
