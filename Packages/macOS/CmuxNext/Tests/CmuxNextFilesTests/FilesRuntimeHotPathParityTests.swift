import CryptoKit
import Darwin
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import CmuxNextFiles

/// Deterministic SplitMix64 PRNG for reproducible fuzz parity checks.
private struct SplitMixPRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(below upper: Int) -> Int { Int(next() % UInt64(upper)) }
    mutating func pick<T>(_ array: [T]) -> T { array[int(below: array.count)] }
}

/// Unmodified BEFORE reference implementations for bit-exact parity verification.
private struct FilesBeforeReference {
    private static let punctuationRank: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 128)
        for (i, b) in Array("_-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$".utf8).enumerated() { table[Int(b)] = UInt8(0x02 + i) }
        table[0x20] = 0x01; table[0x09] = 0x01
        return table
    }()

    func sortKeyBytes(_ name: String) -> [UInt8] {
        var out: [UInt8] = []
        let src = name.utf8.allSatisfy({ $0 < 0x80 })
            ? name : name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        var digits: [UInt8] = []
        func flush() {
            guard !digits.isEmpty else { return }
            var s = 0
            while s < digits.count - 1, digits[s] == 0x30 { s += 1 }
            let sig = digits[s...]
            out.append(0x40); out.append(UInt8(min(sig.count, 0xFF))); out.append(contentsOf: sig)
            digits.removeAll(keepingCapacity: true)
        }
        for byte in src.utf8 {
            if byte >= 0x30, byte <= 0x39 { digits.append(byte); continue }
            flush()
            switch byte {
            case 0x41...0x5A: out.append(byte + 0x20)
            case 0x61...0x7A: out.append(byte)
            case 0..<0x80: let r = Self.punctuationRank[Int(byte)]; out.append(r == 0 ? 0x01 : r)
            default: out.append(byte)
            }
        }
        flush()
        return out
    }

    func openKind(fileName: String, isDirectory: Bool, isPackage: Bool) -> FileOpenKind {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if isDirectory { return isPackage || FileOpenKind.packageExtensions.contains(ext) ? .app : .folder }
        if FileOpenKind.markdownExtensions.contains(ext) { return .markdown }
        if FileOpenKind.webExtensions.contains(ext) { return .web }
        if FileOpenKind.previewExtensions.contains(ext) { return .preview }
        if ext.isEmpty || FileOpenKind.textExtensions.contains(ext) { return .editor }
        if FileOpenKind.otherExtensions.contains(ext) { return .other }
        guard let type = UTType(filenameExtension: ext), type.isDeclared else { return .editor }
        let text: [UTType] = [.text, .sourceCode, .script, .json, .xml, .propertyList, .yaml]
        return text.contains { type.conforms(to: $0) } ? .editor : .other
    }

    func matcherMatches(query: String, name: String) -> Bool {
        let folded = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return folded.isEmpty || name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).contains(folded)
    }

    func typeSelectMatch(_ prefix: String, in entries: [FileEntry]) -> Int? {
        guard !entries.isEmpty, !prefix.isEmpty else { return nil }
        let needle = prefix.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        if let exact = entries.firstIndex(where: {
            $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).hasPrefix(needle)
        }) { return exact }
        let key = FileNameSortKey(prefix)
        let after = entries.indices.filter { entries[$0].sortKey.compare(key) > 0 }
            .min { entries[$0].sortKey < entries[$1].sortKey }
        return after ?? entries.indices.last
    }

    func completions(for text: String, names: [String]) -> [String] {
        let prefix = (text.hasSuffix("/") ? "" : (text as NSString).lastPathComponent)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return names.filter { !$0.hasPrefix(".") || prefix.hasPrefix(".") }
            .filter { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).hasPrefix(prefix) }
            .sorted { FileNameSortKey($0) < FileNameSortKey($1) }
    }

    func parseGitStatusZ(_ data: Data, strippingPrefix prefix: String) -> [String: String] {
        guard !data.isEmpty else { return [:] }
        let tokens = data.split(separator: 0, omittingEmptySubsequences: false)
        var statuses: [String: String] = [:]
        var index = 0
        while index < tokens.count && statuses.count < 2_000 {
            let slice = tokens[index]; index += 1
            guard slice.count >= 4 else { continue }
            let s = slice.startIndex
            let x = slice[s], y = slice[s + 1]
            guard slice[s + 2] == 0x20 else { continue }
            let rawPath = String(decoding: slice[(s + 3)...], as: UTF8.self)
            if x == 0x52 || x == 0x43 || y == 0x52 || y == 0x43 { index += 1 }
            if x == 0x21 && y == 0x21 { continue }
            let badge: String = if x == 0x3F && y == 0x3F { "U" } else if x == 0x52 || y == 0x52 { "R" }
                else if x == 0x44 || y == 0x44 { "D" } else if x == 0x41 || y == 0x41 { "A" } else { "M" }
            var rel = rawPath
            if !prefix.isEmpty { guard rel.hasPrefix(prefix) else { continue }; rel = String(rel.dropFirst(prefix.count)) }
            while rel.hasSuffix("/") { rel.removeLast() }
            guard !rel.isEmpty else { continue }
            statuses[rel] = badge
        }
        return statuses
    }

    func referenceWalkAndSearch(root: URL, query: String, limit: Int) throws -> [FolderNameIndex.Hit] {
        let rootPath = root.standardizedFileURL.path
        var paths: [String] = [], dirs: [Bool] = [], folded: [UInt8] = [], starts: [UInt32] = []
        rootPath.withCString { cPath in
            let argv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 2)
            defer { argv.deallocate() }
            let copy = strdup(cPath); defer { free(copy) }
            argv[0] = copy; argv[1] = nil
            guard let stream = fts_open(argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_NOSTAT, nil) else { return }
            defer { fts_close(stream) }
            let prefixLen = rootPath == "/" ? 1 : rootPath.utf8.count + 1
            while let entry = fts_read(stream) {
                let info = Int32(entry.pointee.fts_info)
                if entry.pointee.fts_level == 0 || info == FTS_DP { continue }
                let full = String(cString: entry.pointee.fts_path)
                let name = (full as NSString).lastPathComponent
                let isDir = info == FTS_D || info == FTS_DC || info == FTS_DOT
                if name.hasPrefix(".") { if isDir { fts_set(stream, entry, FTS_SKIP) }; continue }
                paths.append(String(full.utf8.dropFirst(prefixLen)) ?? name)
                dirs.append(isDir); starts.append(UInt32(folded.count))
                let f = name.precomposedStringWithCanonicalMapping
                    .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).precomposedStringWithCanonicalMapping
                folded.append(contentsOf: f.utf8); folded.append(0)
                if isDir, FileOpenKind.packageExtensions.contains((name as NSString).pathExtension.lowercased()) {
                    fts_set(stream, entry, FTS_SKIP)
                }
            }
        }
        starts.append(UInt32(folded.count))
        let needle = Array(query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).precomposedStringWithCanonicalMapping.utf8)
        guard !needle.isEmpty, limit > 0, !paths.isEmpty else { return [] }
        var buckets: [[Int]] = [[], [], [], []]
        var lastItem = -1
        folded.withUnsafeBufferPointer { hay in
            needle.withUnsafeBufferPointer { pin in
                guard let base = hay.baseAddress, let pinBase = pin.baseAddress else { return }
                var offset = 0
                while offset + needle.count <= hay.count {
                    guard let found = memmem(base + offset, hay.count - offset, pinBase, needle.count) else { break }
                    let at = base.distance(to: UnsafePointer(found.assumingMemoryBound(to: UInt8.self)))
                    var low = 0, high = starts.count - 2
                    while low < high { let mid = (low + high + 1) / 2; if Int(starts[mid]) <= at { low = mid } else { high = mid - 1 } }
                    if low != lastItem {
                        lastItem = low
                        let start = Int(starts[low]), end = Int(starts[low + 1]) - 1
                        let rank: Int
                        if at == start {
                            rank = at + needle.count == end ? 0 : 1
                        } else {
                            let b = base[at - 1]
                            let alnum = (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x7A) || b >= 0x80
                            rank = !alnum ? 2 : 3
                        }
                        if buckets[rank].count < limit { buckets[rank].append(low) }
                        if buckets[0].count >= limit { break }
                        offset = end + 1
                    } else { offset = at + 1 }
                }
            }
        }
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        var hits: [FolderNameIndex.Hit] = []
        for bucket in buckets {
            for item in bucket.sorted(by: {
                let l = starts[$0 + 1] - starts[$0], r = starts[$1 + 1] - starts[$1]
                return l != r ? l < r : paths[$0].utf8.count < paths[$1].utf8.count
            }) {
                guard hits.count < limit else { return hits }
                hits.append(.init(relativePath: paths[item], url: rootURL.appendingPathComponent(paths[item], isDirectory: dirs[item]),
                                  isDirectory: dirs[item]))
            }
        }
        return hits
    }
}

