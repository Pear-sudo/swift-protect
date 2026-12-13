import Foundation

struct AuditPolicy: Decodable {
    enum Enforcement: String, Decodable { case blockFailures, requireReview }
    var enforcement: Enforcement?
    var forbiddenText: [String]?
    var baseline: String?
    var reviews: String?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case enforcement, forbiddenText, baseline, reviews
    }

    func validate(keys: Set<String>) throws {
        let unknown = keys.subtracting(CodingKeys.allCases.map(\.rawValue))
        guard unknown.isEmpty else { throw Failure("Unknown semanticAudit settings \(unknown.sorted()).") }
        guard forbiddenText?.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) != true,
              baseline?.isEmpty != true, reviews?.isEmpty != true else { throw Failure("Empty semanticAudit setting.") }
    }
}
