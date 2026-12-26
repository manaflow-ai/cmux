import Foundation

/// Value-type ASCII word-boundary scanner owning a `WordingText` input and providing single-pass
/// zero-String-allocation `area()` and `matchesInternalWordsOrBackend()` instance methods.
/// Non-ASCII inputs fall back to the original ICU regexes.
nonisolated struct WordingTokenScan: Sendable {
    let input: WordingText

    init(_ text: String) {
        self.input = WordingText(text)
    }

    var text: String { input.text }

    struct Token {
        var start: Int
        var end: Int
        var word: InlineWord
    }

    /// Packs up to 16 lowercase ASCII bytes into two UInt64 registers for zero-allocation Set/Dict lookup.
    struct InlineWord: Hashable, Sendable {
        let lo: UInt64
        let hi: UInt64

        static let overflow = InlineWord(lo: .max, hi: .max)

        @inline(__always)
        init(lo: UInt64, hi: UInt64) {
            self.lo = lo
            self.hi = hi
        }

        init(_ literal: StaticString) {
            let len = literal.utf8CodeUnitCount
            let ptr = literal.utf8Start
            var lo: UInt64 = 0
            var hi: UInt64 = 0
            for i in 0..<min(len, 8) {
                lo |= UInt64(ptr[i]) << UInt64(i << 3)
            }
            if len > 8 {
                for i in 8..<min(len, 16) {
                    hi |= UInt64(ptr[i]) << UInt64((i - 8) << 3)
                }
            }
            self.lo = lo
            self.hi = hi
        }

        @inline(__always)
        static func packLower(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int, via input: WordingText) -> InlineWord {
            let len = end - start
            if len > 16 { return .overflow }
            var lo: UInt64 = 0
            var hi: UInt64 = 0
            let firstCount = min(len, 8)
            var i = 0
            while i < firstCount {
                lo |= UInt64(input.toLowerASCII(bytes[start + i])) << UInt64(i << 3)
                i += 1
            }
            while i < len {
                hi |= UInt64(input.toLowerASCII(bytes[start + i])) << UInt64((i - 8) << 3)
                i += 1
            }
            return InlineWord(lo: lo, hi: hi)
        }
    }

    @inline(__always)
    func sepIsSingleSpace(_ bytes: UnsafeBufferPointer<UInt8>, _ a: Token, _ b: Token) -> Bool {
        b.start == a.end + 1 && bytes[a.end] == 0x20
    }

    @inline(__always)
    func sepIsSingleHyphen(_ bytes: UnsafeBufferPointer<UInt8>, _ a: Token, _ b: Token) -> Bool {
        b.start == a.end + 1 && bytes[a.end] == 0x2D
    }

    @inline(__always)
    func tokenHasLowerPrefix(_ bytes: UnsafeBufferPointer<UInt8>, _ tok: Token, _ prefix: StaticString) -> Bool {
        let len = prefix.utf8CodeUnitCount
        guard tok.end - tok.start >= len else { return false }
        return input.eqLower(bytes, tok.start, prefix)
    }

    /// Collects `[A-Za-z0-9_]+` tokens with register-packed lowercase `InlineWord`s (zero String allocations).
    func tokenizeASCII(_ bytes: UnsafeBufferPointer<UInt8>) -> [Token]? {
        let n = bytes.count
        var tokens: [Token] = []
        tokens.reserveCapacity(min(24, (n >> 2) + 1))
        var i = 0
        while i < n {
            let b = bytes[i]
            if b >= 0x80 { return nil }
            if input.isASCIIWord(b) {
                let start = i
                i += 1
                while i < n {
                    let c = bytes[i]
                    if c >= 0x80 { return nil }
                    if input.isASCIIWord(c) { i += 1 } else { break }
                }
                tokens.append(Token(start: start, end: i, word: InlineWord.packLower(bytes, start: start, end: i, via: input)))
            } else {
                i += 1
            }
        }
        return tokens
    }

    // MARK: - Area matcher (replaces 15 NSRegularExpression passes in areaOf)

    private static let wWorkspace = InlineWord("workspace")
    private static let wGroup = InlineWord("group")
    private static let wGroups = InlineWord("groups")
    private static let wNew = InlineWord("new")
    private static let wTab = InlineWord("tab")
    private static let wUpdate = InlineWord("update")
    private static let wUpdated = InlineWord("updated")
    private static let wCard = InlineWord("card")
    private static let wRoll = InlineWord("roll")
    private static let wBack = InlineWord("back")
    private static let wSub = InlineWord("sub")
    private static let wSession = InlineWord("session")
    private static let wSessions = InlineWord("sessions")
    private static let wRestart = InlineWord("restart")
    private static let wTo = InlineWord("to")
    private static let wWhat = InlineWord("what")
    private static let wS = InlineWord("s")

    private static let singleAreaWord: [InlineWord: Int] = [
        InlineWord("sidebar"): 0,
        InlineWord("composer"): 2, InlineWord("dictation"): 2,
        InlineWord("cloud"): 3,
        InlineWord("agent"): 4, InlineWord("agents"): 4, InlineWord("transcript"): 4,
        InlineWord("chat"): 4, InlineWord("chats"): 4,
        InlineWord("home"): 5, InlineWord("chief"): 5,
        InlineWord("tab"): 6, InlineWord("tabs"): 6,
        InlineWord("terminal"): 7, InlineWord("terminals"): 7, InlineWord("shell"): 7, InlineWord("scrollback"): 7,
        InlineWord("browser"): 8,
        InlineWord("palette"): 9,
        InlineWord("setting"): 10, InlineWord("settings"): 10,
        InlineWord("shortcut"): 12, InlineWord("shortcuts"): 12, InlineWord("keys"): 12,
        InlineWord("pane"): 13, InlineWord("panes"): 13, InlineWord("split"): 13, InlineWord("splits"): 13,
        InlineWord("window"): 14, InlineWord("windows"): 14,
    ]

    private static let areaByRank: [UpdatedCardWording.Area] = UpdatedCardWording.Area.allCases

    func area() -> UpdatedCardWording.Area? {
        let fast: (matched: Bool, rank: Int)? = input.withUTF8Bytes { bytes in
            guard let tokens = tokenizeASCII(bytes) else { return nil }
            var best = Int.max
            let count = tokens.count
            for i in 0..<count {
                let t0 = tokens[i]
                let w = t0.word
                if let r = Self.singleAreaWord[w], r < best {
                    best = r
                    if best == 0 { return (true, 0) }
                }
                if i + 1 < count {
                    let t1 = tokens[i + 1]
                    let w1 = t1.word
                    if sepIsSingleSpace(bytes, t0, t1) {
                        if w == Self.wWorkspace && (w1 == Self.wGroup || w1 == Self.wGroups) { return (true, 0) }
                        if 1 < best && w == Self.wNew && w1 == Self.wTab {
                            best = 1
                        } else if 11 < best && (((w == Self.wUpdate || w == Self.wUpdated) && w1 == Self.wCard) || (w == Self.wRoll && w1 == Self.wBack)) {
                            best = 11
                        }
                    } else if 4 < best && sepIsSingleHyphen(bytes, t0, t1) && w == Self.wSub && (w1 == Self.wSession || w1 == Self.wSessions) {
                        best = 4
                    }
                }
                if 11 < best && i + 2 < count {
                    let t1 = tokens[i + 1], t2 = tokens[i + 2]
                    if w == Self.wRestart && t1.word == Self.wTo && t2.word == Self.wUpdate
                        && sepIsSingleSpace(bytes, t0, t1) && sepIsSingleSpace(bytes, t1, t2) {
                        best = 11
                    } else if w == Self.wWhat && t1.word == Self.wS && t2.word == Self.wNew
                        && t1.start == t0.end + 1 && bytes[t0.end] == 0x27 && sepIsSingleSpace(bytes, t1, t2) {
                        best = 11
                    }
                }
            }
            return best < Self.areaByRank.count ? (true, best) : (false, 0)
        }
        if let fast {
            return fast.matched ? Self.areaByRank[fast.rank] : nil
        }
        return UpdatedCardWording.Area.allCases.first(where: { $0.pattern.test(text) })
    }

    // MARK: - Internal words & backend scanner

    private static let internalSingleWords: Set<InlineWord> = Set([
        "red", "test", "tests", "godfile", "baseline", "index_subscript", "int_conversion", "lint",
        "repin", "pin", "canary", "fleet", "ci", "testbox", "bisect", "fixture", "fixtures", "r2",
        "budget", "isolated", "wiring", "socket", "daemon", "struct", "type", "owner", "protocol",
        "schema", "sdk", "refactor", "smoke", "acpmux", "e2e", "gallery", "pipeline", "workflow",
        "telemetry", "benchmark", "seed", "nightly", "headless", "ffi", "rust", "regenerate", "decode",
        "renderer", "texture", "inventory", "boundary", "shim", "shims", "consumer", "consumers",
        "metrics", "postgres", "postgresql", "vitess",
    ].map(InlineWord.init))

    private static let internalSpaceBigrams: [InlineWord: [InlineWord]] = [
        InlineWord("unit"): [InlineWord("test"), InlineWord("tests")],
        InlineWord("snapshot"): [InlineWord("test"), InlineWord("tests"), InlineWord("cutoff")],
        InlineWord("crash"): [InlineWord("ratchet"), InlineWord("reporting")],
        InlineWord("review"): [InlineWord("findings"), InlineWord("fixes")],
        InlineWord("tree"): [InlineWord("key")],
        InlineWord("ffi"): [InlineWord("pin")],
        InlineWord("release"): [InlineWord("note"), InlineWord("notes"), InlineWord("notary")],
        InlineWord("exception"): [InlineWord("reporting")],
        InlineWord("frame"): [InlineWord("budget")],
        InlineWord("terminal"): [InlineWord("host")],
        InlineWord("machine"): [InlineWord("code")],
        InlineWord("scene"): [InlineWord("capture"), InlineWord("captures")],
        InlineWord("policy"): [InlineWord("log")],
        InlineWord("host"): [InlineWord("log")],
        InlineWord("force"): [InlineWord("unwrap")],
        InlineWord("store"): [InlineWord("intent")],
        InlineWord("property"): [InlineWord("model")],
        InlineWord("false"): [InlineWord("positive")],
        InlineWord("debug"): [InlineWord("report"), InlineWord("reports")],
        InlineWord("dom"): [InlineWord("event"), InlineWord("events")],
        InlineWord("keybind"): [InlineWord("action"), InlineWord("actions")],
        InlineWord("main"): [InlineWord("actor")],
        InlineWord("base"): [InlineWord("red"), InlineWord("reds")],
        InlineWord("compile"): [InlineWord("fix"), InlineWord("fixes")],
        InlineWord("byte"): [InlineWord("limit")],
        InlineWord("notes"): [InlineWord("check")],
        InlineWord("superseded"): [InlineWord("run"), InlineWord("runs")],
        InlineWord("env"): [InlineWord("projection")],
        InlineWord("environment"): [InlineWord("projection")],
        InlineWord("projection"): [InlineWord("read"), InlineWord("write"), InlineWord("shadow")],
        InlineWord("provider"): [InlineWord("allocation"), InlineWord("allocations")],
        InlineWord("credential"): [InlineWord("plumbing"), InlineWord("recovery")],
        InlineWord("keyring"): [InlineWord("credentials")],
    ]

    private static let wOsc = InlineWord("osc")
    private static let wRe = InlineWord("re")
    private static let wPin = InlineWord("pin")
    private static let wMove = InlineWord("move")
    private static let wOnly = InlineWord("only")
    private static let wOptchat = InlineWord("optchat")
    private static let wChief = InlineWord("chief")
    private static let wRelease = InlineWord("release")
    private static let wNotary = InlineWord("notary")
    private static let wCloud = InlineWord("cloud")
    private static let w3 = InlineWord("3")
    private static let wOn = InlineWord("on")
    private static let wThe = InlineWord("the")
    private static let wWire = InlineWord("wire")
    private static let wFits = InlineWord("fits")
    private static let wValidator = InlineWord("validator")
    private static let wValidate = InlineWord("validate")
    private static let wValidates = InlineWord("validates")
    private static let wHeadings = InlineWord("headings")
    private static let wAd = InlineWord("ad")
    private static let wHoc = InlineWord("hoc")
    private static let wBuild = InlineWord("build")
    private static let wBuilds = InlineWord("builds")
    private static let wCounted = InlineWord("counted")
    private static let wAs = InlineWord("as")
    private static let wFailing = InlineWord("failing")
    private static let wFeat = InlineWord("feat")
    private static let wCmux = InlineWord("cmux")
    private static let wNext = InlineWord("next")

    func matchesInternalWordsOrBackend() -> Bool {
        let fast: Bool? = input.withUTF8Bytes { bytes in
            guard let tokens = tokenizeASCII(bytes) else { return nil }
            let count = tokens.count
            for i in 0..<count {
                let t0 = tokens[i]
                let w = t0.word
                if Self.internalSingleWords.contains(w) { return true }
                let c0 = input.toLowerASCII(bytes[t0.start])
                if (c0 == 0x63 && tokenHasLowerPrefix(bytes, t0, "capabilit"))
                    || (c0 == 0x70 && tokenHasLowerPrefix(bytes, t0, "publish"))
                    || (c0 == 0x72 && tokenHasLowerPrefix(bytes, t0, "record")) {
                    return true
                }

                if i + 1 < count {
                    let t1 = tokens[i + 1]
                    let w1 = t1.word
                    if sepIsSingleSpace(bytes, t0, t1) {
                        if let seconds = Self.internalSpaceBigrams[w], seconds.contains(w1) { return true }
                        if w == Self.wOsc && t1.end > t1.start {
                            var allDigits = true
                            for p in t1.start..<t1.end where !input.isASCIIDigit(bytes[p]) { allDigits = false; break }
                            if allDigits { return true }
                        }
                    } else if sepIsSingleHyphen(bytes, t0, t1) {
                        if (w == Self.wRe && w1 == Self.wPin)
                            || (w == Self.wMove && w1 == Self.wOnly)
                            || (w == Self.wOptchat && w1 == Self.wChief)
                            || (w == Self.wRelease && w1 == Self.wNotary)
                            || (w == Self.wCloud && w1 == Self.w3) {
                            return true
                        }
                    }
                }

                if i + 2 < count {
                    let t1 = tokens[i + 1], t2 = tokens[i + 2]
                    if sepIsSingleSpace(bytes, t0, t1) && sepIsSingleSpace(bytes, t1, t2) {
                        let w1 = t1.word, w2 = t2.word
                        if (w == Self.wOn && w1 == Self.wThe && w2 == Self.wWire)
                            || (w == Self.wFits && w1 == Self.wThe && w2 == Self.wValidator)
                            || ((w == Self.wValidate || w == Self.wValidates) && w1 == Self.wRelease && w2 == Self.wHeadings)
                            || (w == Self.wAd && w1 == Self.wHoc && (w2 == Self.wBuild || w2 == Self.wBuilds))
                            || (w == Self.wCounted && w1 == Self.wAs && w2 == Self.wFailing) {
                            return true
                        }
                    } else if sepIsSingleHyphen(bytes, t0, t1) && sepIsSingleHyphen(bytes, t1, t2)
                        && w == Self.wFeat && t1.word == Self.wCmux && t2.word == Self.wNext {
                        return true
                    }
                }
            }
            return false
        }
        if let fast { return fast }
        return P.internalWords.test(text) || P.internalBackend.test(text)
    }
}