struct FilesRuntimeHotPathParityTests {
    @Test func pathScannerMatchesNSStringAcrossAllASCIIAndFuzzedPaths() {
        let scanner = FilePathFastScanner()
        var cases: [String] = [
            "", "/", "///", ".", "..", "...", "....", ".a", "..a", "...a", "a.", "a..", ".a.", ".a.b", "..a.b",
            "a.b", "a.b.c", "a/b.txt", "a/b.txt/", "a/b.txt///", "a/.hidden", "a/.hidden.txt", "a/..txt",
            "a/.", "a/..", "a/...", "a/b.", "foo .txt", "foo. txt", "a.txt ", " .a", ".. .a", "a. b.txt",
            ". .txt", "a//b.txt", "a/b..c", "a/b./c", ".txt", "..txt", "...txt", "café.TXT", "a\0.txt", "a.\0txt",
        ]
        for b in UInt8(0)..<128 {
            let c = String(UnicodeScalar(b))
            cases.append(contentsOf: ["foo." + c + "a", "foo.a" + c, c + ".TXT"])
        }
        var rng = SplitMixPRNG(seed: 0x24C1)
        let alphabet = Array("aAbBcZ019._-/ \t") + ["é", "İ", "日", "\u{0}"]
        for _ in 0..<800 {
            var s = ""; for _ in 0..<rng.int(below: 28) { s += String(rng.pick(alphabet)) }
            cases.append(s)
        }
        for path in cases {
            let ns = path as NSString
            let refExt = ns.pathExtension
            #expect(scanner.pathExtension(of: path) == refExt, "ext mismatch: \(path.debugDescription)")
            #expect(scanner.lowercasedPathExtension(of: path) == refExt.lowercased(), "lower ext mismatch: \(path.debugDescription)")
            #expect(scanner.lastPathComponent(of: path) == ns.lastPathComponent, "lastPathComponent mismatch: \(path.debugDescription)")
            let split = scanner.splitStemAndExtension(of: path)
            let refStem = refExt.isEmpty ? path : ns.deletingPathExtension
            #expect(split.stem == refStem && split.ext == refExt, "split mismatch: \(path.debugDescription)")
        }
    }

