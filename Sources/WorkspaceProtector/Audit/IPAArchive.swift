import Foundation
import zlib

/// Read only app payloads. Never expand ZIP entries into the filesystem or
/// invoke tools on a path supplied by the archive.
struct IPAArchive {
    private let file: BinaryContents

    init(url: URL) throws {
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        file = BinaryContents(bytes: bytes, name: url.lastPathComponent)
    }

    func visit(_ inspect: (String, Data) throws -> Void) throws {
        let directory = try centralDirectory()
        var cursor = directory.start
        var total = 0
        var seen = Set<String>()
        for _ in 0..<directory.count {
            let entry = try readEntry(at: cursor)
            cursor = entry.next
            guard let path = try applicationPath(entry.path) else { continue }
            guard seen.insert(path.lowercased()).inserted else { throw Failure("Duplicate IPA path \(path).") }
            total += entry.size
            guard entry.size <= 512 * 1024 * 1024, total <= 4 * 1024 * 1024 * 1024 else {
                throw Failure("IPA exceeds scan limits. Audit the original app bundle instead.")
            }
            let contents = try readContents(entry)
            try inspect(path, contents)
        }
        guard cursor == directory.end else { throw Failure("Incomplete IPA directory.") }
    }

    private func applicationPath(_ path: String) throws -> String? {
        guard !path.hasPrefix("/"), !path.contains("\\") else { throw Failure("Invalid IPA path.") }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(".."), !components.contains("."), !components.dropLast().contains("") else {
            throw Failure("Ambiguous IPA path.")
        }
        guard components.count >= 3, components[0] == "Payload", components[1].hasSuffix(".app"),
              !path.hasSuffix("/") else { return nil }
        let relative = components.dropFirst().joined(separator: "/")
        return relative
    }

    private func centralDirectory() throws -> (start: Int, end: Int, count: Int) {
        let last = file.bytes.count - 22
        for end in stride(from: last, through: max(0, last - 65535), by: -1) {
            guard file.bytes[end] == 0x50, try file.number(UInt32.self, at: end) == 0x06054b50,
                  try file.number(UInt16.self, at: end + 20) == last - end else { continue }
            let count = try file.number(UInt16.self, at: end + 10)
            let start = try file.number(UInt32.self, at: end + 16)
            let size = try file.number(UInt32.self, at: end + 12)
            guard try file.number(UInt32.self, at: end + 4) == 0,
                  try file.number(UInt16.self, at: end + 8) == count, count < 65535,
                  start + size == end else { throw Failure("Unsupported split, ZIP64 or malformed IPA.") }
            return (start, end, count)
        }
        throw Failure("Missing IPA directory.")
    }

    private struct Entry {
        let path: String
        let method: Int
        let checksum: Int
        let size: Int
        let compressedSize: Int
        let localHeader: Int
        let next: Int
    }

    private func readEntry(at offset: Int) throws -> Entry {
        guard try file.number(UInt32.self, at: offset) == 0x02014b50,
              try file.number(UInt16.self, at: offset + 8) & 1 == 0,
              try file.number(UInt16.self, at: offset + 34) == 0 else {
            throw Failure("Invalid or encrypted IPA entry.")
        }
        let nameLength = try file.number(UInt16.self, at: offset + 28)
        let extra = try file.number(UInt16.self, at: offset + 30)
        let comment = try file.number(UInt16.self, at: offset + 32)
        let path = try file.text(at: offset + 46, length: nameLength)
        let kind = try file.number(UInt16.self, at: offset + 40) & 0xf000
        guard kind == 0 || kind == 0x8000 || (kind == 0x4000 && path.hasSuffix("/")) else {
            throw Failure("Unsupported linked or special file in IPA.")
        }
        let entry = try Entry(path: path, method: file.number(UInt16.self, at: offset + 10),
                              checksum: file.number(UInt32.self, at: offset + 16),
                              size: file.number(UInt32.self, at: offset + 24),
                              compressedSize: file.number(UInt32.self, at: offset + 20),
                              localHeader: file.number(UInt32.self, at: offset + 42),
                              next: offset + 46 + nameLength + extra + comment)
        return entry
    }

    private func readContents(_ entry: Entry) throws -> Data {
        let header = entry.localHeader
        let nameLength = try file.number(UInt16.self, at: header + 26)
        let extra = try file.number(UInt16.self, at: header + 28)
        guard try file.number(UInt32.self, at: header) == 0x04034b50,
              try file.number(UInt16.self, at: header + 6) & 1 == 0,
              try file.number(UInt16.self, at: header + 8) == entry.method,
              try file.text(at: header + 30, length: nameLength) == entry.path else {
            throw Failure("Inconsistent IPA entry \(entry.path).")
        }
        let span = try file.range(at: header + 30 + nameLength + extra, length: entry.compressedSize)
        let data: Data
        switch entry.method {
        case 0 where entry.compressedSize == entry.size: data = file.bytes.subdata(in: span)
        case 8: data = try inflateEntry(span, size: entry.size)
        default: throw Failure("Unsupported IPA compression for \(entry.path).")
        }
        let checksum = data.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        guard checksum == entry.checksum else { throw Failure("IPA checksum mismatch for \(entry.path).") }
        return data
    }

    private func inflateEntry(_ span: Range<Int>, size: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw Failure("Cannot initialize the IPA decoder.")
        }
        defer { inflateEnd(&stream) }
        var result = Data(count: size + 1)
        let status = file.bytes.withUnsafeBytes { input in
            result.withUnsafeMutableBytes { output in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress! + span.lowerBound)
                stream.avail_in = uInt(span.count)
                stream.next_out = output.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(output.count)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.total_out == size, stream.avail_in == 0 else {
            throw Failure("Invalid compressed IPA payload.")
        }
        result.removeLast()
        return result
    }
}
