import Darwin
public import Foundation
import MachO

/// Function names of the app's code image, for symbolicating its frames in hang
/// records and exception traces.
///
/// The app's code is `Contents/Frameworks/CmuxNextApp.framework` behind a stub
/// executable (Package.swift, CMUX-629; a live code build links it into the
/// executable instead): ``codeImage`` is whichever image holds this code. The
/// Release image exports only the stub's entry point and the release strip
/// removes its symbol table, so `dladdr` finds no names in it. Before
/// stripping, `scripts/write-app-symbol-map.py` writes them into
/// `Contents/Resources/cmux-symbols.bin`: per image slice, its `LC_UUID`
/// and the `__TEXT,__text` functions as offsets from the image's Mach-O
/// header, ending with an unnamed entry at the end of `__TEXT,__text`.
/// Builds that skip the release strip (DEV) have no map and keep
/// their symbol table.
public struct AppSymbolMap: Sendable {
    /// Function start offsets from the image header, ascending.
    let offsets: [UInt]
    /// The names as `dladdr` gives them (mangled), joined by NUL, one per
    /// offset. Decoded only for a looked-up frame: a map holds ~450k names.
    let nameBytes: [UInt8]
    /// Where each name starts in ``nameBytes``, one per offset.
    let nameStarts: [UInt32]

    /// The Mach-O header of the image that holds the app's code (this module's own):
    /// `CmuxNextApp.framework`, or the executable in a build that links it statically.
    public static var codeImage: UnsafePointer<mach_header> {
        #dsohandle.assumingMemoryBound(to: mach_header.self)
    }