    @Test func sortKeyAndSortOrderMatchReferenceAcrossAllFieldsAndFuzzedNames() {
        let ref = FilesBeforeReference()
        var names: [String] = [
            "", "0", "000", "007", "7", "10", "9", "file 2.txt", "file 10.txt", "File 1.txt", "Résumé", "resume",
            "café", "CAFE", "ﬁle1.txt", "ＡＢＣ123", String(repeating: "9", count: 300), "0" + String(repeating: "1", count: 270),
            "a\0b", "a b", "a_b", "a-b", "a.b", "_x", "~tilde", "$dollar",
        ]
        for b in UInt8(0)..<128 { names.append(String(UnicodeScalar(b))) }
        var rng = SplitMixPRNG(seed: 0x24C2)
        let tokens = ["a", "B", "z", "0", "1", "9", "00", "42", "-", "_", ".", " ", "é", "Ü", "日", "!", "$"]
        for _ in 0..<800 {
            var s = ""; for _ in 0..<(1 + rng.int(below: 12)) { s += rng.pick(tokens) }
            names.append(s)
        }
        for name in names {
            #expect(FileNameSortKey(name).bytes == ref.sortKeyBytes(name), "sortKey mismatch: \(name.debugDescription)")
        }
        for i in 0..<300 {
            let a = FileNameSortKey(names[i]), b = FileNameSortKey(names[(i * 37 + 13) % names.count])
            let cmp = a.compare(b)
            let exp = a.bytes.lexicographicallyPrecedes(b.bytes) ? -1 : (b.bytes.lexicographicallyPrecedes(a.bytes) ? 1 : 0)
            #expect((cmp < 0) == (exp < 0) && (cmp > 0) == (exp > 0))
        }
        let parent = URL(fileURLWithPath: "/parity")
        let exts = ["", ".txt", ".TXT", ".swift", ".mp4", ".7z", ".photoslibrary", ".verylongext123", ".café", ".a2", ".a10"]
        var entries: [FileEntry] = []
        for i in 0..<180 {
            let kind: FileKind = i % 7 == 0 ? .folder : (i % 19 == 0 ? .package : .file)
            let ext = kind == .folder ? "" : rng.pick(exts)
            let name = (i % 5 == 0 ? "SamePrefix-" : "item_") + "\(i % 29)" + (i % 11 == 0 ? "É" : "") + ext + "-\(i)"
            entries.append(FileEntry(
                name: name, in: parent, kind: kind,
                size: kind == .file ? Int64((i % 13) * 1024) : 0,
                modified: Date(timeIntervalSince1970: Double((i % 9) * 100)),
                created: Date(timeIntervalSince1970: Double((i % 11) * 50))
            ))
        }
        for field in FileSortOrder.Field.allCases {
            for asc in [true, false] {
                for ff in [true, false] {
                    let order = FileSortOrder(field: field, ascending: asc, foldersFirst: ff)
                    #expect(order.sorted(entries).map(\.name) == entries.sorted { order.inOrder($0, $1) }.map(\.name))
                }
            }
        }
    }

