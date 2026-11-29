import CmuxFoundation
import Darwin
import Foundation
import CmuxFoundation

struct CmuxTopProcessArguments: Sendable {
    let arguments: [String]
    let environment: [String: String]
}

extension CmuxTopProcessSnapshot {
    /// Reads argv and environment only while the process still has the census generation.
    ///
    /// The identity is checked immediately before and after the `KERN_PROCARGS2`
    /// read so a PID reused during enrichment cannot donate argv to the old
    /// topology record.
    static func processArgumentsAndEnvironment(
        for pid: Int,
        expectedIdentity: AgentPIDProcessIdentity
    ) -> CmuxTopProcessArguments? {
        guard expectedIdentity.pid == pid_t(pid),
              AgentPIDProcessIdentity(pid: expectedIdentity.pid) == expectedIdentity,
              let bytes = kernProcArgsBytes(for: pid),
              let arguments = processArgumentsAndEnvironment(fromKernProcArgs: bytes),
              AgentPIDProcessIdentity(pid: expectedIdentity.pid) == expectedIdentity else {
            return nil
        }
        return arguments
    }

    /// Reads argv and environment for one immutable census record.
    static func processArgumentsAndEnvironment(
        for process: CmuxTopProcessInfo
    ) -> CmuxTopProcessArguments? {
        guard let identity = process.processIdentity else { return nil }
        return processArgumentsAndEnvironment(for: process.pid, expectedIdentity: identity)
    }

    static func processArgumentsAndEnvironment(for pid: Int) -> CmuxTopProcessArguments? {
        guard pid > 0, pid <= Int(Int32.max),
              let bytes = kernProcArgsBytes(for: pid) else {
            return nil
        }
        return processArgumentsAndEnvironment(fromKernProcArgs: bytes)
    }

    static func processArgumentsAndEnvironment(fromKernProcArgs bytes: [UInt8]) -> CmuxTopProcessArguments? {
        guard let layout = KernProcArgsLayout(bytes) else { return nil }
        return CmuxTopProcessArguments(
            arguments: layout.decodedArguments(),
            environment: layout.decodedEnvironment()
        )
    }

    private static func kernProcArgsBytes(for pid: Int) -> [UInt8]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, Int32(pid)]
        var size: size_t = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: size)
        let success = buffer.withUnsafeMutableBytes { rawBuffer in
            sysctl(&mib, u_int(mib.count), rawBuffer.baseAddress, &size, nil, 0) == 0
        }
        guard success else { return nil }
        return Array(buffer.prefix(Int(size)))
    }
}

/// Where argv and the environment sit in a `KERN_PROCARGS2` buffer, found
/// without decoding any string, so a reader that needs only a few entries
/// decodes only those.
struct KernProcArgsLayout {
    let bytes: [UInt8]
    let argumentRanges: [Range<Int>]
    let environmentStart: Int

    init?(_ bytes: [UInt8]) {
        guard bytes.count > MemoryLayout<Int32>.size else { return nil }

        var argcRaw: Int32 = 0
        withUnsafeMutableBytes(of: &argcRaw) { rawBuffer in
            rawBuffer.copyBytes(from: bytes.prefix(MemoryLayout<Int32>.size))
        }
        let argc = Int(Int32(littleEndian: argcRaw))
        guard argc > 0 else { return nil }

        var index = MemoryLayout<Int32>.size
        Self.skipString(in: bytes, index: &index)
        Self.skipNulls(in: bytes, index: &index)

        var ranges: [Range<Int>] = []
        for _ in 0..<argc {
            guard index < bytes.count else { return nil }
            let start = index
            Self.skipString(in: bytes, index: &index)
            ranges.append(start..<index)
            Self.consumeTerminatingNull(in: bytes, index: &index)
        }
        self.bytes = bytes
        self.argumentRanges = ranges
        self.environmentStart = index
    }

    /// Every argument that is valid UTF-8, in order; invalid ones are dropped.
    func decodedArguments() -> [String] {
        argumentRanges.compactMap { String(bytes: bytes[$0], encoding: .utf8) }
    }

    /// Decodes the environment, or only the entries whose raw bytes begin with
    /// one of `entryPrefixes`. A later entry for a key replaces an earlier one.
    func decodedEnvironment(entryPrefixes: [[UInt8]]? = nil) -> [String: String] {
        var environment: [String: String] = [:]
        let admits: (Int, Int) -> Bool = { start, end in
            guard let entryPrefixes else { return true }
            return mayMatch(entryPrefixes, from: start, to: end)
        }
        var index = environmentStart
        while index < bytes.count {
            Self.skipNulls(in: bytes, index: &index)
            guard index < bytes.count else { break }
            let start = index
            Self.skipString(in: bytes, index: &index)
            guard start < index, admits(start, index),
                  let entry = String(bytes: bytes[start..<index], encoding: .utf8),
                  let equals = entry.firstIndex(of: "=") else {
                continue
            }
            let key = String(entry[..<equals])
            guard !key.isEmpty else { continue }
            environment[key] = String(entry[entry.index(after: equals)...])
        }
        return environment
    }

    /// A key with any non-ASCII byte is decoded too: Swift compares keys by
    /// canonical equivalence and drops a leading BOM, so its bytes can differ
    /// from a key it still equals.
    private func mayMatch(_ prefixes: [[UInt8]], from start: Int, to end: Int) -> Bool {
        let matchesBytes = prefixes.contains { prefix in
            end - start >= prefix.count && prefix.indices.allSatisfy { bytes[start + $0] == prefix[$0] }
        }
        return matchesBytes || keyHasNonASCIIByte(from: start, to: end)
    }

    private func keyHasNonASCIIByte(from start: Int, to end: Int) -> Bool {
        var index = start
        while index < end, bytes[index] != UInt8(ascii: "=") {
            if bytes[index] >= 0x80 { return true }
            index += 1
        }
        return false
    }

    private static func skipString(in bytes: [UInt8], index: inout Int) {
        while index < bytes.count, bytes[index] != 0 {
            index += 1
        }
    }

    private static func skipNulls(in bytes: [UInt8], index: inout Int) {
        while index < bytes.count, bytes[index] == 0 {
            index += 1
        }
    }

    private static func consumeTerminatingNull(in bytes: [UInt8], index: inout Int) {
        if index < bytes.count, bytes[index] == 0 {
            index += 1
        }
    }
}
