import Foundation

nonisolated extension AcpmuxPathPolicy {
    /// Whether canonical `path` is canonical `root` or under it, by components.
    static func contains(root: String, path: String) -> Bool {
        var r = root, p = path
        let fast: Bool? = r.withUTF8 { rBytes in
            p.withUTF8 { pBytes -> Bool? in
                let rCount = rBytes.count, pCount = pBytes.count
                guard let rBase = rBytes.baseAddress, let pBase = pBytes.baseAddress else {
                    return rCount == 0
                }
                var ri = 0, pi = 0
                while ri < rCount {
                    while ri < rCount && rBase[ri] == 0x2F { ri += 1 }
                    if ri == rCount { return true }
                    while pi < pCount && pBase[pi] == 0x2F { pi += 1 }
                    if pi == pCount { return false }
                    while ri < rCount && rBase[ri] != 0x2F {
                        if pi == pCount { return rBase[ri] >= 0x80 ? nil : false }
                        let rb = rBase[ri], pb = pBase[pi]
                        if rb >= 0x80 || pb >= 0x80 { return nil }
                        if rb != pb { return false }
                        ri += 1; pi += 1
                    }
                    if pi < pCount && pBase[pi] != 0x2F {
                        return pBase[pi] >= 0x80 ? nil : false
                    }
                }
                return true
            }
        }
        if let fast { return fast }
        let rootParts = root.split(separator: "/", omittingEmptySubsequences: true)
        let pathParts = path.split(separator: "/", omittingEmptySubsequences: true)
        return pathParts.count >= rootParts.count && zip(rootParts, pathParts).allSatisfy { $0 == $1 }
    }
}
