import Foundation

/// File offsets in ZIP and Mach-O headers are untrusted, including those in
/// otherwise well-formed archives. Keep bounds checks next to the byte reads.
struct BinaryContents {
    let bytes: Data
    let name: String

    func range(at offset: Int, length: Int) throws -> Range<Int> {
        guard offset >= 0, length >= 0, offset <= bytes.count, length <= bytes.count - offset else {
            throw Failure("Invalid byte range in \(name).")
        }
        return offset..<(offset + length)
    }

    func number<T: FixedWidthInteger>(_ type: T.Type, at offset: Int, bigEndian: Bool = false) throws -> Int {
        _ = try range(at: offset, length: MemoryLayout<T>.size)
        let raw = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: type) }
        guard let value = Int(exactly: bigEndian ? T(bigEndian: raw) : T(littleEndian: raw)) else {
            throw Failure("Oversized value in \(name).")
        }
        return value
    }

    func text(at offset: Int, length: Int) throws -> String {
        let span = try range(at: offset, length: length)
        guard let name = String(data: bytes[span], encoding: .utf8), !name.utf8.contains(0) else {
            throw Failure("Invalid path in \(self.name).")
        }
        return name
    }
}
