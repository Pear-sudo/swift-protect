import Foundation

/// Structured values use a logical location. A byte offset would be misleading
/// for escaped JSON, binary plists or transcoded text.
struct DistributionText {
    let file: BinaryContents

    typealias ObserveBytes = (_ value: String, _ section: String, _ offset: Int) throws -> Void
    typealias ObserveResource = (_ value: String, _ section: String, _ position: AuditPosition) throws -> Void

    func visitImage(_ image: MachOImage, observe: ObserveBytes) throws {
        for region in image.regions {
            switch region.section {
            case "__ustring": try utf16(region.bytes, observe: observe)
            case "__cstring", "__const", "__oslogstring", "__swift5_reflstr", "__objc_methname",
                 "__objc_classname", "__objc_methtype", "__swift5_typeref", "__swift5_fieldmd",
                 "__constg_swiftt", "__swift5_capture", "__data", "symbols":
                try utf8(region.bytes, section: region.section, observe: observe)
            default: break
            }
        }
    }

    func visitResource(_ observe: ObserveResource) throws -> String {
        if try visitStructuredResource(observe) { return "structured" }
        let ext = (file.name as NSString).pathExtension.lowercased()
        if ["json", "plist", "strings", "stringsdict", "xcprivacy", "actionsdata"].contains(ext) {
            try observe(file.name, "unparsedResource", .file)
        }
        let text: String?
        if file.bytes.starts(with: [0xff, 0xfe]) || file.bytes.starts(with: [0xfe, 0xff]) {
            text = String(data: file.bytes, encoding: .utf16)
        } else if !file.bytes.prefix(4096).contains(0), file.bytes.count <= 16 * 1024 * 1024 {
            text = String(data: file.bytes, encoding: .utf8)
        } else { text = nil }
        if let text {
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            for (index, line) in lines.enumerated() where !line.isEmpty {
                try observe(String(line), "text", .line(index + 1))
            }
            return "text"
        }
        try utf8(file.bytes.indices, section: "binaryResource") { value, section, offset in
            try observe(value, section, .byte(offset))
        }
        return "binaryStrings"
    }

    /// Returns false for files without decodable keys and values. The baseline
    /// comparison only needs structured resources, so it can skip binary assets.
    func visitStructuredResource(_ observe: ObserveResource) throws -> Bool {
        let ext = (file.name as NSString).pathExtension.lowercased()
        guard let object = structured(ext) else { return false }
        try visit(object, observe: observe)
        return true
    }

    private func structured(_ ext: String) -> Any? {
        if ["json", "actionsdata", "geojson"].contains(ext) {
            return try? JSONSerialization.jsonObject(with: file.bytes, options: .fragmentsAllowed)
        }
        if ["plist", "strings", "stringsdict", "xcprivacy", "entitlements"].contains(ext) ||
            file.bytes.starts(with: "bplist00".utf8) {
            return try? PropertyListSerialization.propertyList(from: file.bytes, format: nil)
        }
        return nil
    }

    private func visit(_ object: Any, depth: Int = 0, observe: ObserveResource) throws {
        guard depth < 128 else { throw Failure("Excessive resource nesting in \(file.name).") }
        if let dictionary = object as? [String: Any] {
            for (key, value) in dictionary {
                try observe(key, "resourceKey", .file)
                try visit(value, depth: depth + 1, observe: observe)
            }
        } else if let array = object as? [Any] {
            for value in array { try visit(value, depth: depth + 1, observe: observe) }
        } else if let text = object as? String {
            try observe(text, "resourceValue", .file)
        }
    }

    private func utf8(_ range: Range<Int>, section: String, observe: ObserveBytes) throws {
        try file.bytes.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var cursor = range.lowerBound
            while cursor < range.upperBound {
                let start = cursor
                let zero = memchr(base + start, 0, range.upperBound - start)
                let end = zero.map { base.distance(to: UnsafeRawPointer($0)) } ?? range.upperBound
                cursor = end + 1
                guard end - start >= 3, bytes[start] >= 9 else { continue }
                let buffer = UnsafeRawBufferPointer(start: base + start, count: end - start)
                guard let value = String(bytes: buffer, encoding: .utf8) else { continue }
                try observe(value, section, start)
            }
        }
    }

    private func utf16(_ range: Range<Int>, observe: ObserveBytes) throws {
        var start = range.lowerBound
        for end in stride(from: start, through: range.upperBound, by: 2) {
            let last = end + 1 >= range.upperBound
            guard last || (file.bytes[end] == 0 && file.bytes[end + 1] == 0) else { continue }
            if end - start >= 6, let value = String(data: file.bytes[start..<end], encoding: .utf16LittleEndian) {
                try observe(value, "__ustring", start)
            }
            start = end + 2
        }
    }
}