    /// The file name of ``codeImage`` as `dladdr` names its frames: `CmuxNextApp`, or the
    /// executable's name in a static build.
    public static let codeImageName: String? = {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(codeImage), &info) != 0, let name = info.dli_fname else { return nil }
        return (String(cString: name) as NSString).lastPathComponent
    }()

    /// The map of the running app's code image, or nil when the bundle has none
    /// or it holds no slice with that image's UUID. Loaded on first use; read it
    /// off the main thread.
    // Immutable data read from the bundle once, not runtime state.
    public static let main: AppSymbolMap? = {
        let header = codeImage
        guard let uuid = Self.uuid(of: header),
              let url = Bundle.main.url(forResource: "cmux-symbols", withExtension: "bin"),
              // concurrency-allow: diagnostics only, read once off the main thread.
              let data = try? Data(contentsOf: url, options: .mappedIfSafe)
        else { return nil }
        return AppSymbolMap(data: data, uuid: uuid)
    }()

    /// The slice for `uuid` in a `cmux-symbols.bin` file, or nil when there is
    /// none or the file does not decode.
    ///
    /// - Parameters:
    ///   - data: The file's bytes.
    ///   - uuid: The executable's `LC_UUID`.
    public init?(data: Data, uuid: UUID) {
        var file = Reader(bytes: [UInt8](data))
        guard let magic = file.take(8), let count = file.uint32() else { return nil }
        let isLZMA = magic == Array("CMXSYM3\0".utf8)
        let sharesPrefixes = isLZMA || magic == Array("CMXSYM2\0".utf8)
        guard sharesPrefixes || magic == Array("CMXSYM1\0".utf8) else { return nil }
        let algorithm: NSData.CompressionAlgorithm = isLZMA ? .lzma : .zlib
        let wanted = withUnsafeBytes(of: uuid.uuid) { Array($0) }
        for _ in 0..<count {
            guard let slice = file.take(16), let size = file.uint32(),
                  let payload = file.take(Int(truncatingIfNeeded: size))
            else { return nil }
            guard slice == wanted else { continue }
            guard let inflated = try? (Data(payload) as NSData).decompressed(using: algorithm),
                  let table = Self.table(Reader(bytes: [UInt8](inflated as Data)), sharesPrefixes: sharesPrefixes)
            else { return nil }
            offsets = table.offsets
            nameBytes = table.nameBytes
            nameStarts = table.nameStarts
            return
        }
        return nil
    }

    /// The function holding `offset` (from the image header): its mangled
    /// name and the offset into it, or nil before the first function or past
    /// the end of `__TEXT,__text` (stubs).
    public func function(at offset: UInt) -> (name: String, offset: UInt)? {
        // The first function starting after `offset`; the one before it holds it.
        var low = 0
        var high = offsets.count
        while low < high {
            let middle = low + (high - low) / 2
            if let start = offsets[checked: middle], start <= offset { low = middle + 1 } else { high = middle }
        }
        guard let start = offsets[checked: low - 1], let name = name(at: low - 1) else { return nil }
        return (name, offset - start)
    }

    /// The name of entry `index`; nil for the unnamed end of `__TEXT,__text`.
    private func name(at index: Int) -> String? {
        guard let first = nameStarts[checked: index] else { return nil }
        let start = Int(truncatingIfNeeded: first)
        // A name ends at the NUL before the next name, the last at the end.
        let end = nameStarts[checked: index + 1].map { Int(truncatingIfNeeded: $0) - 1 } ?? nameBytes.count
        guard start >= 0, start < end, end <= nameBytes.count else { return nil }
        return String(decoding: nameBytes.dropFirst(start).prefix(end - start), as: UTF8.self)
    }

    /// The `LC_UUID` of the Mach-O image at `header`.
    static func uuid(of header: UnsafePointer<mach_header>) -> UUID? {
        guard header.pointee.magic == MH_MAGIC_64 else { return nil }
        var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let load = command.load(as: load_command.self)
            if load.cmd == LC_UUID {
                return UUID(uuid: command.load(as: uuid_command.self).uuid)
            }
            command = command.advanced(by: Int(truncatingIfNeeded: load.cmdsize))
        }
        return nil
    }

    /// Decodes a slice payload: u32 count, LEB128 offset deltas, then the names: NUL-joined
    /// (`CMXSYM1`), or per name the length of the prefix it shares with the one before and then
    /// each rest and a NUL (`CMXSYM2`, which stores a Rust legacy `17h<hash>E` tail as 0x01).
    private static func table(_ payload: Reader, sharesPrefixes: Bool) -> (offsets: [UInt], nameBytes: [UInt8], nameStarts: [UInt32])? {
        var payload = payload
        guard let count = payload.uint32() else { return nil }
        var offsets: [UInt] = []
        offsets.reserveCapacity(Int(truncatingIfNeeded: count))
        var offset: UInt = 0
        for _ in 0..<count {
            guard let delta = payload.leb128() else { return nil }
            offset = offset.addingReportingOverflow(delta).partialValue
            offsets.append(offset)
        }
        let nameBytes = sharesPrefixes ? Self.expand(Array(payload.rest), count: Int(truncatingIfNeeded: count)) : Array(payload.rest)
        guard let nameBytes else { return nil }
        var nameStarts: [UInt32] = [0]
        nameStarts.reserveCapacity(offsets.count)
        for (index, byte) in nameBytes.enumerated() where byte == 0 {
            guard let start = UInt32(exactly: index + 1) else { return nil }
            nameStarts.append(start)
        }
        guard nameStarts.count == offsets.count else { return nil }
        return (offsets, nameBytes, nameStarts)
    }

    /// The names of a `CMXSYM2` block as `CMXSYM1` held them: whole, joined by NUL. A hash
    /// mark reads back as `17h0000000000000000E`, which the demangler never prints.
    private static func expand(_ block: [UInt8], count: Int) -> [UInt8]? {
        guard count >= 0, block.count >= count else { return nil }
        let noHash = Array("17h0000000000000000E".utf8)
        var rests = block.dropFirst(count).split(separator: 0, omittingEmptySubsequences: false).makeIterator()
        var names: [UInt8] = []
        names.reserveCapacity(block.count * 3)
        var previous: [UInt8] = []
        var first = true
        for shared in block.prefix(count) {
            guard let rest = rests.next(), previous.count >= Int(truncatingIfNeeded: shared) else { return nil }
            previous.removeSubrange(Int(truncatingIfNeeded: shared)...)
            previous.append(contentsOf: rest)
            if !first { names.append(0) }
            first = false
            if previous.last == 1 {
                names.append(contentsOf: previous.dropLast())
                names.append(contentsOf: noHash)
            } else {
                names.append(contentsOf: previous)
            }
        }
        return names
    }

    /// Reads little-endian fields from a byte array; a read past the end is nil.
    private struct Reader {
        let bytes: [UInt8]
        var position = 0

        mutating func byte() -> UInt8? {
            guard let value = bytes[checked: position] else { return nil }
            position += 1
            return value
        }

        mutating func take(_ count: Int) -> [UInt8]? {
            guard count >= 0, count <= bytes.count - position else { return nil }
            defer { position += count }
            return Array(bytes.dropFirst(position).prefix(count))
        }

        mutating func uint32() -> UInt32? {
            guard let raw = take(4) else { return nil }
            return raw.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32(truncatingIfNeeded: $1) }
        }

        /// An unsigned LEB128 value; at most 10 bytes for 64 bits.
        mutating func leb128() -> UInt? {
            var value: UInt = 0
            for shift in stride(from: UInt(0), to: 70, by: 7) {
                guard let next = byte() else { return nil }
                value |= UInt(truncatingIfNeeded: next & 0x7F) << shift
                if next < 0x80 { return value }
            }
            return nil
        }

        var rest: ArraySlice<UInt8> { bytes.dropFirst(position) }
    }
}
