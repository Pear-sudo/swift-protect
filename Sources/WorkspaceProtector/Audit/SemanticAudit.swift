import Foundation

/// One scanner serves build products and packaged distributions. It never
/// loads a bundle, launches a binary or consults an external service.
struct SemanticAudit {
    private let review: AuditReview
    private let forbidden: [String]

    init(policy: AuditPolicy, relativeTo directory: URL) throws {
        review = try AuditReview(policy: policy, relativeTo: directory)
        forbidden = policy.forbiddenText ?? []
    }

    func inspect(_ distribution: Distribution, mapping: URL?) throws -> AuditReport {
        let reference = try mapping.map(AuditReference.init(mapping:)) ?? AuditReference()
        var scan = Scan(reference: reference, forbidden: forbidden)
        try distribution.visit { file, image in try scan.inspect(file, image: image) }
        let report = try review.evaluate(scan.observations, files: scan.files, format: distribution.format,
                                         coverage: reference.coverage, matchedMarker: mapping == nil ? nil : scan.matchedMarker)
        return report
    }

    private struct Scan {
        let reference: AuditReference
        let forbidden: [String]
        var observations = AuditFindings()
        var files: [AuditFile] = []
        var matchedMarker = false
        var baselineSQL: [String: Int] = [:]

        mutating func inspect(_ file: BinaryContents, image: MachOImage?) throws {
            let digest = AuditDigest.of(file.bytes)
            let scope = reference.sources.scope(of: file.name, isImage: image != nil)
            observations.register(file.name, scope: scope)
            inspectForbiddenBytes(file)
            let inspection: String
            if let image {
                try inspectImage(image, file: file, digest: digest, scope: scope)
                inspection = "machO"
            } else {
                if let signal = AuditClassifier.resource(file.name) {
                    record(signal, file.name, file: file.name, section: "resourcePath", position: .file)
                }
                let unchanged = reference.sources.isUnchangedResource(file.name, digest: digest)
                inspection = try DistributionText(file: file).visitResource { value, section, position in
                    observe(value, file: file.name, section: section, position: position, unchangedResource: unchanged)
                }
            }
            let entry = AuditFile(path: file.name, scope: scope, size: file.bytes.count, sha256: digest,
                                  slices: image?.slices ?? 0, inspection: inspection)
            files.append(entry)
        }

        private mutating func inspectImage(_ image: MachOImage, file: BinaryContents, digest: String,
                                           scope: AuditFile.Scope) throws {
            let originals = reference.filenames?.originalNames(in: file.bytes) ?? [:]
            for (offset, name) in originals.sorted(by: { $0.key < $1.key }) {
                record(.originalFilename, name, file: file.name, section: "fileBytes", position: .byte(offset))
            }

            baselineSQL = scope == .additionalImage ? reference.sources.baselineSQL(for: file.name) : [:]
            defer { baselineSQL = [:] }
            let dependencies = reference.sources.dependencies(in: digest)
            try DistributionText(file: file).visitImage(image) { value, section, offset in
                if !matchedMarker, reference.containsMarker(in: value) { matchedMarker = true }
                if originals[offset] != nil { return }
                observe(value, file: file.name, section: section, position: .byte(offset), dependencies: dependencies[offset])
            }
        }

        private mutating func inspectForbiddenBytes(_ file: BinaryContents) {
            for term in forbidden {
                for encoding in [String.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian] {
                    guard let bytes = term.data(using: encoding), let range = file.bytes.range(of: bytes) else { continue }
                    record(.forbiddenText, term, file: file.name, section: "fileBytes", position: .byte(range.lowerBound))
                    break
                }
            }
        }

        private mutating func observe(_ value: String, file: String, section: String, position: AuditPosition,
                                      dependencies: [String]? = nil, unchangedResource: Bool = false) {
            if section == "symbols" {
                if let name = reference.originalName(in: value) {
                    record(.originalSymbol, name, file: file, section: section, position: position)
                }
                return
            }
            if let term = forbidden.first(where: { value.contains($0) }) {
                record(.forbiddenText, term, file: file, section: section, position: position)
                return
            }
            guard value.utf8.count >= 3, value.utf8.count <= 65536 else { return }
            let digest = AuditDigest.of(value)
            var origins = reference.sources.matches(for: digest)
            if origins.isEmpty && AuditClassifier.generated(value) { return }
            if unchangedResource, origins.contains(where: \.isLiteralArgument) {
                origins.insert(SourceOrigin(.unchangedResource, "identical file at the same path before protection"))
            }
            if let dependencies {
                for name in dependencies { origins.insert(SourceOrigin(.linkedObject, name)) }
            }
            guard var signal = AuditClassifier.classify(value, section: section, origins: origins) else { return }
            if signal == .protectedLiteral, let count = baselineSQL[section + "/" + digest], count > 0 {
                baselineSQL[section + "/" + digest] = count - 1
                signal = .dependency
                origins.insert(SourceOrigin(.additionalImage, "same SQL in this image and section before protection"))
            }
            let protected = origins.contains { $0.role == .protectedString }
            let preview = protected ? nil : AuditClassifier.preview(value, signal: signal)
            observations.record(signal, digest: digest, preview: preview, sources: origins,
                                in: file, section: section, position: position)
        }

        private mutating func record(_ signal: AuditSignal, _ value: String, file: String, section: String,
                                     position: AuditPosition) {
            let digest = AuditDigest.of(value)
            let sources = reference.sources.matches(for: digest)
            let preview = AuditClassifier.preview(value, signal: signal)
            observations.record(signal, digest: digest, preview: preview, sources: sources,
                                in: file, section: section, position: position)
        }
    }
}
