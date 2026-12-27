import CmuxNextCompat
import Foundation
import Security

nonisolated extension RemoteLayerCode {
    /// The build (code directory hash) of each architecture of the universal file at `url`, each confirmed against
    /// its own slice as code of `identifier`; empty for a thin file, nil when a slice does not check.
    static func builds(of url: URL, identifier: String) -> [String]? {
        guard let executable = RemoteLayerHelperLauncher.executable(for: url.path) else { return [] }
        var builds: [String] = []
        for slice in slices(of: URL(fileURLWithPath: executable)) {
            let attributes = [kSecCodeAttributeArchitecture as String: NSNumber(value: slice.type),
                              kSecCodeAttributeSubarchitecture as String: NSNumber(value: slice.subtype)]
            var made: SecStaticCode?
            var info: CFDictionary?
            guard SecStaticCodeCreateWithPathAndAttributes(url as CFURL, [], attributes as CFDictionary, &made) == errSecSuccess,
                  let code = made, SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
                  let build = hex((info as NSDictionary?)?.object(forKey: kSecCodeInfoUnique) as? Data),
                  let check = requirement("identifier \"\(identifier)\" and cdhash H\"\(build)\""),
                  // concurrency-allow: hashes one slice; only `file(_:)`'s and the launcher's @concurrent callers get here.
                  SecStaticCodeCheckValidity(code, [], check) == errSecSuccess else { return nil }
            builds.append(build)
        }
        return builds
    }

    /// Running code holds the one build the kernel runs, of its file's several: the person's Add or Use This Build of
    /// it covers each build of that universal file, as of a file cmux reads, when the file still holds the build that
    /// runs (each slice confirmed against its own code). Else, and for a file read whole or a developer's code (kept
    /// by team), unchanged. A helper added from its running process once held one build, so cmux starting its file
    /// later, which reads another slice first, showed it in Preview.
    func withFileBuilds() -> RemoteLayerCode {
        guard signer.builtHere, signer.cdhashes == [signer.cdhash], !signer.path.isEmpty,
              let builds = Self.builds(of: URL(fileURLWithPath: signer.path), identifier: signer.identifier),
              builds.count > 1, builds.contains(signer.cdhash) else { return self }
        var code = self
        code.signer.cdhashes = builds
        return code
    }

    /// The architectures a universal Mach-O at `executable` holds (CPU type and subtype, as its header lists them);
    /// empty for a thin one or any other file.
    static func slices(of executable: URL) -> [(type: Int32, subtype: Int32)] {
        guard let handle = try? FileHandle(forReadingFrom: executable) else { return [] }
        defer { try? handle.close() }
        // The header, big-endian: magic, count, then each architecture's entry (20 bytes, 32 in the 64-bit form),
        // which starts with its type and subtype.
        guard let head = try? handle.read(upToCount: 4096), head.count >= 8 else { return [] }
        let bytes = [UInt8](head)
        func word(_ at: Int) -> UInt32 { bytes[at..<at + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        let entry: Int
        switch word(0) {
        case 0xcafe_babe: entry = 20
        case 0xcafe_babf: entry = 32
        default: return []
        }
        return (0..<min(Int(word(4)), 64)).prefix { 8 + $0 * entry + 8 <= bytes.count }.map { slice in
            (Int32(bitPattern: word(8 + slice * entry)), Int32(bitPattern: word(12 + slice * entry)))
        }
    }

    /// A code directory hash, in hex; nil for none.
    static func hex(_ data: Data?) -> String? {
        guard let data, !data.isEmpty else { return nil }
        return HexEncoding.lowercase(data)
    }
}
