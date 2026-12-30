import Darwin
import Foundation
import MachO

/// ``ImageResolving`` over this process's dyld image list. Runs off the main thread, when a
/// report or a stall's stack is resolved (it walks load commands and allocates).
public nonisolated struct DyldImageResolver: ImageResolving {
    private let validator = HangReportByteValidator()

    /// Makes the value from its parts.
    public init() {}

    /// Looks up a loaded image (``ImageResolving``).
    public func image(containing address: UInt64) -> LoadedImage? {
        var info = Dl_info()
        guard let pointer = UnsafeRawPointer(bitPattern: UInt(address)), dladdr(pointer, &info) != 0,
              let base = info.dli_fbase else { return nil }
        let path = info.dli_fname.map { String(cString: $0) } ?? ""
        return Self.image(header: base.assumingMemoryBound(to: mach_header_64.self), path: path)
    }

    /// Looks up a loaded image (``ImageResolving``).
    ///
    /// The index APIs are not safe against a concurrent `dlclose`: an index can shift between
    /// `_dyld_get_image_header` and `_dyld_get_image_name`. So the path is never read by index:
    /// `dladdr` on the header (under dyld's lock) confirms the image is still loaded and gives
    /// the path of that same image, so a UUID is never paired with another image's path.
    public func image(uuid: String) -> LoadedImage? {
        guard let wanted = validator.parseUUIDBytes(uuid) else { return nil }
        for index in 0..<_dyld_image_count() {
            guard let header = _dyld_get_image_header(index) else { continue }
            var info = Dl_info()
            guard dladdr(header, &info) != 0, let base = info.dli_fbase, UnsafeRawPointer(base) == UnsafeRawPointer(header),
                  let name = info.dli_fname else { continue }
            let hdr64 = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
            guard let (rawUUID, textSize) = Self.parseHeader(hdr64, matchingUUID: wanted) else { continue }
            return LoadedImage(
                path: String(cString: name),
                uuid: validator.formatUUIDBytes(rawUUID),
                base: UInt64(UInt(bitPattern: header)),
                size: textSize
            )
        }
        return nil
    }

    /// The image at `header`: its LC_UUID and `__TEXT` size; nil for a 32-bit or UUID-less image,
    /// or load commands that do not fit their declared size.
    private static func image(header: UnsafePointer<mach_header_64>, path: String) -> LoadedImage? {
        guard let (rawUUID, textSize) = parseHeader(header, matchingUUID: nil) else { return nil }
        return LoadedImage(
            path: path,
            uuid: HangReportByteValidator().formatUUIDBytes(rawUUID),
            base: UInt64(UInt(bitPattern: header)),
            size: textSize
        )
    }

    /// Walks `header`'s load commands with zero heap allocations, extracting `LC_UUID` and
    /// `__TEXT` segment `vmsize`. When `matchingUUID` is provided, rejects non-matching images
    /// as soon as `LC_UUID` is inspected.
    private static func parseHeader(_ header: UnsafePointer<mach_header_64>,
                                    matchingUUID: (UInt64, UInt64)?) -> (uuid_t, UInt64)? {
        guard header.pointee.magic == MH_MAGIC_64 else { return nil }
        var foundUUID: uuid_t?
        var textSize: UInt64 = 0
        var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        var remaining = Int(header.pointee.sizeofcmds)
        for _ in 0..<header.pointee.ncmds {
            guard remaining >= MemoryLayout<load_command>.size else { return nil }
            let load = command.load(as: load_command.self)
            guard Int(load.cmdsize) >= MemoryLayout<load_command>.size, Int(load.cmdsize) <= remaining else { return nil }
            remaining -= Int(load.cmdsize)
            if load.cmd == LC_UUID, Int(load.cmdsize) >= MemoryLayout<uuid_command>.size {
                let raw = command.load(as: uuid_command.self).uuid
                if let wanted = matchingUUID, !uuidMatches(raw, wanted) {
                    return nil
                }
                foundUUID = raw
            } else if load.cmd == LC_SEGMENT_64, Int(load.cmdsize) >= MemoryLayout<segment_command_64>.size {
                var segment = command.load(as: segment_command_64.self)
                if isTextSegment(&segment) { textSize = segment.vmsize }
            }
            command = command.advanced(by: Int(load.cmdsize))
        }
        guard let foundUUID, textSize > 0 else { return nil }
        return (foundUUID, textSize)
    }

    /// Exact match for `"__TEXT\0"` inside `segment_command_64.segname` without String allocation.
    @inline(__always)
    private static func isTextSegment(_ segment: inout segment_command_64) -> Bool {
        withUnsafeBytes(of: &segment.segname) { bytes in
            bytes.count >= 7
                && bytes[0] == 0x5F && bytes[1] == 0x5F // "__"
                && bytes[2] == 0x54 && bytes[3] == 0x45 // "TE"
                && bytes[4] == 0x58 && bytes[5] == 0x54 // "XT"
                && bytes[6] == 0x00
        }
    }

    @inline(__always)
    private static func uuidMatches(_ raw: uuid_t, _ wanted: (UInt64, UInt64)) -> Bool {
        var copy = raw
        return withUnsafeBytes(of: &copy) { b in
            let hi = (UInt64(b[0]) << 56) | (UInt64(b[1]) << 48) | (UInt64(b[2]) << 40) | (UInt64(b[3]) << 32)
                | (UInt64(b[4]) << 24) | (UInt64(b[5]) << 16) | (UInt64(b[6]) << 8) | UInt64(b[7])
            let lo = (UInt64(b[8]) << 56) | (UInt64(b[9]) << 48) | (UInt64(b[10]) << 40) | (UInt64(b[11]) << 32)
                | (UInt64(b[12]) << 24) | (UInt64(b[13]) << 16) | (UInt64(b[14]) << 8) | UInt64(b[15])
            return hi == wanted.0 && lo == wanted.1
        }
    }
}
