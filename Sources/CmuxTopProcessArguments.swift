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
        guard bytes.count > MemoryLayout<Int32>.size else { return nil }

        var argcRaw: Int32 = 0
        withUnsafeMutableBytes(of: &argcRaw) { rawBuffer in
            rawBuffer.copyBytes(from: bytes.prefix(MemoryLayout<Int32>.size))
        }
        let argc = Int(Int32(littleEndian: argcRaw))
        guard argc > 0 else { return nil }

        var index = MemoryLayout<Int32>.size
        skipString(in: bytes, index: &index)
        skipNulls(in: bytes, index: &index)

        var arguments: [String] = []
        for _ in 0..<argc {
            guard index < bytes.count else { return nil }
            let start = index
            skipString(in: bytes, index: &index)
            if let argument = String(bytes: bytes[start..<index], encoding: .utf8) {
                arguments.append(argument)
            }
            consumeTerminatingNull(in: bytes, index: &index)
        }

        var environment: [String: String] = [:]
        while index < bytes.count {
            skipNulls(in: bytes, index: &index)
            guard index < bytes.count else { break }
            let start = index
            skipString(in: bytes, index: &index)
            guard let equals = bytes[start..<index].firstIndex(of: UInt8(ascii: "=")), equals > start,
                  let key = String(bytes: bytes[start..<equals], encoding: .utf8),
                  let value = String(bytes: bytes[(equals + 1)..<index], encoding: .utf8) else {
                continue
            }
            environment[key] = value
        }

        return CmuxTopProcessArguments(arguments: arguments, environment: environment)
    }

    static func kernProcArgsBytes(for pid: Int) -> [UInt8]? {
        // One read at the kernel's limit needs no size query. If that is refused,
        // ask for the size: a wrong limit must cost a retry, never hide a process.
        // A read that fills the limit may be cut short, so it needs the size too.
        if let bytes = kernProcArgsBytes(for: pid, capacity: Int(ARG_MAX)), bytes.count < Int(ARG_MAX) { return bytes }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, Int32(pid)]
        var size: size_t = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else { return nil }
        return kernProcArgsBytes(for: pid, capacity: size)
    }

    private static func kernProcArgsBytes(for pid: Int, capacity: Int) -> [UInt8]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, Int32(pid)]
        // Heap, not a stack temporary: worker threads have small stacks.
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: capacity, alignment: MemoryLayout<Int32>.alignment)
        defer { buffer.deallocate() }
        var size = capacity
        guard sysctl(&mib, u_int(mib.count), buffer.baseAddress, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else {
            return nil
        }
        return Array(buffer.prefix(size))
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
