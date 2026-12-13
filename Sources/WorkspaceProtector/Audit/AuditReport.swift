import Foundation

struct AuditFile: Codable {
    enum Scope: String, Codable { case ownedImage, additionalImage, unknownImage, resource, nestedBundle }
    let path: String
    let scope: Scope
    let size: Int
    let sha256: String
    let slices: Int
    let inspection: String
}

struct AuditReport: Codable {
    static let version = 1

    struct Summary: Codable {
        let images: Int
        let resources: Int
        let findings: Int
        let new: Int
        let unchanged: Int
        let resolved: Int
        let blocking: Int
        let pendingReview: Int
        let reviewed: Int
        let informational: Int
        let byPriority: [String: Int]
        let bySignal: [String: Int]
    }

    let version: Int
    let format: String
    let coverage: AuditReference.Coverage
    let matchedReleaseMarker: Bool?
    let requiresReview: Bool
    let passed: Bool
    let summary: Summary
    let findings: [AuditFinding]
    let resolvedIDs: [String]
    let unusedReviewIDs: [String]
    let files: [AuditFile]

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(self) + Data("\n".utf8)
        return bytes
    }

    func requirePass() throws {
        if matchedReleaseMarker == false { throw Failure("No identifier from this mapping was observed. Check the release.") }
        guard passed else {
            throw Failure("Semantic audit blocked distribution. Inspect the blocking and pending review findings.")
        }
    }

    var description: String {
        let result = "Inspected \(summary.images) images and \(summary.resources) resources. " +
            "\(summary.new) new, \(summary.unchanged) unchanged, \(summary.resolved) resolved. " +
            "\(summary.blocking) blocking, \(summary.pendingReview) pending review, \(summary.reviewed) reviewed."
        return result
    }
}

/// Baselines establish change history. Only explicit, reasoned decisions
/// carry forward, and a new review file replaces any previous decisions.
struct AuditReview {
    private struct Approval: Decodable {
        let id: String
        let reason: String
    }

    private let requiresReview: Bool
    private let previous: Set<String>
    private let approvals: [String: String]

    init(policy: AuditPolicy, relativeTo directory: URL) throws {
        requiresReview = policy.enforcement == .requireReview
        var findings: [AuditFinding] = []
        if let path = policy.baseline {
            let url = URL(fileURLWithPath: path, relativeTo: directory)
            let report = try JSONDecoder().decode(AuditReport.self, from: Data(contentsOf: url))
            guard report.version == AuditReport.version else { throw Failure("Unsupported semantic audit baseline.") }
            findings = report.findings
        }
        previous = Set(findings.map(\.id))
        let decisions: [Approval]
        if let path = policy.reviews {
            let url = URL(fileURLWithPath: path, relativeTo: directory)
            decisions = try JSONDecoder().decode([Approval].self, from: Data(contentsOf: url))
        } else {
            decisions = findings.compactMap { row in row.reviewReason.map { Approval(id: row.id, reason: $0) } }
        }
        var accepted: [String: String] = [:]
        for decision in decisions {
            let id = decision.id
            let reason = decision.reason.trimmingCharacters(in: .whitespacesAndNewlines)
            guard id.count == 64, id.allSatisfy(\.isHexDigit), !reason.isEmpty, accepted[id] == nil else {
                throw Failure("Each review needs a unique finding ID and a nonempty reason.")
            }
            accepted[id] = reason
        }
        approvals = accepted
    }

    func evaluate(_ observations: AuditFindings, files: [AuditFile], format: String,
                  coverage: AuditReference.Coverage, matchedMarker: Bool?) throws -> AuditReport {
        var findings = try observations.makeFindings()
        for index in findings.indices {
            let id = findings[index].id
            if previous.contains(id) { findings[index].change = .unchanged }
            if findings[index].action == .review { findings[index].reviewReason = approvals[id] }
        }
        findings.sort {
            (rank($0), $0.signal.rawValue, $0.id) < (rank($1), $1.signal.rawValue, $1.id)
        }
        let resolved = previous.subtracting(findings.map(\.id)).sorted()
        let used = findings.filter { $0.reviewReason != nil }.map(\.id)
        let unused = Set(approvals.keys).subtracting(used).sorted()
        let summary = summarize(findings, files: files, resolved: resolved.count)
        let passed = matchedMarker != false && summary.blocking == 0 && (!requiresReview || summary.pendingReview == 0)
        let report = AuditReport(version: AuditReport.version, format: format, coverage: coverage,
                                 matchedReleaseMarker: matchedMarker, requiresReview: requiresReview,
                                 passed: passed, summary: summary, findings: findings, resolvedIDs: resolved,
                                 unusedReviewIDs: unused, files: files.sorted { $0.path < $1.path })
        return report
    }

    private func rank(_ finding: AuditFinding) -> Int {
        switch finding.action {
        case .block: return 0
        case .review where finding.reviewReason != nil: return 3
        case .review: return finding.priority == .high ? 1 : 2
        case .inform: return 4
        }
    }

    private func summarize(_ rows: [AuditFinding], files: [AuditFile], resolved: Int) -> AuditReport.Summary {
        let images = files.filter { $0.slices > 0 }.count
        let new = rows.filter { $0.change == .new }.count
        let counts = Dictionary(grouping: rows, by: \.action).mapValues(\.count)
        let reviewed = rows.filter { $0.reviewReason != nil }.count
        let result = AuditReport.Summary(
            images: images, resources: files.count - images, findings: rows.count,
            new: new, unchanged: rows.count - new, resolved: resolved,
            blocking: counts[.block, default: 0], pendingReview: counts[.review, default: 0] - reviewed,
            reviewed: reviewed, informational: counts[.inform, default: 0],
            byPriority: Dictionary(grouping: rows, by: { $0.priority.rawValue }).mapValues(\.count),
            bySignal: Dictionary(grouping: rows, by: { $0.signal.rawValue }).mapValues(\.count))
        return result
    }
}