    @Test func matcherAndOpenKindMatchReferenceAcross1500Cases() {
        let ref = FilesBeforeReference()
        var rng = SplitMixPRNG(seed: 0x24C3)
        let pieces = ["report", "REPORT", "Report", "café", "cafe", "résumé", "ﬁ", "ß", "123", "-", "_", " ", "日本語", "a", "Z"]
        for _ in 0..<1000 {
            let q = rng.int(below: 10) == 0 ? "" : rng.pick(pieces) + (rng.int(below: 3) == 0 ? rng.pick(pieces) : "")
            let name = rng.pick(pieces) + rng.pick(pieces) + "." + rng.pick(["txt", "PDF", "html", "swift"])
            #expect(FileNameMatcher(q).matches(name) == ref.matcherMatches(query: q, name: name))
        }
        let allExts = Array(FileOpenKind.markdownExtensions) + Array(FileOpenKind.webExtensions)
            + Array(FileOpenKind.previewExtensions) + Array(FileOpenKind.textExtensions)
            + Array(FileOpenKind.otherExtensions) + Array(FileOpenKind.packageExtensions)
            + ["unknownxyz", "rtf", "plist", "app", "a b", "café", ""]
        for ext in allExts {
            for variant in [ext, ext.uppercased(), ext.capitalized] {
                let fileName = variant.isEmpty ? "Makefile" : "item.\(variant)"
                for isDir in [false, true] {
                    for isPkg in [false, true] {
                        #expect(FileOpenKind(fileName: fileName, isDirectory: isDir, isPackage: isPkg)
                                == ref.openKind(fileName: fileName, isDirectory: isDir, isPackage: isPkg))
                    }
                }
            }
        }
        #expect(FileOpenKind(fileName: NSString(string: "index.HTML") as String, isDirectory: false, isPackage: false) == .web)
    }

    @Test func folderIndexTypeSelectCompletionsBatchRenameDocumentAndGitStatusMatchReference() throws {
        let ref = FilesBeforeReference()
        let temp = try TempFolder()
        for d in ["src", "docs", "Café", ".hidden", "Bundle.app", "Bundle.app/Contents", "Lib.photoslibrary", "Lib.photoslibrary/inner"] {
            try temp.folder(d)
        }
        for (name, dir) in [
            ("report", nil), ("report.txt", nil), ("Report-1.txt", "docs"), ("my-report-2.md", "docs"),
            ("prereportpost.txt", "src"), ("myreport-report.txt", "src"), ("résumé.pdf", "Café"),
            ("secret-report.txt", ".hidden"), ("inside-app-report.txt", "Bundle.app/Contents"),
            ("inside-photos.txt", "Lib.photoslibrary/inner"), ("rep", "src"),
        ] as [(String, String?)] { try temp.file(name, in: dir) }
        for i in 0..<25 {
            try temp.file("rep-\(i).txt", in: "src")
            try temp.file("x-rep-\(i).txt", in: "docs")
            try temp.file("zzrep\(i).txt", in: "docs")
        }
        let index = try FolderNameIndex.build(root: temp.url)
        for limit in [1, 3, 10, 50, 200] {
            for q in ["report", "rep", "RESUME", "cafe", "bundle", "secret", "inside", "a\0b", "", "zzz"] {
                let actual = index.search(q, limit: limit)
                let expected = try ref.referenceWalkAndSearch(root: temp.url, query: q, limit: limit)
                #expect(actual == expected, "FolderNameIndex mismatch q=\(q.debugDescription) limit=\(limit)")
            }
        }
        let parent = URL(fileURLWithPath: "/ts")
        let tsNames = ["alpha.txt", "Beta 2.txt", "Beta 10.txt", "Café.md", "delta.swift", ".dotfile", "zeta.log"]
        let tsEntries = FileSortOrder().sorted(tsNames.map { FileEntry(name: $0, in: parent, kind: .file) })
        let buf = TypeSelectBuffer(), resolver = GoToFolderResolver(home: parent)
        for prefix in ["a", "BE", "cafe", "c", "g", "zz", ".d", "b", ""] {
            #expect(buf.match(prefix, in: tsEntries) == ref.typeSelectMatch(prefix, in: tsEntries))
            #expect(resolver.completions(for: "/dir/" + prefix, names: tsNames) == ref.completions(for: "/dir/" + prefix, names: tsNames))
        }
        let namer = FileNamer()
        for b in UInt8(0)..<128 {
            let s = "a" + String(UnicodeScalar(b)) + "b"
            let exp = !s.isEmpty && s != "." && s != ".." && !s.contains("/") && !s.contains("\u{0}") && s.utf8.count <= 255
            #expect(namer.isValid(s) == exp)
        }
        #expect(!namer.isValid(String(repeating: "a", count: 256)) && namer.isValid(String(repeating: "a", count: 255)))
        #expect(BatchRename(rule: .format(base: "Shot", style: .counter, position: .afterName, start: -2))
            .plan(["a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg"], taken: []).map(\.to)
            == ["Shot -0002.jpg", "Shot -0001.jpg", "Shot 00000.jpg", "Shot 00001.jpg", "Shot 00002.jpg"])
        #expect(BatchRename(rule: .format(base: "X", style: .counter, position: .afterName, start: 99_999))
            .plan(["a.txt", "b.txt"], taken: []).map(\.to) == ["X 99999.txt", "X 100000.txt"])
        #expect(BatchRename(rule: .replace(find: "Img", with: "Photo", caseSensitive: false))
            .plan(["IMG_1.jpg", "img_2.png", "other.txt", "a//b.txt"], taken: []).map(\.to)
            == ["Photo_1.jpg", "Photo_2.png", "other.txt", "a/b.txt"])
        let doc = FileDocument()
        for data in [Data(), Data("hello\n".utf8), Data("café 日本語 🚀\u{FFFD}".utf8),
                     Data([0x80, 0xC0, 0xAF, 0xED, 0xA0, 0x80]),
                     Data(repeating: 0x41, count: 7999) + Data([0x00]), Data(repeating: 0x41, count: 8000) + Data([0x00])] {
            #expect(doc.hash(data) == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
            #expect(doc.isBinary(data) == data.prefix(FileDocument.binaryProbeBytes).contains(0))
            let t = String(decoding: data, as: UTF8.self)
            let actual = doc.decode(data)
            #expect(actual.text == t && actual.exact == t.utf8.elementsEqual(data))
        }
        var gitPayload = Data()
        for e in [" M pkg/a.swift", "?? pkg/new/", "A  pkg/added.swift", "D  pkg/del.swift",
                  "R  pkg/newname.swift", "pkg/oldname.swift", "C  pkg/copied.swift", "pkg/src.swift",
                  "!! pkg/ignored.o", " M other/file.swift", " M pkg/café.swift", "bad", "XY_nospace"] {
            gitPayload.append(contentsOf: e.utf8); gitPayload.append(0)
        }
        for prefix in ["", "pkg/", "other/", "pkg/café"] {
            #expect(FileTreeLocalSupport.parseGitStatusZ(gitPayload, strippingPrefix: prefix)
                    == ref.parseGitStatusZ(gitPayload, strippingPrefix: prefix))
        }
    }
}
