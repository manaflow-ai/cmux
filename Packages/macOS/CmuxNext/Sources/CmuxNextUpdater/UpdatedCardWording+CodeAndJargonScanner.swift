import Foundation

/// Single-pass zero-String-allocation ASCII scanners for `P.codeLike` (after `P.brands`),
/// `P.jargon` + `P.jargonCased` + `P.builderVerb` + `P.timing` + `P.loadingLabel`, plus
/// cheap byte pre-filters for `P.toolName`, `P.prNumber`, `P.squashRepair`, and `rewritten`.
nonisolated extension WordingWordScanners {
    private static let brandLowerWords: Set<InlineWord> = Set([
        "macos", "ios", "ipados", "icloud", "iphone", "ipad", "github", "youtube",
        "swiftui", "webkit", "javascript", "typescript", "chatgpt", "openai",
    ].map(InlineWord.init))

    static func matchesCodeLikeAfterBrands(_ text: String) -> Bool {
        let fast: Bool? = FP.withUTF8Bytes(text) { bytes in
            let n = bytes.count
            for i in 0..<n {
                let b = bytes[i]
                if b >= 0x80 { return nil }
                if b == 0x60 { return true }
            }
            guard let tokens = tokenizeASCII(bytes) else { return nil }
            for tok in tokens {
                let len = tok.end - tok.start
                if len >= 3 && len <= 10 && brandLowerWords.contains(tok.word) {
                    // Only rare brand words (~2%) fall back to preserve exact brand-stripped regex parity.
                    return nil
                }
            }
            for i in 0..<n {
                let b = bytes[i]
                if b == 0x5B && i + 3 < n && bytes[i + 1] == 0x63 && bytes[i + 2] == 0x78 && bytes[i + 3] == 0x2D {
                    return true
                }
                if b == 0x7B && i + 2 < n && FP.isASCIIWord(bytes[i + 1]) {
                    var k = i + 2
                    while k < n && FP.isASCIIWord(bytes[k]) { k += 1 }
                    if k < n && bytes[k] == 0x7D { return true }
                }
            }
            for idx in 0..<tokens.count {
                let tok = tokens[idx]
                let len = tok.end - tok.start
                for p in (tok.start + 1)..<max(tok.start + 1, tok.end - 1) where bytes[p] == 0x5F {
                    return true
                }
                if idx + 1 < tokens.count {
                    let next = tokens[idx + 1]
                    if next.start == tok.end + 1 && bytes[tok.end] == 0x2E {
                        let a0 = bytes[tok.start], b0 = bytes[next.start]
                        if (FP.isASCIIAlpha(a0) || a0 == 0x5F) && (FP.isASCIIAlpha(b0) || b0 == 0x5F) {
                            return true
                        }
                    }
                    if next.start == tok.end + 1 && bytes[tok.end] == 0x2D {
                        if next.end - next.start == 2 && bytes[next.start] == 0x76 && FP.isASCIIDigit(bytes[next.start + 1]) {
                            return true
                        }
                        if len == 2 && bytes[tok.start] == 0x63 && bytes[tok.start + 1] == 0x78 && next.end - next.start >= 3 {
                            var ok = true
                            for p in next.start..<(next.start + 3) {
                                let c = bytes[p]
                                if !((c >= 0x61 && c <= 0x7A) || FP.isASCIIDigit(c)) { ok = false; break }
                            }
                            if ok { return true }
                        }
                        if len >= 2 && isAllUpperASCII(bytes, tok) && isAllUpperASCII(bytes, next) {
                            return true
                        }
                    }
                }
                if len >= 2 {
                    let c0 = bytes[tok.start]
                    if c0 >= 0x61 && c0 <= 0x7A {
                        var p = tok.start + 1
                        while p < tok.end && bytes[p] >= 0x61 && bytes[p] <= 0x7A { p += 1 }
                        if p < tok.end && bytes[p] >= 0x41 && bytes[p] <= 0x5A { return true }
                    } else if c0 >= 0x41 && c0 <= 0x5A && len >= 3 {
                        if bytes[tok.start + 1] >= 0x61 && bytes[tok.start + 1] <= 0x7A {
                            var p = tok.start + 2
                            while p < tok.end && bytes[p] >= 0x61 && bytes[p] <= 0x7A { p += 1 }
                            if p < tok.end && bytes[p] >= 0x41 && bytes[p] <= 0x5A { return true }
                        }
                    }
                }
            }
            return false
        }
        if let fast { return fast }
        return P.codeLike.test(P.brands.replacingAll(in: text))
    }

    @inline(__always)
    private static func isAllUpperASCII(_ bytes: UnsafeBufferPointer<UInt8>, _ tok: Token) -> Bool {
        for p in tok.start..<tok.end {
            let b = bytes[p]
            if b < 0x41 || b > 0x5A { return false }
        }
        return tok.end > tok.start
    }

    @inline(__always)
    static func matchesToolName(_ text: String) -> Bool {
        let hasTwoHyphens: Bool = FP.withUTF8Bytes(text) { bytes in
            var hyphens = 0
            for i in 0..<bytes.count where bytes[i] == 0x2D {
                hyphens += 1
                if hyphens >= 2 { return true }
            }
            return false
        }
        return hasTwoHyphens ? P.toolName.test(text) : false
    }

    @inline(__always)
    static func matchesPrNumber(_ text: String) -> Bool {
        guard text.utf8.contains(0x23) else { return false }
        return P.prNumber.test(text)
    }

    @inline(__always)
    static func matchesSquashRepair(_ text: String) -> Bool {
        let hasSquash: Bool = FP.withUTF8Bytes(text) { bytes in
            let n = bytes.count
            guard n >= 6 else { return false }
            for i in 0...(n - 6) where FP.toLowerASCII(bytes[i]) == 0x73 && FP.eqLower(bytes, i, "squash") {
                return true
            }
            return false
        }
        return hasSquash ? P.squashRepair.test(text) : false
    }

    // MARK: - Jargon + BuilderVerb + Timing + LoadingLabel combined scanner

    private static let jargonSingleWords: Set<InlineWord> = Set([
        "gate", "gates", "target", "targets", "occlusion", "pathspec", "pathspecs", "provenance",
        "watchdog", "watchdogs", "evidence", "pager", "tunable", "tunables", "rim", "wash", "rhythm",
        "rail", "rails", "bridge", "bridges", "index", "indexes", "indexed", "cache", "cached", "caches",
        "caching", "snapshot", "snapshots", "immutable", "normalized", "normalised", "receipt",
        "receipts", "lifecycle", "daemon", "daemons", "orphan", "grace", "probe", "probes", "parity",
        "diagnostic", "diagnostics", "hitch", "hitches", "gpu", "measured", "scan", "scans", "pushes",
        "seam", "seams", "carrier", "carriers", "lane", "lanes", "ops", "payload", "payloads",
        "endpoint", "endpoints", "handshake", "handshakes", "regression", "regressions", "fallback",
        "fallbacks", "plumbing", "expectation", "expectations", "inset", "insets", "verification",
        "revision", "revisions", "superseded", "redundant", "input", "inputs", "remap", "remaps",
        "rerun", "reruns", "cell", "cells", "coverage", "warm", "warms", "warmed", "warming",
        "prewarm", "prewarms", "prewarmed", "prewarming", "signal", "signals", "chunk", "chunks",
    ].map(InlineWord.init))

    private static let builderSingleVerbs: Set<InlineWord> = Set([
        "avoid", "expose", "refresh", "release", "stabilize", "stabilise", "coalesce", "index",
        "cache", "preserve", "skip", "carry", "persist", "drop", "surface", "paint", "theme",
        "respawn", "align", "wire", "plumb", "route", "gate", "hoist", "inline", "extract",
        "rename", "bump", "tune",
    ].map(InlineWord.init))

    private static let jargonSpaceBigrams: [InlineWord: [InlineWord]] = [
        InlineWord("first"): [InlineWord("read")],
        InlineWord("stage"): [InlineWord("log")],
        InlineWord("frame"): [InlineWord("check")],
        InlineWord("state"): [InlineWord("sync"), InlineWord("machine")],
        InlineWord("surface"): [InlineWord("degraded"), InlineWord("coverage")],
        InlineWord("surfaces"): [InlineWord("degraded"), InlineWord("coverage")],
        InlineWord("tab"): [InlineWord("strip"), InlineWord("strips")],
        InlineWord("traffic"): [InlineWord("light"), InlineWord("lights")],
        InlineWord("lays"): [InlineWord("out")],
        InlineWord("subject"): [InlineWord("box")],
        InlineWord("spare"): [InlineWord("window"), InlineWord("windows")],
        InlineWord("idle"): [InlineWord("moments")],
    ]

    private static let wFail = InlineWord("fail")
    private static let wClosed = InlineWord("closed")
    private static let wSplit = InlineWord("split")
    private static let wOut = InlineWord("out")
    private static let wSpare = InlineWord("spare")
    private static let wKeep = InlineWord("keep")
    private static let wAlive = InlineWord("alive")
    private static let wReJ = InlineWord("re")
    private static let wMap = InlineWord("map")
    private static let wMaps = InlineWord("maps")
    private static let wRun = InlineWord("run")
    private static let wRuns = InlineWord("runs")
    private static let wTraffic = InlineWord("traffic")
    private static let wLight = InlineWord("light")
    private static let wLights = InlineWord("lights")

    private static func matchesJargonPrefix(_ bytes: UnsafeBufferPointer<UInt8>, _ tok: Token) -> Bool {
        switch FP.toLowerASCII(bytes[tok.start]) {
        case 0x63: return tokenHasLowerPrefix(bytes, tok, "coalesc")
        case 0x64: return tokenHasLowerPrefix(bytes, tok, "debounc")
        case 0x68: return tokenHasLowerPrefix(bytes, tok, "hydrat") || tokenHasLowerPrefix(bytes, tok, "harness")
        case 0x69: return tokenHasLowerPrefix(bytes, tok, "idempotent")
        case 0x6D: return tokenHasLowerPrefix(bytes, tok, "mutex")
        case 0x70: return tokenHasLowerPrefix(bytes, tok, "persist")
        case 0x72: return tokenHasLowerPrefix(bytes, tok, "respawn") || tokenHasLowerPrefix(bytes, tok, "reconcil")
        case 0x73: return tokenHasLowerPrefix(bytes, tok, "spawn")
        case 0x74: return tokenHasLowerPrefix(bytes, tok, "throttl")
        default: return false
        }
    }

    static func matchesJargonSignals(unquoted: String, original: String) -> Bool {
        if containsLowerASCII(original, "loading") && P.loadingLabel.test(original) {
            return true
        }
        let fast: Bool? = FP.withUTF8Bytes(unquoted) { bytes in
            guard let tokens = tokenizeASCII(bytes) else { return nil }
            let count = tokens.count
            if count == 0 { return false }

            if tokens[0].start == 0 {
                let w0 = tokens[0].word
                if builderSingleVerbs.contains(w0) { return true }
                if count >= 2 && sepIsSingleSpace(bytes, tokens[0], tokens[1]) {
                    let w1 = tokens[1].word
                    if (w0 == wFail && w1 == wClosed) || (w0 == wSplit && w1 == wOut) { return true }
                }
            }

            var hasDigit = false
            for i in 0..<bytes.count where FP.isASCIIDigit(bytes[i]) { hasDigit = true; break }
            if hasDigit && P.timing.test(unquoted) { return true }

            for i in 0..<count {
                let tok = tokens[i]
                let w = tok.word
                if tok.end - tok.start == 6 && bytes[tok.start] == 0x63 && bytes[tok.start + 1] == 0x68
                    && bytes[tok.start + 2] == 0x72 && bytes[tok.start + 3] == 0x6F
                    && bytes[tok.start + 4] == 0x6D && bytes[tok.start + 5] == 0x65 {
                    return true
                }
                if jargonSingleWords.contains(w) || matchesJargonPrefix(bytes, tok) { return true }

                if i + 1 < count {
                    let t1 = tokens[i + 1]
                    let w1 = t1.word
                    if sepIsSingleSpace(bytes, tok, t1) {
                        if let seconds = jargonSpaceBigrams[w], seconds.contains(w1) { return true }
                        if w == wSpare && tokenHasLowerPrefix(bytes, t1, "process") { return true }
                    } else if sepIsSingleHyphen(bytes, tok, t1) {
                        if (w == wKeep && w1 == wAlive)
                            || (w == wReJ && (w1 == wMap || w1 == wMaps || w1 == wRun || w1 == wRuns))
                            || (w == wTraffic && (w1 == wLight || w1 == wLights)) {
                            return true
                        }
                    }
                }
            }
            return false
        }
        if let fast { return fast }
        return P.jargon.test(unquoted) || P.jargonCased.test(unquoted)
            || P.builderVerb.test(unquoted) || P.timing.test(unquoted)
    }

    static func containsLowerASCII(_ text: String, _ needle: StaticString) -> Bool {
        let m = needle.utf8CodeUnitCount
        return FP.withUTF8Bytes(text) { bytes in
            let n = bytes.count
            guard n >= m else { return false }
            let first = needle.utf8Start[0]
            for i in 0...(n - m) where FP.toLowerASCII(bytes[i]) == first && FP.eqLower(bytes, i, needle) {
                return true
            }
            return false
        }
    }

    static func mayRewrite(_ text: String) -> Bool {
        FP.withUTF8Bytes(text) { bytes in
            let n = bytes.count
            if n >= 7 && FP.toLowerASCII(bytes[0]) == 0x72 && FP.toLowerASCII(bytes[1]) == 0x65 {
                return true
            }
            for i in 0..<n {
                let c = FP.toLowerASCII(bytes[i])
                if c == 0x63 && i + 6 < n && FP.eqLower(bytes, i, "connect") { return true }
                if c == 0x6F && i + 6 < n && FP.eqLower(bytes, i, "offline") { return true }
                if c == 0x6C && i + 6 < n && FP.eqLower(bytes, i, "loading") { return true }
            }
            return false
        }
    }
}
