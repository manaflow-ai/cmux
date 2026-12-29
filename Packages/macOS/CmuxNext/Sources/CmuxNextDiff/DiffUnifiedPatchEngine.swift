import CmuxNextPageContract
import Foundation

/// Constructable UTF-8 engine for unified diff patch assembly, truncated hunk header repair,
/// remote full-file side reconstruction, hunk header parsing, and git C-style path quoting.
nonisolated struct DiffUnifiedPatchEngine: Sendable {
    init() {}

    /// Builds a unified git patch for every file in `diff`, in order, matching ``DiffTurnPatch/make(_:)``.
    func makeTurnPatch(_ diff: JSONValue) -> String {
        guard let files = diff["files"]?.arrayValue, !files.isEmpty else { return "" }
        var estimatedBytes = 0
        for file in files {
            let pathBytes = file["path"]?.stringValue?.utf8.count ?? 0
            let patchBytes = file["patch"]?.stringValue?.utf8.count ?? 0
            estimatedBytes += 96 + pathBytes * 4 + patchBytes
        }
        var out: [UInt8] = []
        out.reserveCapacity(estimatedBytes)
        for file in files {
            guard let path = file["path"]?.stringValue, !path.isEmpty else { continue }
            let status = file["status"]?.stringValue ?? "modified"
            let old = status == "renamed" ? (file["previous_path"]?.stringValue ?? path) : path
            let added = status == "added" || status == "untracked"
            let deleted = status == "deleted"
            let truncated = file["patch_truncated"]?.boolValue == true
            let binary = file["binary"]?.boolValue == true
            let rawPatch = file["patch"]?.stringValue ?? ""

            appendASCII("diff --git ", into: &out)
            appendQuoted(prefix: "a/", old, into: &out)
            out.append(0x20)
            appendQuoted(prefix: "b/", path, into: &out)
            out.append(0x0A)
            if added { appendASCII("new file mode 100644\n", into: &out) }
            if deleted { appendASCII("deleted file mode 100644\n", into: &out) }

            if old != path {
                let pure = rawPatch.isEmpty && !truncated && !binary
                    && (file["additions"]?.intValue ?? 0) + (file["deletions"]?.intValue ?? 0) == 0
                appendASCII(pure ? "similarity index 100%\n" : "similarity index 50%\n", into: &out)
                appendASCII("rename from ", into: &out)
                appendQuoted(prefix: nil, old, into: &out)
                appendASCII("\nrename to ", into: &out)
                appendQuoted(prefix: nil, path, into: &out)
                out.append(0x0A)
            }

            if binary {
                appendASCII("Binary files ", into: &out)
                appendDiffEndpoint(isNull: added, prefix: "a/", path: old, into: &out)
                appendASCII(" and ", into: &out)
                appendDiffEndpoint(isNull: deleted, prefix: "b/", path: path, into: &out)
                appendASCII(" differ\n", into: &out)
                continue
            }

            if truncated {
                var patchCopy = rawPatch
                patchCopy.withUTF8 { bytes in
                    guard let plan = analyzeCutHunks(bytes), plan.isNonEmpty else { return }
                    appendFileHeaders(added: added, deleted: deleted, old: old, path: path, into: &out)
                    emitCutHunks(bytes, plan: plan, into: &out)
                    if out.count >= 2 && out[out.count &- 1] == 0x0A && out[out.count &- 2] == 0x0D {
                        out.append(0x0A)
                    }
                }
            } else {
                guard !rawPatch.isEmpty else { continue }
                appendFileHeaders(added: added, deleted: deleted, old: old, path: path, into: &out)
                var patchCopy = rawPatch
                patchCopy.withUTF8 { bytes in
                    out.append(contentsOf: bytes)
                    if !endsWithStandaloneLF(bytes) { out.append(0x0A) }
                }
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Rewrites the last hunk header of a line-truncated unified patch to match the lines present.
    func cutHunks(_ patch: String) -> String {
        var copy = patch
        return copy.withUTF8 { bytes in
            guard let plan = analyzeCutHunks(bytes), plan.isNonEmpty else { return "" }
            var out: [UInt8] = []
            out.reserveCapacity(plan.estimatedLength)
            emitCutHunks(bytes, plan: plan, into: &out)
            return String(decoding: out, as: UTF8.self)
        }
    }

    /// Wraps `path` in git C-style quotes when it contains quotes, backslashes, or ASCII control bytes.
    func quoted(_ path: String) -> String {
        var copy = path
        return copy.withUTF8 { bytes in
            guard needsQuoting(bytes) else { return path }
            var out: [UInt8] = []
            out.reserveCapacity(bytes.count + 8)
            out.append(0x22)
            appendEscapedBytes(bytes, into: &out)
            out.append(0x22)
            return String(decoding: out, as: UTF8.self)
        }
    }

    // MARK: - Cut Hunks Analysis

    private struct CutHunkPlan {
        let headerStart: Int
        let headerEnd: Int
        let effectiveEnd: Int
        let oldStart: Int
        let newStart: Int
        let oldCount: Int
        let newCount: Int

        var isNonEmpty: Bool { oldCount + newCount > 0 || headerStart > 0 }
        var estimatedLength: Int { oldCount + newCount == 0 ? headerStart : effectiveEnd + 40 }
    }

    private func analyzeCutHunks(_ bytes: UnsafeBufferPointer<UInt8>) -> CutHunkPlan? {
        let count = bytes.count
        guard count > 0 else { return nil }
        let effectiveEnd = endsWithStandaloneLF(bytes) ? count &- 1 : count
        guard effectiveEnd > 0 else { return nil }

        // Scan backwards over standalone-LF lines to locate the final "@@ " header.
        var scanEnd = effectiveEnd
        var foundStart = -1
        var foundEnd = -1
        while scanEnd >= 0 {
            var lineStart = scanEnd
            while lineStart > 0 {
                let prev = lineStart &- 1
                if bytes[prev] == 0x0A && (prev == 0 || bytes[prev - 1] != 0x0D) { break }
                lineStart = prev
            }
            if hasHunkPrefix(bytes, start: lineStart, end: scanEnd) {
                foundStart = lineStart
                foundEnd = scanEnd
                break
            }
            if lineStart == 0 { break }
            scanEnd = lineStart &- 1
        }

        guard foundStart >= 0, let starts = parseHunkStarts(bytes, start: foundStart, end: foundEnd) else {
            return nil
        }

        var oldCount = 0
        var newCount = 0
        if foundEnd < effectiveEnd {
            var pos = foundEnd &+ 1
            while pos <= effectiveEnd {
                var lineEnd = pos
                while lineEnd < effectiveEnd {
                    if bytes[lineEnd] == 0x0A && (lineEnd == 0 || bytes[lineEnd - 1] != 0x0D) { break }
                    lineEnd &+= 1
                }
                if !lineHasPrefixByte(bytes, start: pos, end: lineEnd, byte: 0x5C) {
                    if !lineHasPrefixByte(bytes, start: pos, end: lineEnd, byte: 0x2B) { oldCount &+= 1 }
                    if !lineHasPrefixByte(bytes, start: pos, end: lineEnd, byte: 0x2D) { newCount &+= 1 }
                }
                if lineEnd == effectiveEnd { break }
                pos = lineEnd &+ 1
            }
        }

        return CutHunkPlan(
            headerStart: foundStart, headerEnd: foundEnd, effectiveEnd: effectiveEnd,
            oldStart: starts.old, newStart: starts.new, oldCount: oldCount, newCount: newCount
        )
    }

    private func emitCutHunks(_ bytes: UnsafeBufferPointer<UInt8>, plan: CutHunkPlan, into out: inout [UInt8]) {
        if plan.headerStart > 0 { out.append(contentsOf: bytes[0..<plan.headerStart]) }
        guard plan.oldCount + plan.newCount > 0 else { return }
        appendASCII("@@ -", into: &out)
        appendInt(plan.oldStart, into: &out)
        out.append(0x2C)
        appendInt(plan.oldCount, into: &out)
        appendASCII(" +", into: &out)
        appendInt(plan.newStart, into: &out)
        out.append(0x2C)
        appendInt(plan.newCount, into: &out)
        appendASCII(" @@\n", into: &out)
        if plan.headerEnd < plan.effectiveEnd {
            out.append(contentsOf: bytes[(plan.headerEnd &+ 1)..<plan.effectiveEnd])
            out.append(0x0A)
        }
    }

    // MARK: - Quoting & Append Helpers

    private func needsQuoting(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        for b in bytes where b == 0x22 || b == 0x5C || b < 0x20 || b == 0x7F { return true }
        return false
    }

    private func appendQuoted(prefix: StaticString?, _ path: String, into out: inout [UInt8]) {
        var copy = path
        copy.withUTF8 { bytes in
            if !needsQuoting(bytes) {
                if let prefix { appendASCII(prefix, into: &out) }
                out.append(contentsOf: bytes)
                return
            }
            out.append(0x22)
            if let prefix { appendASCII(prefix, into: &out) }
            appendEscapedBytes(bytes, into: &out)
            out.append(0x22)
        }
    }

    private func appendEscapedBytes(_ bytes: UnsafeBufferPointer<UInt8>, into out: inout [UInt8]) {
        var spanStart = 0
        let count = bytes.count
        var i = 0
        while i < count {
            let b = bytes[i]
            if b == 0x22 || b == 0x5C || b < 0x20 || b == 0x7F {
                if i > spanStart { out.append(contentsOf: bytes[spanStart..<i]) }
                out.append(0x5C)
                switch b {
                case 0x22: out.append(0x22)
                case 0x5C: out.append(0x5C)
                case 0x0A: out.append(0x6E)
                case 0x09: out.append(0x74)
                default:
                    out.append(0x30 &+ (b >> 6))
                    out.append(0x30 &+ ((b >> 3) & 7))
                    out.append(0x30 &+ (b & 7))
                }
                spanStart = i &+ 1
            }
            i &+= 1
        }
        if spanStart < count { out.append(contentsOf: bytes[spanStart..<count]) }
    }

    private func appendDiffEndpoint(isNull: Bool, prefix: StaticString, path: String, into out: inout [UInt8]) {
        if isNull { appendASCII("/dev/null", into: &out) } else { appendQuoted(prefix: prefix, path, into: &out) }
    }

    private func appendFileHeaders(added: Bool, deleted: Bool, old: String, path: String, into out: inout [UInt8]) {
        appendASCII("--- ", into: &out)
        appendDiffEndpoint(isNull: added, prefix: "a/", path: old, into: &out)
        appendASCII("\n+++ ", into: &out)
        appendDiffEndpoint(isNull: deleted, prefix: "b/", path: path, into: &out)
        out.append(0x0A)
    }

    private func appendASCII(_ literal: StaticString, into out: inout [UInt8]) {
        literal.withUTF8Buffer { out.append(contentsOf: $0) }
    }

    private func appendInt(_ value: Int, into out: inout [UInt8]) {
        if value == 0 { out.append(0x30); return }
        var mag: UInt
        if value < 0 {
            out.append(0x2D)
            mag = value == Int.min ? UInt(Int.max) &+ 1 : UInt(-value)
        } else {
            mag = UInt(value)
        }
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &digits) { raw in
            var idx = raw.count
            while mag > 0 {
                idx &-= 1
                raw[idx] = 0x30 &+ UInt8(mag % 10)
                mag /= 10
            }
            out.append(contentsOf: raw[idx..<raw.count])
        }
    }
}
