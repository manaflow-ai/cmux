import Foundation

/// The Public Suffix List (`Resources/PublicSuffixList.dat`, publicsuffix.org,
/// MPL-2.0; the same rules `backend/scripts/update-public-suffix.ts` writes)
/// and its registrable-domain ("eTLD+1") algorithm. Email verification
/// AutoFill uses it for a security decision (which page may see an email's
/// code), so unlike ``SiteDomain`` it has the full list, private section
/// included: `someone.github.io` is its own site.
///
/// It fails closed: a host it cannot read with certainty (non-ASCII, an IP
/// literal, an empty label) has no registrable domain, so nothing matches it.
///
/// ```swift
/// let list = PublicSuffixList(listText: "com\nco.uk\n")
/// list.registrableDomain(of: "accounts.github.com") // "github.com"
/// list.registrableDomain(of: "co.uk")               // nil
/// ```
public nonisolated struct PublicSuffixList: Sendable {
    private static let exactFlag: UInt8 = 1
    private static let wildcardFlag: UInt8 = 2
    private static let exceptionFlag: UInt8 = 4

    private struct Node: Sendable {
        var flags: UInt8 = 0
        var edgeStart: UInt32 = 0
        var edgeCount: UInt32 = 0
    }

    private struct Edge: Sendable {
        var byteOffset: UInt32
        var byteLength: UInt16
        var child: UInt32
    }

    private let labelBytes: [UInt8]
    private let nodes: [Node]
    private let edges: [Edge]
    /// How many rules the list holds.
    public let ruleCount: Int

    /// Reads a list in the publicsuffix.org text format: one rule per line,
    /// `//` comments, `*.` wildcards, `!` exceptions, IDN rules in punycode.
    /// - Parameter listText: The list's text.
    public init(listText: String) {
        var builderNodes: [UInt8] = [0] // flags per node; index 0 is root
        var builderChildren: [[(bytes: [UInt8], child: UInt32)]] = [[]]
        var builderChildMaps: [[String: UInt32]] = [[:]]
        var count = 0

        @inline(__always)
        func insertRule(_ rule: [UInt8], flag: UInt8) {
            // Walk labels right-to-left (empty string inserts at root).
            var node = 0
            if !rule.isEmpty {
                var end = rule.count
                var done = false
                while !done {
                    var start = end
                    while start > 0 && rule[start - 1] != 0x2E { start -= 1 }
                    let label = String(decoding: rule[start..<end], as: UTF8.self)
                    if let existing = builderChildMaps[node][label] {
                        node = Int(existing)
                    } else {
                        let next = UInt32(builderNodes.count)
                        builderNodes.append(0)
                        builderChildren.append([])
                        builderChildMaps.append([:])
                        builderChildMaps[node][label] = next
                        builderChildren[node].append((Array(rule[start..<end]), next))
                        node = Int(next)
                    }
                    if start == 0 { done = true } else { end = start - 1 }
                }
            }
            if (builderNodes[node] & flag) == 0 {
                builderNodes[node] |= flag
                count += 1
            }
        }

        let parsedFast: Bool = listText.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            guard BrowserUTF8FastPaths.isPureASCII(buf) else { return false }
            let n = buf.count
            var i = 0
            var scratch: [UInt8] = []
            scratch.reserveCapacity(128)
            while i < n {
                while i < n && BrowserUTF8FastPaths.isNewline(buf[i]) { i += 1 }
                guard i < n else { break }
                let lineStart = i
                while i < n && !BrowserUTF8FastPaths.isNewline(buf[i]) { i += 1 }
                let lineEnd = i
                // First whitespace-delimited token on line.
                var tokStart = lineStart
                while tokStart < lineEnd && BrowserUTF8FastPaths.isWS(buf[tokStart]) { tokStart += 1 }
                guard tokStart < lineEnd else { continue }
                var tokEnd = tokStart
                while tokEnd < lineEnd && !BrowserUTF8FastPaths.isWS(buf[tokEnd]) { tokEnd += 1 }
                if tokEnd - tokStart >= 2 && buf[tokStart] == 0x2F && buf[tokStart + 1] == 0x2F { continue }
                let flag: UInt8
                var ruleStart = tokStart
                if buf[tokStart] == 0x21 {
                    flag = Self.exceptionFlag
                    ruleStart += 1
                } else if tokEnd - tokStart >= 2 && buf[tokStart] == 0x2A && buf[tokStart + 1] == 0x2E {
                    flag = Self.wildcardFlag
                    ruleStart += 2
                } else {
                    flag = Self.exactFlag
                }
                scratch.removeAll(keepingCapacity: true)
                for k in ruleStart..<tokEnd { scratch.append(BrowserUTF8FastPaths.lower(buf[k])) }
                insertRule(scratch, flag: flag)
            }
            return true
        } ?? false

        if !parsedFast {
            for line in listText.split(whereSeparator: \.isNewline) {
                guard let rule = line.split(whereSeparator: \.isWhitespace).first?.lowercased(),
                      !rule.hasPrefix("//") else { continue }
                if rule.hasPrefix("!") {
                    insertRule(Array(rule.dropFirst().utf8), flag: Self.exceptionFlag)
                } else if rule.hasPrefix("*.") {
                    insertRule(Array(rule.dropFirst(2).utf8), flag: Self.wildcardFlag)
                } else {
                    insertRule(Array(rule.utf8), flag: Self.exactFlag)
                }
            }
        }

        // Freeze into contiguous flat arrays sorted lexicographically per node for zero-alloc binary search.
        var flatBytes: [UInt8] = []
        var flatEdges: [Edge] = []
        var flatNodes: [Node] = []
        flatNodes.reserveCapacity(builderNodes.count)
        flatEdges.reserveCapacity(builderNodes.count)
        flatBytes.reserveCapacity(builderNodes.count * 6)

        for idx in 0..<builderNodes.count {
            var kids = builderChildren[idx]
            if kids.count > 1 {
                kids.sort { $0.bytes.lexicographicallyPrecedes($1.bytes) }
            }
            let start = UInt32(flatEdges.count)
            for (bytes, child) in kids {
                let offset = UInt32(flatBytes.count)
                flatBytes.append(contentsOf: bytes)
                flatEdges.append(Edge(byteOffset: offset, byteLength: UInt16(bytes.count), child: child))
            }
            flatNodes.append(Node(flags: builderNodes[idx], edgeStart: start, edgeCount: UInt32(kids.count)))
        }

        self.labelBytes = flatBytes
        self.nodes = flatNodes
        self.edges = flatEdges
        self.ruleCount = count
    }

    /// The list bundled with the app, or nil when the resource is missing
    /// (then email verification AutoFill offers nothing). Reads a ~200 KB
    /// file: build it once per owner, off the typing path.
    public static func bundled() -> PublicSuffixList? {
        bundled(in: .module)
    }

    static func bundled(in bundle: Bundle) -> PublicSuffixList? {
        guard let text = PackedBundleResource(bundle: bundle).string(forResource: "PublicSuffixList", withExtension: "dat") else {
            return nil
        }
        return PublicSuffixList(listText: text)
    }

    /// The registrable domain of `host`: its public suffix plus one label,
    /// lowercased. Nil for a public suffix itself, a single label, an IP
    /// literal, a non-ASCII host (pass punycode), a malformed host, or any
    /// host when the list is empty.
    /// - Parameter host: A host name, any case, with or without a trailing dot.
    /// - Returns: The registrable domain, or nil.
    public func registrableDomain(of host: String) -> String? {
        // An empty list (a missing resource) decides nothing: without it "co.uk" would be a site.
        guard ruleCount > 0 else { return nil }
        return host.utf8.withContiguousStorageIfAvailable { buf -> String? in
            var end = buf.count
            if end > 0 && buf[end - 1] == 0x2E { end -= 1 }
            guard end > 0 else { return nil }

            // Single pass: validate plain ASCII DNS chars, collect label bounds, reject empty labels & IPv4.
            var labelStarts: [Int] = []
            var labelEnds: [Int] = []
            labelStarts.reserveCapacity(8)
            labelEnds.reserveCapacity(8)
            var hasUpper = false
            var labelStart = 0
            for i in 0..<end {
                let b = buf[i]
                if b == 0x2E {
                    if i == labelStart { return nil }
                    labelStarts.append(labelStart)
                    labelEnds.append(i)
                    labelStart = i + 1
                } else {
                    if (b &- 0x41) < 26 {
                        hasUpper = true
                    } else if !((b &- 0x61) < 26 || (b &- 0x30) < 10 || b == 0x2D || b == 0x5F) {
                        return nil
                    }
                }
            }
            if labelStart == end { return nil }
            labelStarts.append(labelStart)
            labelEnds.append(end)

            // An all-digit last label is an IPv4 literal, never a domain.
            let lastStart = labelStarts[labelStarts.count - 1]
            let lastEnd = labelEnds[labelEnds.count - 1]
            var allDigits = true
            for i in lastStart..<lastEnd where !BrowserUTF8FastPaths.isDigit(buf[i]) {
                allDigits = false; break
            }
            if allDigits { return nil }

            let labelCount = labelStarts.count
            let suffixLength = publicSuffixLength(buf: buf, starts: labelStarts, ends: labelEnds)
            guard labelCount > suffixLength else { return nil }

            let resultStart = labelStarts[labelCount - suffixLength - 1]
            if resultStart == 0 && end == buf.count && !hasUpper { return host }
            return BrowserUTF8FastPaths.lowercasedASCII(buf, start: resultStart, end: end)
        } ?? nil
    }

    /// Walks the reverse-label trie right-to-left with zero allocations, preserving exact PSL precedence
    /// (longest matching rule; exception > exact > wildcard at equal start; default `*` = 1 label).
    private func publicSuffixLength(buf: UnsafeBufferPointer<UInt8>, starts: [Int], ends: [Int]) -> Int {
        let k = starts.count
        var nodeIndex = 0
        var bestSuffixLen = 1
        return labelBytes.withUnsafeBufferPointer { slab in
            for i in stride(from: k - 1, through: 0, by: -1) {
                guard let child = findChild(of: nodeIndex, buf: buf, start: starts[i], end: ends[i], slab: slab) else {
                    break
                }
                nodeIndex = child
                let flags = nodes[nodeIndex].flags
                let matched = k - i
                if (flags & Self.exceptionFlag) != 0 {
                    bestSuffixLen = matched - 1
                } else if (flags & Self.exactFlag) != 0 {
                    bestSuffixLen = matched
                }
                if i > 0 && (flags & Self.wildcardFlag) != 0 {
                    bestSuffixLen = matched + 1
                }
            }
            return bestSuffixLen
        }
    }

    @inline(__always)
    private func findChild(of nodeIndex: Int, buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int,
                           slab: UnsafeBufferPointer<UInt8>) -> Int? {
        let node = nodes[nodeIndex]
        let count = Int(node.edgeCount)
        if count == 0 { return nil }
        let base = Int(node.edgeStart)
        let targetLen = end - start
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) >> 1
            let edge = edges[base + mid]
            let eOff = Int(edge.byteOffset)
            let eLen = Int(edge.byteLength)
            let minLen = min(eLen, targetLen)
            var cmp = 0
            for j in 0..<minLen {
                let a = slab[eOff + j]
                let b = BrowserUTF8FastPaths.lower(buf[start + j])
                if a != b { cmp = a < b ? -1 : 1; break }
            }
            if cmp == 0 { cmp = eLen == targetLen ? 0 : (eLen < targetLen ? -1 : 1) }
            if cmp == 0 { return Int(edge.child) }
            if cmp < 0 { lo = mid + 1 } else { hi = mid }
        }
        return nil
    }
}
