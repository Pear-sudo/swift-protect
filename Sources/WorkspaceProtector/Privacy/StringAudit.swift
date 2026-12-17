import Foundation

/// Source positions refer to the unmodified workspace. Literal bytes stay in
/// memory during verification and never enter the JSON report.
struct StringAudit: Encodable {
    struct Entry: Encodable {
        let file: String
        let line: Int
        let column: Int
        let selection: LiteralSelection
        let lifetime: LiteralLifetime?
    }

    private(set) var discovered = 0
    private(set) var protected = 0
    private(set) var protectedByCategory: [String: Int] = [:]
    private(set) var preservedByReason: [String: Int] = [:]
    private(set) var literals: [Entry] = []
    private var protectedParts: [Data: [Int]] = [:]
    private(set) var products: [StringInspection] = []

    private enum CodingKeys: CodingKey {
        case discovered, protected, protectedByCategory, preservedByReason, literals, products
    }

    mutating func inspect(_ plan: BuildPlan, in output: BuildProducts) throws {
        let modules = Set(plan.modules)
        products = try plan.products.map {
            try StringInspection.inspect(product: output.locate($0), modules: modules,
                                         protectedParts: protectedParts, literals: literals)
        }
    }

    mutating func record(_ selection: LiteralSelection, at site: SourceSite,
                         parts: [String], lifetime: LiteralLifetime) {
        let index = literals.count
        let entry = Entry(file: site.file, line: site.line, column: site.column,
                          selection: selection, lifetime: selection.isProtected ? lifetime : nil)
        literals.append(entry)
        discovered += 1
        guard selection.isProtected else {
            preservedByReason[selection.rawValue, default: 0] += 1
            return
        }

        protected += 1
        protectedByCategory[selection.rawValue, default: 0] += 1
        for part in parts where !part.isEmpty {
            let bytes = Data(part.utf8)
            // Short gaps between fields such as " = " cannot identify a query.
            guard parts.count == 1 || bytes.count >= StringInspection.minimumFragmentBytes else { continue }
            if protectedParts[bytes]?.last != index { protectedParts[bytes, default: []].append(index) }
        }
    }
}
