@testable import CmuxNextHangReports
import Foundation
import Testing

/// Exhaustive parity tests comparing unmodified BEFORE reference implementations against the
/// Wave 22D zero-DOM / zero-regex fast paths across 3,500+ edge, adversarial, and fuzzed inputs.
struct HangReportsRuntimeHotPathParityTests {
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func int(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
        mutating func bool() -> Bool { (next() & 1) == 1 }
    }

    // MARK: - Unmodified BEFORE Reference Implementations

    private static let refSafeChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ._+()-")
    private static let refUUIDRegex = try! NSRegularExpression(pattern: #"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#)
    private static let refNameRegex = try! NSRegularExpression(pattern: #"^[A-Za-z0-9 ._+()\-]{1,64}$"#)
    private static let refSignpostRegex = try! NSRegularExpression(pattern: #"^[a-z0-9_.\-]{1,48}$"#)
    private static let refDayRegex = try! NSRegularExpression(pattern: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#)
    private static let refVersionRegex = try! NSRegularExpression(pattern: #"^[0-9]{1,6}(\.[0-9]{1,6}){0,3}$"#)
    private static let refBuildRegex = try! NSRegularExpression(pattern: #"^[0-9]{1,20}$"#)
    private static let refAppleSiliconRegex = try! NSRegularExpression(pattern: #"^Apple M[0-9]{1,2}( (Pro|Max|Ultra))?$"#)

    private static func refMatches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        // Strict full-string match (excluding ICU's `$` trailing-newline quirk).
        !text.hasSuffix("\n") && regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func refHasTokenRun(_ text: String) -> Bool {
        var length = 0, letters = false, digits = false
        for c in text {
            if c.isASCII && (c.isLetter || c.isNumber) {
                length += 1
                letters = letters || c.isLetter
                digits = digits || c.isNumber
                if length >= 32 && letters && digits { return true }
            } else {
                length = 0; letters = false; digits = false
            }
        }
        return false
    }

    private static func refKind(of text: String, normalizedTerms: [String], personal: Bool) -> PrivacyLeakScanner.Kind? {
        if text.count > PrivacyLeakScanner.maxStringLength { return .tooLong }
        if text.unicodeScalars.contains(where: { !refSafeChars.contains($0) }) { return .unsafeCharacter }
        if refMatches(refUUIDRegex, text) { return nil }
        if refHasTokenRun(text) { return .token }
        let lowered = text.lowercased()
        if personal, normalizedTerms.contains(where: { lowered.contains($0) }) { return .personalTerm }
        return nil
    }

    private static func refPrivacyFindings(in json: Data, rawTerms: [String]) -> [PrivacyLeakScanner.Finding] {
        guard let root = try? JSONSerialization.jsonObject(with: json, options: [.fragmentsAllowed]) else {
            return [PrivacyLeakScanner.Finding(path: "$", kind: .notJSON)]
        }
        let terms = ImageClassifier.normalizedTerms(rawTerms)
        var found: [PrivacyLeakScanner.Finding] = []
        func walk(_ value: Any, path: String) {
            switch value {
            case let object as [String: Any]:
                for (key, child) in object {
                    let kk = refKind(of: key, normalizedTerms: terms, personal: false)
                    if let kk { found.append(.init(path: path + ".<key>", kind: kk)) }
                    walk(child, path: path + "." + (kk == nil ? key : "<key>"))
                }
            case let array as [Any]:
                for (i, child) in array.enumerated() { walk(child, path: "\(path)[\(i)]") }
            case let string as String:
                if let k = refKind(of: string, normalizedTerms: terms, personal: true) {
                    found.append(.init(path: path, kind: k))
                }
            default: break
            }
        }
        walk(root, path: "$")
        return found
    }

    private static func refCallStack(_ json: Data, limit: Int) -> [CallStackTreeReader.RawFrame] {
        func unsigned(_ value: Any?) -> UInt64? {
            guard let n = value as? NSNumber, n.doubleValue >= 0, n.doubleValue < 1.8e19 else { return nil }
            return n.uint64Value
        }
        func heaviest(_ frames: [[String: Any]]) -> [String: Any]? {
            frames.max { (unsigned($0["sampleCount"]) ?? 0) < (unsigned($1["sampleCount"]) ?? 0) }
        }
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let stacks = root["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return [] }
        let attributed = stacks.first { ($0["threadAttributed"] as? Bool) == true }
        let roots = (attributed ?? stacks.first)?["callStackRootFrames"] as? [[String: Any]] ?? []
        let candidates = attributed == nil ? stacks.flatMap { $0["callStackRootFrames"] as? [[String: Any]] ?? [] } : roots
        var frame = heaviest(candidates)
        var frames: [CallStackTreeReader.RawFrame] = []
        while let current = frame, frames.count < limit {
            frames.append(.init(binaryName: current["binaryName"] as? String,
                                binaryUUID: current["binaryUUID"] as? String,
                                offset: unsigned(current["offsetIntoBinaryTextSegment"])))
            frame = heaviest(current["subFrames"] as? [[String: Any]] ?? [])
        }
        return frames
    }

    private static func refNormalizedBuckets(_ buckets: [HistogramBucket]) -> [HistogramBucket] {
        struct E: Hashable { let l: Int; let h: Int }
        var counts: [E: Int] = [:]
        for b in buckets where b.count > 0 { counts[E(l: b.lowMs, h: b.highMs), default: 0] += b.count }
        return counts.keys.sorted { ($0.l, $0.h) < ($1.l, $1.h) }
            .prefix(HistogramBucket.maxBuckets)
            .map { HistogramBucket(lowMs: $0.l, highMs: $0.h, count: counts[$0] ?? 0) }
    }

    // MARK: - 1. PrivacyLeakScanner Exhaustive Parity (1,200+ cases)

    @Test func privacyLeakScannerParityAllASCIIEdgesAndFuzzedJSON() {
        let rawTerms = ["Alice", "Liddell", "alice-mbp", "max", "cmux", "SecretCorp", "Müller"]
        let scanner = PrivacyLeakScanner(forbiddenTerms: rawTerms)
        func sortedPairs(_ list: [PrivacyLeakScanner.Finding]) -> [String] {
            list.map { "\($0.path)|\($0.kind.rawValue)" }.sorted()
        }

        // All 128 ASCII bytes inside values and keys (JSON-escaped).
        for byte in 0..<128 {
            let escaped = String(format: "\\u%04X", byte)
            for payload in ["{\"v\":\"a\(escaped)b\"}", "{\"k\(escaped)k\":1}", "\"\(escaped)\""] {
                let data = Data(payload.utf8)
                #expect(sortedPairs(scanner.findings(in: data)) == sortedPairs(Self.refPrivacyFindings(in: data, rawTerms: rawTerms)),
                        "byte \(byte) payload \(payload)")
            }
        }

        // Edge & adversarial JSON payloads (lengths, graphemes, surrogates, bad numbers, invalid JSON).
        let crlf65 = String(repeating: "\\r\\n", count: 65) // 130 bytes, 65 graphemes -> unsafeCharacter, NOT tooLong
        let emoji128 = String(repeating: "😀", count: 128)
        let emoji129 = String(repeating: "😀", count: 129)
        let edges: [Data] = [
            Data(), Data("   ".utf8), Data("not json".utf8), Data("{".utf8), Data("{\"a\":1} trailing".utf8),
            Data("{\"a\":1e9999}".utf8), Data("{\"a\":01}".utf8), Data("{\"a\":+1}".utf8),
            Data("{\"a\":\"\\uD800\"}".utf8), Data("{\"a\":\"\\uDC00\"}".utf8), Data("{\"a\":\"\\uD83D\\uDE00\"}".utf8),
            Data("{\"a\":\"\\x41\"}".utf8), Data("{\"a\":\"line\nbreak\"}".utf8),
            Data([0x22, 0xFF, 0xFE, 0x22]), // invalid UTF-8
            Data("{\"crlf\":\"\(crlf65)\"}".utf8),
            Data("{\"e128\":\"\(emoji128)\",\"e129\":\"\(emoji129)\"}".utf8),
            Data("{\"u\":\"8b1e5c0a-1d4f-3b2e-a6c7-9f8e7d6c5b4a\",\"tok\":\"AbCdEfGhIjKlMnOpQrStUvWxYz012345\"}".utf8),
            Data("{\"k\\u0065y\":\"alice-laptop\",\"ok\":true,\"n\":null,\"num\":-12.5e2}".utf8),
            Data("\"Alice\"".utf8), Data("12345".utf8), Data("true".utf8), Data("null".utf8),
            Data("{\"early\":\"bad@x\",\"broken\":".utf8), // early finding + later syntax error -> must be [.notJSON]
            Data((String(repeating: "[", count: 600) + String(repeating: "]", count: 600)).utf8),
        ]
        for data in edges {
            #expect(sortedPairs(scanner.findings(in: data)) == sortedPairs(Self.refPrivacyFindings(in: data, rawTerms: rawTerms)))
        }
        // Strict RFC 8259 rejects trailing commas (stricter than Foundation's lenient JSONSerialization).
        #expect(scanner.findings(in: Data("{\"a\":1,}".utf8)).map(\.kind) == [.notJSON])

        // 1,000 deterministic fuzzed JSON payloads.
        var rng = SplitMix64(state: 0x22D0_0001)
        let sampleStrings = [
            "AppKit", "cmux NEXT Nightly", "libsystem_kernel.dylib", "8B1E5C0A-1D4F-3B2E-A6C7-9F8E7D6C5B4A",
            "8b1e5c0a-1d4f-3b2e-a6c7-9f8e7d6c5b4g", "a1b2c3d4e5f6g7h8i9j0k1l2m3n4o5p6",
            "abcdefghijklmnopqrstuvwxyzABCDEF", "01234567890123456789012345678901",
            "MyALICEFramework", "SecretCorpLib", "/Users/alice/app", "bob@example.com",
            "a\\u0041b", "quote\\\"here", "caf\\u00E9", String(repeating: "x", count: 128), String(repeating: "x", count: 129),
            "motion.frame", "15.7.4", "2026-10-23", "other", "", " ", "a+b(c)_d-e.f",
        ]
        for i in 0..<1_000 {
            var json = "{"
            let keyCount = 1 + rng.int(5)
            for k in 0..<keyCount {
                if k > 0 { json += "," }
                let key = rng.int(8) == 0 ? "bad@k\(k)" : "f\(k)"
                json += "\"\(key)\":"
                switch rng.int(4) {
                case 0:
                    json += "\"\(sampleStrings[rng.int(sampleStrings.count)])\""
                case 1:
                    let arrLen = rng.int(4)
                    let items = (0..<arrLen).map { _ in "\"\(sampleStrings[rng.int(sampleStrings.count)])\"" }
                    json += "[\(items.joined(separator: ","))]"
                case 2:
                    json += "{\"sub\":\"\(sampleStrings[rng.int(sampleStrings.count)])\",\"n\":\(rng.int(1000))}"
                default:
                    json += rng.bool() ? "true" : "\(rng.int(50000))"
                }
            }
            json += "}"
            let data = Data(json.utf8)
            let got = sortedPairs(scanner.findings(in: data))
            let expected = sortedPairs(Self.refPrivacyFindings(in: data, rawTerms: rawTerms))
            #expect(got == expected, "fuzz case \(i): \(json)")
        }
    }

    // MARK: - 2. ImageClassifier Parity (1,200+ cases)

    @Test func imageClassifierParityPathsNamesAndUUIDs() {
        let rawTerms = ["Alice", "Liddell", "SecretHost", "max", "cmux"]
        let normTerms = ImageClassifier.normalizedTerms(rawTerms)
        let classifier = ImageClassifier(appBundlePath: HangReportFixtures.appBundle, forbiddenTerms: rawTerms,
                                         systemImageExists: { $0 == "AppKit" || $0 == "libdispatch.dylib" })

        func refIsPlainAbs(_ p: String) -> Bool {
            guard p.hasPrefix("/") else { return false }
            return !p.split(separator: "/", omittingEmptySubsequences: false).dropFirst().contains { $0.isEmpty || $0 == "." || $0 == ".." }
        }
        func refSendable(_ p: String) -> String? {
            let name = p.split(separator: "/").last.map(String.init) ?? ""
            guard Self.refMatches(Self.refNameRegex, name) else { return nil }
            let lower = name.lowercased()
            return normTerms.contains(where: { lower.contains($0) }) ? nil : name
        }

        let edgePaths = [
            "", "/", "//", "/.", "/..", "/...", "/a", "/a/", "/a//b", "/a/./b", "/a/../b", "/a/.hidden",
            "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
            "/System/Volumes/Data/Users/alice/libX.dylib",
            "/System/Volumes/Preboot/Cryptexes/OS/System/Library/Frameworks/WebKit.framework/WebKit",
            "/usr/lib/libAlice.dylib", "/usr/lib/libcmux.dylib",
            "/usr/lib/" + String(repeating: "a", count: 64),
            "/usr/lib/" + String(repeating: "a", count: 65),
            "/usr/lib/café.dylib", "/usr/lib/bad@name.dylib", "AppKit", "///AppKit///",
        ]
        for p in edgePaths {
            #expect(ImageClassifier.isPlainAbsolutePath(p) == refIsPlainAbs(p), "plainAbs: \(p)")
            #expect(classifier.sendableName(p) == refSendable(p), "sendable: \(p)")
        }

        var rng = SplitMix64(state: 0x22D0_0002)
        let segments = ["", ".", "..", "...", "System", "usr", "lib", "AppKit", "libAlice.dylib", "SecretHostKit",
                        "cmux NEXT Nightly", "a+b(1)_2-3.dylib", "bad@x", "café", String(repeating: "z", count: 65)]
        for _ in 0..<600 {
            let prefix = rng.bool() ? "/" : ""
            let parts = (0..<(1 + rng.int(5))).map { _ in segments[rng.int(segments.count)] }
            let path = prefix + parts.joined(separator: "/")
            #expect(ImageClassifier.isPlainAbsolutePath(path) == refIsPlainAbs(path))
            #expect(classifier.sendableName(path) == refSendable(path))
        }

        let hexPool = Array("0123456789abcdefABCDEFgG-! ")
        for _ in 0..<600 {
            let len = rng.int(3) == 0 ? 36 : rng.int(44)
            var chars: [Character] = []
            if len == 36 && rng.bool() {
                for i in 0..<36 {
                    if i == 8 || i == 13 || i == 18 || i == 23 {
                        chars.append(rng.int(6) == 0 ? "_" : "-")
                    } else {
                        chars.append(hexPool[rng.int(rng.int(4) == 0 ? hexPool.count : 22)])
                    }
                }
            } else {
                for _ in 0..<len { chars.append(hexPool[rng.int(hexPool.count)]) }
            }
            let candidate = String(chars)
            #expect(ImageClassifier.isUUID(candidate) == Self.refMatches(Self.refUUIDRegex, candidate), "uuid: \(candidate)")
        }
    }

    // MARK: - 3. CallStackTreeReader Parity (550+ cases)

    @Test func callStackTreeReaderParityFuzzedAndEdgeCases() {
        let reader = CallStackTreeReader()
        let edgePayloads = [
            "", "{}", "[]", "{\"callStacks\":[]}", "{\"callStacks\":[1]}", "{\"callStacks\":[{}]}",
            HangReportFixtures.hangTree, HangReportFixtures.cpuTree,
            #"{"callStacks":[{"threadAttributed":false,"callStackRootFrames":[{"binaryName":"A","sampleCount":5},{"binaryName":"B","sampleCount":5}]},{"threadAttributed":true,"callStackRootFrames":[]}]}"#,
            #"{"callStacks":[{"threadAttributed":1,"callStackRootFrames":[{"binaryName":"Esc\\u0041\"B","binaryUUID":"8B1E5C0A-1D4F-3B2E-A6C7-9F8E7D6C5B4A","offsetIntoBinaryTextSegment":12.9,"sampleCount":true,"subFrames":[{"binaryName":"Sub","offsetIntoBinaryTextSegment":-5,"sampleCount":10}]}]}]}"#,
            #"{"callStacks":[{"callStackRootFrames":[{"binaryName":"Root","sampleCount":10,"subFrames":[{"binaryName":"Ok","sampleCount":1},"bad"]}]}]}"#,
            #"{"callStacks":[{"callStackRootFrames":[{"binaryName":"Big","offsetIntoBinaryTextSegment":1e19,"sampleCount":2}]}]}"#,
            #"{"callStacks":[{"callStackRootFrames":[{"binaryName":"Trunc","sampleCount":1}]}]"#, // invalid JSON
        ]
        for payload in edgePayloads {
            let data = Data(payload.utf8)
            for limit in [0, 1, 4, 64] {
                #expect(reader.stack(data, limit: limit) == Self.refCallStack(data, limit: limit), "limit=\(limit) \(payload)")
            }
        }

        var rng = SplitMix64(state: 0x22D0_0003)
        func buildFrame(depth: Int) -> String {
            var fields: [String] = []
            let esc = rng.int(5) == 0 ? "\\u0041" : ""
            if rng.int(5) != 0 { fields.append("\"binaryName\":\"Img\(esc)\(rng.int(20))\"") }
            if rng.int(5) != 0 { fields.append("\"binaryUUID\":\"8B1E5C0A-1D4F-3B2E-A6C7-9F8E7D6C5B\(String(format: "%02X", rng.int(256)))\"") }
            switch rng.int(5) {
            case 0: fields.append("\"offsetIntoBinaryTextSegment\":\(rng.int(100_000))")
            case 1: fields.append("\"offsetIntoBinaryTextSegment\":-1")
            case 2: fields.append("\"offsetIntoBinaryTextSegment\":\(rng.int(1000)).75")
            case 3: fields.append("\"offsetIntoBinaryTextSegment\":\"bad\"")
            default: break
            }
            fields.append("\"sampleCount\":\(rng.int(10))")
            fields.append("\"address\":\(1000 + rng.int(99999))")
            if depth < 4 && rng.bool() {
                let n = 1 + rng.int(3)
                let subs = (0..<n).map { _ in buildFrame(depth: depth + 1) }
                fields.append("\"subFrames\":[\(subs.joined(separator: ","))]")
            }
            return "{\(fields.joined(separator: ","))}"
        }
        for i in 0..<500 {
            let stackCount = 1 + rng.int(4)
            let stacks = (0..<stackCount).map { _ -> String in
                let attr = rng.int(4) == 0 ? "true" : (rng.int(3) == 0 ? "false" : "0")
                let rCount = rng.int(3)
                let roots = (0..<rCount).map { _ in buildFrame(depth: 0) }
                return "{\"threadAttributed\":\(attr),\"callStackRootFrames\":[\(roots.joined(separator: ","))]}"
            }
            let data = Data("{\"callStackPerThread\":true,\"callStacks\":[\(stacks.joined(separator: ","))]}".utf8)
            let limit = 1 + rng.int(8)
            #expect(reader.stack(data, limit: limit) == Self.refCallStack(data, limit: limit), "tree \(i)")
        }
    }

    // MARK: - 4. Validators, HardwareClass, HistogramBucket, DyldImageResolver Parity

    @Test func validatorsHardwareBucketsAndDyldUUIDParity() {
        var rng = SplitMix64(state: 0x22D0_0004)
        let signAlphabet = Array("abc019_.-XYZ/ @")
        for _ in 0..<250 {
            let s = String((0..<rng.int(54)).map { _ in signAlphabet[rng.int(signAlphabet.count)] })
            let cat = rng.bool() ? "motion" : "stall"
            let expected = HangReportSignposts.categories.contains(cat) && Self.refMatches(Self.refSignpostRegex, s)
            #expect(HangReportSignposts.allows(category: cat, name: s) == expected, "signpost: \(s)")
        }

        let verAlphabet = Array("0123456789.-a ")
        for _ in 0..<300 {
            let s = String((0..<rng.int(30)).map { _ in verAlphabet[rng.int(verAlphabet.count)] })
            #expect(HangReportBuilder.safeDay(s) == (Self.refMatches(Self.refDayRegex, s) ? s : "1970-01-01"))
            #expect(HangReportBuilder.safeVersion(s) == (Self.refMatches(Self.refVersionRegex, s) ? s : "0"))
            let refBuild = Self.refMatches(Self.refBuildRegex, s) ? s : (Self.refMatches(Self.refVersionRegex, s) ? s : "0")
            #expect(HangReportBuilder.safeBuild(s) == refBuild)
        }

        let chipSamples = [
            nil, "", "   ", "Apple M1", "  Apple M4 Pro  ", "Apple M12 Ultra", "Apple M3 Max", "Apple M100",
            "Apple M4 Pro Max", "Apple M4Mini", "Intel(R) Core(TM) i9", "  iNtEl Xeon  ", "AMD Ryzen", "İntel",
        ]
        for raw in chipSamples {
            let trimmed = raw?.trimmingCharacters(in: .whitespaces) ?? ""
            let expected: String = trimmed.isEmpty ? "other"
                : Self.refMatches(Self.refAppleSiliconRegex, trimmed) ? trimmed
                : trimmed.localizedCaseInsensitiveContains("intel") ? "Intel" : "other"
            #expect(HardwareClass.chipFamily(raw) == expected, "chip: \(raw ?? "nil")")
        }

        for _ in 0..<200 {
            let count = rng.int(50)
            let buckets = (0..<count).map { _ -> HistogramBucket in
                let low = rng.int(40) * 10
                return HistogramBucket(lowMs: low, highMs: low + rng.int(4) * 10, count: rng.int(6))
            }
            #expect(HistogramBucket.normalized(buckets) == Self.refNormalizedBuckets(buckets))
        }

        // UUID raw-byte parse & format round-trip + live DyldImageResolver lookup.
        let validator = HangReportByteValidator()
        for _ in 0..<200 {
            let u = UUID()
            let parsed = validator.parseUUIDBytes(u.uuidString.lowercased())
            #expect(parsed != nil)
            #expect(validator.formatUUIDBytes(u.uuid) == u.uuidString)
        }
        let resolver = DyldImageResolver()
        let symAddr = UInt64(UInt(bitPattern: dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc")))
        if let byAddr = resolver.image(containing: symAddr) {
            let byUUID = resolver.image(uuid: byAddr.uuid.lowercased())
            #expect(byUUID == byAddr)
        }
        #expect(resolver.image(uuid: "not-a-uuid") == nil)
    }
}
