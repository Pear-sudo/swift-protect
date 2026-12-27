import Foundation
import MachO

/// Every range is relative to the start of the file, including universal binaries.
struct MachOImage {
    struct Region {
        let section: String
        let bytes: Range<Int>

        static func isRuntimeName(_ section: String) -> Bool {
            ["__objc_methname", "__objc_classname", "__swift5_reflstr"].contains(section)
        }
    }

    let slices: Int
    let regions: [Region]

    static func read(_ file: BinaryContents) throws -> Self? {
        guard file.bytes.count >= 4 else { return nil }
        let magic = try file.number(UInt32.self, at: 0)
        let spans: [Range<Int>]
        switch UInt32(magic) {
        case MH_MAGIC, MH_MAGIC_64, MH_CIGAM, MH_CIGAM_64: spans = [0..<file.bytes.count]
        case FAT_MAGIC, FAT_MAGIC_64, FAT_CIGAM, FAT_CIGAM_64:
            spans = try slices(in: file, magic: UInt32(magic))
        default: return nil
        }
        let regions = try spans.flatMap { try Slice(file: file, span: $0).readRegions() }
        let image = Self(slices: spans.count, regions: regions)
        return image
    }

    private static func slices(in file: BinaryContents, magic: UInt32) throws -> [Range<Int>] {
        let bigEndian = magic == FAT_CIGAM || magic == FAT_CIGAM_64
        let wide = magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64
        let stride = wide ? MemoryLayout<fat_arch_64>.size : MemoryLayout<fat_arch>.size
        let count = try file.number(UInt32.self, at: 4, bigEndian: bigEndian)
        guard (1...128).contains(count) else { throw Failure("Invalid slice count in \(file.name).") }
        var spans: [Range<Int>] = []
        for index in 0..<count {
            let base = MemoryLayout<fat_header>.size + stride * index
            let start = try wide ? file.number(UInt64.self, at: base + 8, bigEndian: bigEndian)
                                 : file.number(UInt32.self, at: base + 8, bigEndian: bigEndian)
            let length = try wide ? file.number(UInt64.self, at: base + 16, bigEndian: bigEndian)
                                  : file.number(UInt32.self, at: base + 12, bigEndian: bigEndian)
            let span = try file.range(at: start, length: length)
            guard start >= MemoryLayout<fat_header>.size + count * stride,
                  !spans.contains(where: { $0.overlaps(span) }) else {
                throw Failure("Overlapping Mach-O slices in \(file.name).")
            }
            spans.append(span)
        }
        return spans
    }

    private struct Slice {
        let file: BinaryContents
        let span: Range<Int>
        let bigEndian: Bool
        let wide: Bool

        init(file: BinaryContents, span: Range<Int>) throws {
            guard span.count >= MemoryLayout<mach_header>.size else { throw Failure("Truncated image \(file.name).") }
            let magic = try UInt32(file.number(UInt32.self, at: span.lowerBound))
            guard [MH_MAGIC, MH_MAGIC_64, MH_CIGAM, MH_CIGAM_64].contains(magic) else {
                throw Failure("Invalid Mach-O magic in \(file.name).")
            }
            self.file = file
            self.span = span
            bigEndian = magic == MH_CIGAM || magic == MH_CIGAM_64
            wide = magic == MH_MAGIC_64 || magic == MH_CIGAM_64
        }

        private func word(_ offset: Int) throws -> Int {
            let value = try file.number(UInt32.self, at: offset, bigEndian: bigEndian)
            return value
        }

        private func region(_ name: String, start: Int, size: Int) throws -> Region {
            guard start <= span.count, size <= span.count - start else {
                throw Failure("Invalid section \(name) in \(file.name).")
            }
            let offset = span.lowerBound + start
            return Region(section: name, bytes: offset..<(offset + size))
        }

        func readRegions() throws -> [Region] {
            var cursor = span.lowerBound + (wide ? MemoryLayout<mach_header_64>.size : MemoryLayout<mach_header>.size)
            let count = try word(span.lowerBound + 16)
            let end = try cursor + word(span.lowerBound + 20)
            guard end <= span.upperBound, count > 0 else { throw Failure("Invalid image \(file.name).") }
            var regions: [Region] = []
            for _ in 0..<count {
                let size = try word(cursor + 4)
                guard size >= 8, cursor + size <= end else { throw Failure("Truncated command in \(file.name).") }
                let command = try Int32(bitPattern: UInt32(word(cursor)))
                switch command {
                case LC_SEGMENT_64, LC_SEGMENT:
                    regions += try sections(at: cursor, size: size, is64: command == LC_SEGMENT_64)
                case LC_SYMTAB:
                    guard size >= MemoryLayout<symtab_command>.size else { throw Failure("Invalid symbol table.") }
                    regions.append(try region("symbols", start: word(cursor + 16), size: word(cursor + 20)))
                case LC_ENCRYPTION_INFO_64, LC_ENCRYPTION_INFO:
                    guard size >= 20, try word(cursor + 16) == 0 else {
                        throw Failure("Cannot inspect encrypted image \(file.name). Use a pre-distribution build.")
                    }
                default: break
                }
                cursor += size
            }
            guard cursor == end, !regions.isEmpty else { throw Failure("Incomplete image \(file.name).") }
            return regions
        }

        private func sections(at start: Int, size: Int, is64: Bool) throws -> [Region] {
            let header = is64 ? MemoryLayout<segment_command_64>.size : MemoryLayout<segment_command>.size
            let stride = is64 ? MemoryLayout<section_64>.size : MemoryLayout<section>.size
            guard size >= header else { throw Failure("Invalid segment in \(file.name).") }
            let count = try word(start + header - 8)
            guard count <= (size - header) / stride else { throw Failure("Invalid sections in \(file.name).") }
            var regions: [Region] = []
            for index in 0..<count {
                let base = start + header + stride * index
                let type = try Int32(word(base + (is64 ? 64 : 56)) & Int(SECTION_TYPE))
                if [S_ZEROFILL, S_GB_ZEROFILL, S_THREAD_LOCAL_ZEROFILL].contains(type) { continue }
                let name = String(decoding: file.bytes[base..<(base + 16)].prefix { $0 != 0 }, as: UTF8.self)
                let length = try is64 ? file.number(UInt64.self, at: base + 40, bigEndian: bigEndian) : word(base + 36)
                let offset = try word(base + (is64 ? 48 : 40))
                if length > 0 { regions.append(try region(name, start: offset, size: length)) }
            }
            return regions
        }
    }
}
