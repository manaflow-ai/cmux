import CmuxNextAgentGit
import CmuxNextSettings
@testable import CmuxNextDiff
import Foundation
import Testing

/// Exhaustive BEFORE-vs-AFTER parity suite for Wave 25C CmuxNextDiff runtime hot paths.
/// Compares unmodified BEFORE reference implementations against the optimized UTF-8 engines
/// across 2,000+ deterministic fuzzed and adversarial edge cases.
struct DiffRuntimeHotPathParityTests {
    // MARK: - Deterministic PRNG

    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func int(in range: Range<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
        mutating func pick<T>(_ array: [T]) -> T { array[int(in: 0..<array.count)] }
        mutating func bool() -> Bool { (next() & 1) == 1 }
    }

    // MARK: - Unmodified BEFORE Reference Implementations

    private static func refQuoted(_ path: String) -> String {
        guard path.unicodeScalars.contains(where: { $0 == "\"" || $0 == "\\" || $0.value < 0x20 || $0.value == 0x7F }) else {
            return path
        }
        var out = "\""
        for scalar in path.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F: out += String(format: "\\%03o", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    private static func refHunkStarts(_ line: String) -> (old: Int, new: Int)? {
        let fields = line.split(separator: " ")
        guard fields.count >= 3, fields[1].hasPrefix("-"), fields[2].hasPrefix("+"),
              let old = Int(fields[1].dropFirst().split(separator: ",").first ?? ""),
              let new = Int(fields[2].dropFirst().split(separator: ",").first ?? "") else { return nil }
        return (old, new)
    }

    private static func refCutHunks(_ patch: String) -> String {
        var lines = patch.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        guard let header = lines.lastIndex(where: { $0.hasPrefix("@@ ") }),
              let starts = refHunkStarts(lines[header]) else { return "" }
        let body = lines[(header + 1)...].filter { !$0.hasPrefix("\\") }
        let old = body.filter { !$0.hasPrefix("+") }.count, new = body.filter { !$0.hasPrefix("-") }.count
        guard old + new > 0 else { return lines[..<header].map { $0 + "\n" }.joined() }
        lines[header] = "@@ -\(starts.old),\(old) +\(starts.new),\(new) @@"
        return lines.map { $0 + "\n" }.joined()
    }

    private static func refMakeTurnPatch(_ diff: JSONValue) -> String {
        var out = ""
        for file in diff["files"]?.arrayValue ?? [] {
            guard let path = file["path"]?.stringValue, !path.isEmpty else { continue }
            let status = file["status"]?.stringValue ?? "modified"
            let old = status == "renamed" ? file["previous_path"]?.stringValue ?? path : path
            let added = status == "added" || status == "untracked"
            let deleted = status == "deleted"
            out += "diff --git \(refQuoted("a/" + old)) \(refQuoted("b/" + path))\n"
            if added { out += "new file mode 100644\n" }
            if deleted { out += "deleted file mode 100644\n" }
            var hunks = file["patch"]?.stringValue ?? ""
            if file["patch_truncated"]?.boolValue == true { hunks = refCutHunks(hunks) }
            if old != path {
                let pure = hunks.isEmpty && file["patch_truncated"]?.boolValue != true && file["binary"]?.boolValue != true
                    && (file["additions"]?.intValue ?? 0) + (file["deletions"]?.intValue ?? 0) == 0
                out += "similarity index \(pure ? 100 : 50)%\n"
                out += "rename from \(refQuoted(old))\nrename to \(refQuoted(path))\n"
            }
            let from = added ? "/dev/null" : refQuoted("a/" + old)
            let to = deleted ? "/dev/null" : refQuoted("b/" + path)
            if file["binary"]?.boolValue == true {
                out += "Binary files \(from) and \(to) differ\n"
                continue
            }
            guard !hunks.isEmpty else { continue }
            out += "--- \(from)\n+++ \(to)\n" + hunks
            if !hunks.hasSuffix("\n") { out += "\n" }
        }
        return out
    }

    private static func refHunkCount(_ range: Substring, prefix: Character) -> Int? {
        guard range.first == prefix else { return nil }
        let value = range.dropFirst().split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
        guard let start = Int(value[0]), start >= 0 else { return nil }
        guard value.count == 2 else { return 1 }
        guard let count = Int(value[1]), count >= 0 else { return nil }
        return count
    }

    private static func refHunkCounts(_ header: String) -> (old: Int, new: Int)? {
        guard let start = header.index(header.startIndex, offsetBy: 3, limitedBy: header.endIndex),
              let end = header[start...].range(of: " @@") else { return nil }
        let ranges = header[start..<end.lowerBound].split(separator: " ")
        guard ranges.count >= 2,
              let old = refHunkCount(ranges[0], prefix: "-"),
              let new = refHunkCount(ranges[1], prefix: "+") else { return nil }
        return (old, new)
    }

    private static func refRemoteSides(_ patch: String, status: String, contextLimit: Int) -> (old: String?, new: String?)? {
        guard patch.contains("@@") else { return nil }
        var old = "", new = ""
        var inHunk = false
        var expectedOld = 0, expectedNew = 0
        var seenOld = 0, seenNew = 0
        var leadingContext = 0, trailingContext = 0
        var changed = false
        for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(line)
            if text.hasPrefix("@@ ") {
                if inHunk && (seenOld != expectedOld || seenNew != expectedNew) { return nil }
                if inHunk && (leadingContext >= contextLimit || trailingContext >= contextLimit) { return nil }
                guard let counts = refHunkCounts(text) else { return nil }
                expectedOld = counts.old; expectedNew = counts.new
                seenOld = 0; seenNew = 0; leadingContext = 0; trailingContext = 0; changed = false; inHunk = true
                continue
            }
            guard inHunk, let first = line.first else { continue }
            if first == "\\" { continue }
            guard first == " " || first == "-" || first == "+" else { return nil }
            let body = String(line.dropFirst()) + "\n"
            switch first {
            case " ":
                seenOld += 1; seenNew += 1; old += body; new += body
                if changed { trailingContext += 1 } else { leadingContext += 1 }
            case "-": seenOld += 1; old += body; changed = true; trailingContext = 0
            case "+": seenNew += 1; new += body; changed = true; trailingContext = 0
            default: break
            }
        }
        guard inHunk, seenOld == expectedOld, seenNew == expectedNew,
              leadingContext < contextLimit, trailingContext < contextLimit else { return nil }
        return (status == "added" || status == "untracked" ? nil : old, status == "deleted" ? nil : new)
    }

    private static func refManifestEntries(
        data: Data, expectedToken: String, maximumFiles: Int
    ) -> [DiffPatchManifestScanner.Entry]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["token"] as? String == expectedToken,
              let files = object["files"] as? [[String: Any]], files.count <= maximumFiles else { return nil }
        return files.compactMap { file in
            guard let path = file["request_path"] as? String, let filePath = file["file_path"] as? String,
                  let mime = file["mime_type"] as? String else { return nil }
            let remote = !(file["remote_url"] == nil || file["remote_url"] is NSNull)
            return DiffPatchManifestScanner.Entry(requestPath: path, filePath: filePath, mimeType: mime, remote: remote)
        }
    }

    private static func refStrictlyContained(filePath: String, rootPath: String) -> Bool {
        let rootComponents = URL(fileURLWithPath: rootPath).pathComponents
        let fileComponents = URL(fileURLWithPath: filePath).pathComponents
        return fileComponents.count > rootComponents.count && Array(fileComponents.prefix(rootComponents.count)) == rootComponents
    }

    private static func refKeptBrowserThreads(in comments: JSONValue?, url: String) -> [BrowserKeptThread] {
        var out: [BrowserKeptThread] = []
        for record in comments?.arrayValue ?? [] {
            guard record["surface"]?.stringValue == "browser", record["url"]?.stringValue == url,
                  let id = record["id"]?.stringValue, let selector = record["selector"]?.stringValue, !selector.isEmpty,
                  record["sentIn"]?.stringValue != nil else { continue }
            let reply = CommentThread.agentReply(of: record)
            let thread = BrowserCommentThread(commentID: id, state: reply == nil ? .sent : .answered, reply: reply)
            out.removeAll { $0.selector == selector }
            out.append(BrowserKeptThread(selector: selector, message: record["message"]?.stringValue ?? "", thread: thread))
        }
        return out
    }

    private static func refTerminalPrompt(title: String?, cwd: String?, quote: String, message: String) -> String {
        var heading = "Terminal"
        if let title, !title.isEmpty { heading += " · " + title }
        if let cwd, !cwd.isEmpty { heading += " (`\(cwd)`)" }
        var body = quote
        while body.hasSuffix("\n") || body.hasSuffix("\r") { body.removeLast() }
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? ">" : "> " + $0 }
        var out = (["> **\(heading)**"] + lines).joined(separator: "\n")
        let note = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty { out += "\n\n" + note }
        return out
    }

    // MARK: - 1. Unified Patch Engine Parity (cutHunks, quoted, makeTurnPatch)

    @Test func quotedParityAcrossAllASCIIAndFuzzedPaths() {
        var cases: [String] = ["", "plain/file.swift", "with spaces/a b.txt", "unicode/日本語/🚀.md"]
        for b in 0..<128 {
            let s = String(UnicodeScalar(b)!)
            cases.append(s)
            cases.append("dir/\(s)/file.txt")
        }
        var rng = SplitMix64(state: 0x1111_2222_3333_4444)
        let alphabet: [String] = ["a", "z", "/", " ", "\"", "\\", "\n", "\t", "\r", "\u{00}", "\u{07}", "\u{1F}", "\u{7F}", "é", "🚀"]
        for _ in 0..<250 {
            var s = ""
            for _ in 0..<rng.int(in: 0..<20) { s += rng.pick(alphabet) }
            cases.append(s)
        }
        for path in cases {
            #expect(DiffTurnPatch.quoted(path) == Self.refQuoted(path), "Mismatch for path: \(path.debugDescription)")
        }
    }

    @Test func cutHunksAndMakeTurnPatchParityAcrossFuzzedCases() {
        var cutCases: [String] = [
            "", "\n", "\n\n", "\r\n", "no header\nline 2",
            "@@ -1,3 +1,3 @@", "@@ -1,3 +1,3 @@\n", "@@ -1,3 +1,3 @@\n\n",
            "@@ -1,3 +1,3 @@\n\\ No newline at end of file\n",
            "@@ -1 +1 @@\n-a\n+b\n@@ -9,3 +9,3 @@",
            "@@ -1 +1 @@\n-a\n+b\n@@ -9,3 +9,3 @@\n",
            "@@ -1 +1 @@\n-a\n+b\n@@ -9,3 +9,3 @@\n\\ No newline",
            "@@ -1 +1 @@\n-a\n+b\n@@ invalid header\n-x\n+y\n",
            "@@ -1,2 +1,2 @@\r\n-a\r\n+b\r\n",
            "@@ -1,2 +1,2 @@\n-\u{0301}comb\n+\u{0301}comb\n\\\u{0301}comb\n",
            "@@   -,,5   +,,8   @@ func\n ctx\n-old\n+new\n",
            "@@ -1,2 +1,2 @@\n+\n-\n \n\n",
            "\n@@ -5,1 +5,1 @@\n",
            "@@ -\u{0301}1 +1 @@\n-a\n",
            "@@ \u{0301}-1 +1 @@\n-a\n",
        ]
        var rng = SplitMix64(state: 0x5555_6666_7777_8888)
        let bodyLines = [" ctx", "-del", "+add", "\\ No newline at end of file", "", " ", "+", "-", "-\u{0301}x", "+\u{0301}y", " a\r"]
        let headers = ["@@ -1,4 +1,4 @@", "@@ -10 +20 @@ fn()", "@@ -0,0 +1,2 @@", "@@  -3,2  +4,1  @@", "@@ bad header"]
        for _ in 0..<300 {
            var patch = ""
            let hunks = rng.int(in: 0..<4)
            for h in 0..<hunks {
                if h > 0 { patch += rng.bool() ? "\n" : "\r\n" }
                patch += rng.pick(headers)
                for _ in 0..<rng.int(in: 0..<8) {
                    patch += (rng.bool() ? "\n" : "\r\n") + rng.pick(bodyLines)
                }
            }
            if rng.bool() { patch += "\n" }
            if rng.bool() { patch += "\n" }
            cutCases.append(patch)
        }
        for patch in cutCases {
            #expect(DiffTurnPatch.cutHunks(patch) == Self.refCutHunks(patch), "cutHunks mismatch: \(patch.debugDescription)")
        }

        let statuses = ["modified", "added", "untracked", "deleted", "renamed"]
        let paths = ["src/a.swift", "dir/say \"hi\".txt", "a\\b\tc.md", "plain.rs", "empty", ""]
        for _ in 0..<180 {
            var files: [JSONValue] = []
            for _ in 0..<rng.int(in: 0..<6) {
                var obj: [String: JSONValue] = [
                    "path": .string(rng.pick(paths)),
                    "status": .string(rng.pick(statuses)),
                    "patch": .string(rng.pick(cutCases)),
                    "patch_truncated": .bool(rng.bool()),
                    "binary": .bool(rng.int(in: 0..<5) == 0),
                    "additions": .number(Double(rng.int(in: 0..<4))),
                    "deletions": .number(Double(rng.int(in: 0..<4))),
                ]
                if rng.bool() { obj["previous_path"] = .string(rng.pick(paths)) }
                files.append(.object(obj))
            }
            let diff: JSONValue = ["files": .array(files)]
            #expect(DiffTurnPatch.make(diff) == Self.refMakeTurnPatch(diff))
        }
    }

    // MARK: - 2. Hunk Counts & Remote Sides Parity

    @Test func hunkCountsAndRemoteSidesParityAcrossFuzzedCases() {
        var headers: [String] = [
            "", "@@", "@@ ", "@@  @@", "@@ -1 +1 @@", "@@ -0,0 +1,5 @@",
            "@@ -1,2 +3,4 @@ func f()", "@@  -10,20   +30,40  @@ extra",
            "@@ -1,-2 +3,4 @@", "@@ -1,2 +-3,4 @@", "@@ -+1,+2 ++3,+4 @@",
            "@@ --0,-0 +-0,-0 @@", "@@ -99999999999999999999999 +1 @@",
            "😀😀😀 -1,2 +3,4 @@", "\r\n@@ -1,2 +3,4 @@", "@@ -1,2 +3,4 @@\u{0301}",
            "@@ -1,2 +3,4 \u{0301}@@", "@@ -1, +2,3 @@", "@@ -,2 +2,3 @@",
        ]
        var rng = SplitMix64(state: 0xAAAA_BBBB_CCCC_DDDD)
        let tokens = ["-1", "-0,0", "-12,34", "+1", "+0,0", "+5,6", "-a", "+b", " ", "  ", "@@", " @@", "é", "\r\n", "\u{0301}"]
        for _ in 0..<300 {
            var s = rng.bool() ? "@@ " : ""
            for _ in 0..<rng.int(in: 1..<8) { s += rng.pick(tokens) }
            headers.append(s)
        }
        for header in headers {
            let actual = DiffPageProvider.hunkCounts(header)
            let expected = Self.refHunkCounts(header)
            #expect(actual?.old == expected?.old && actual?.new == expected?.new, "hunkCounts mismatch: \(header.debugDescription)")
        }

        let engine = DiffUnifiedPatchEngine()
        let statuses = ["modified", "added", "untracked", "deleted"]
        for _ in 0..<250 {
            let status = rng.pick(statuses)
            let limit = rng.int(in: 1..<6)
            var patch = rng.bool() ? "diff --git a/x b/x\n--- a/x\n+++ b/x\n" : ""
            let hunks = rng.int(in: 0..<4)
            for _ in 0..<hunks {
                var body = ""
                var oldN = 0, newN = 0
                for _ in 0..<rng.int(in: 0..<10) {
                    let kind = rng.int(in: 0..<7)
                    switch kind {
                    case 0, 1: body += " ctx \(rng.int(in: 0..<99))\n"; oldN += 1; newN += 1
                    case 2: body += "-old \(rng.int(in: 0..<99))\n"; oldN += 1
                    case 3: body += "+new \(rng.int(in: 0..<99))\n"; newN += 1
                    case 4: body += "\\ No newline at end of file\n"
                    case 5: body += "\n"
                    default: body += "-\u{0301}comb\n"; oldN += 1
                    }
                }
                let corrupt = rng.int(in: 0..<6) == 0
                let hOld = corrupt ? oldN + 1 : oldN
                let hNew = newN
                patch += "@@ -1,\(hOld) +1,\(hNew) @@\n" + body
            }
            if rng.int(in: 0..<10) == 0 { patch += "Xbad line\n" }
            if rng.int(in: 0..<10) == 0 { patch = patch.replacingOccurrences(of: "\n", with: "\r\n") }
            let actual = engine.remoteSides(patch, status: status, contextLimit: limit)
            let expected = Self.refRemoteSides(patch, status: status, contextLimit: limit)
            #expect(actual?.old == expected?.old && actual?.new == expected?.new, "remoteSides mismatch")
        }
    }

    // MARK: - 3. Manifest JSON Scanner & Containment Parity

    @Test func manifestScannerAndContainmentParityAcrossFuzzedJSON() {
        let scanner = DiffPatchManifestScanner()
        let token = "tok-0123456789abcdef"
        var payloads: [Data] = [
            Data("{}".utf8),
            Data("[]".utf8),
            Data("{\"token\":\"\(token)\",\"files\":[]}".utf8),
            Data("{\"files\":[{\"request_path\":\"/a.patch\",\"file_path\":\"/tmp/a\",\"mime_type\":\"text/x-diff\",\"remote_url\":null}],\"token\":\"\(token)\"}".utf8),
            Data("{\"to\\u006ben\":\"\(token)\",\"files\":[{\"request_path\":\"/\\u0061.patch\",\"file_path\":\"/tmp/\\uD83D\\uDE00.patch\",\"mime_type\":\"text/x-diff\",\"remote_url\":null}]}".utf8),
            Data("{\"token\":\"wrong\",\"token\":\"\(token)\",\"files\":[{\"request_path\":\"/dup.patch\",\"file_path\":\"/a\",\"mime_type\":\"text/x-diff\",\"remote_url\":\"http://x\",\"remote_url\":null}]}".utf8),
            Data("{\"token\":\"\(token)\",\"files\":[{\"request_path\":\"/a.patch\",\"file_path\":\"/1\",\"mime_type\":\"text/x-diff\"},{\"request_path\":\"/a.patch\",\"file_path\":\"/2\",\"mime_type\":\"text/x-diff\"}]}".utf8),
            Data("{\"token\":\"\(token)\",\"files\":[123]}".utf8),
            Data("{\"token\":\"\(token)\",\"files\":[]} trailing".utf8),
            Data("{\"token\":\"\(token)\",\"files\":[{\"request_path\":\"/\\uD800.patch\",\"file_path\":\"/a\",\"mime_type\":\"text/x-diff\"}]}".utf8),
            Data("{\"token\":\"\(token)\",\"files\":[{\"request_path\":\"/a\u{0001}b\",\"file_path\":\"/a\",\"mime_type\":\"text/x-diff\"}]}".utf8),
            Data([0x7B, 0x22, 0x74, 0x6F, 0x6B, 0x65, 0x6E, 0x22, 0x3A, 0x22, 0xFF, 0x22, 0x7D]),
        ]

        var rng = SplitMix64(state: 0xDEAD_BEEF_CAFE_BABE)
        let reqs = ["/turn.patch", "/remote.patch", "/sub/a.patch", "/index.html", "/esc\\\"\\n\\u0041.patch"]
        let mimes = ["text/x-diff", "text/html", "application/octet-stream"]
        let remotes = ["null", "\"https://example.com/p\"", "123", "true", "{\"a\":1}", "[1,2]"]
        for _ in 0..<250 {
            var json = "{"
            let tokenFirst = rng.bool()
            let tokVal = rng.int(in: 0..<5) == 0 ? "other-token-000000" : token
            if tokenFirst { json += "\"token\":\"\(tokVal)\"," }
            json += "\"extra\":{\"n\":-12.34e+2,\"b\":false,\"a\":[null,true,0]},\"files\":["
            let n = rng.int(in: 0..<12)
            for i in 0..<n {
                if i > 0 { json += "," }
                if rng.int(in: 0..<25) == 0 {
                    json += "\"not-an-object\""
                    continue
                }
                var fields: [String] = []
                if rng.int(in: 0..<10) != 0 { fields.append("\"request_path\":\"\(rng.pick(reqs))\"") }
                if rng.int(in: 0..<10) != 0 { fields.append("\"file_path\":\"/tmp/root/f\(i).patch\"") }
                if rng.int(in: 0..<10) != 0 { fields.append("\"mime_type\":\"\(rng.pick(mimes))\"") }
                if rng.bool() { fields.append("\"remote_url\":\(rng.pick(remotes))") }
                json += "{\(fields.joined(separator: ","))}"
            }
            json += "]"
            if !tokenFirst { json += ",\"token\":\"\(tokVal)\"" }
            json += "}"
            payloads.append(Data(json.utf8))
        }

        for data in payloads {
            let maxFiles = 8
            let expected = Self.refManifestEntries(data: data, expectedToken: token, maximumFiles: maxFiles)
            let actual = scanner.parseManifestEntries(data: data, expectedToken: token, maximumFiles: maxFiles)
            #expect(actual == expected, "parseManifestEntries mismatch")

            let target = "/turn.patch"
            let expectedHit = expected?.first(where: { $0.requestPath == target })
            let actualHit = scanner.findManifestEntry(data: data, expectedToken: token, requestPath: target, maximumFiles: maxFiles)
            #expect(actualHit == expectedHit, "findManifestEntry mismatch")

            let refTok = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["token"] as? String
            #expect(scanner.parseBranchSessionToken(data: data) == refTok, "parseBranchSessionToken mismatch")
        }

        // Strict RFC 8259 trailing-comma rejection (Foundation JSONSerialization allows trailing commas).
        let trailingCommaPayloads: [Data] = [
            Data("{\"token\":\"\(token)\",\"files\":[],}".utf8),
            Data("{\"token\":\"\(token)\",\"files\":[{\"request_path\":\"/turn.patch\",\"file_path\":\"/a\",\"mime_type\":\"text/x-diff\",}]}".utf8),
            Data("{\"token\":\"\(token)\",\"files\":[{\"request_path\":\"/turn.patch\",\"file_path\":\"/a\",\"mime_type\":\"text/x-diff\"},]}".utf8),
        ]
        for data in trailingCommaPayloads {
            #expect(scanner.parseManifestEntries(data: data, expectedToken: token, maximumFiles: 8) == nil)
            #expect(scanner.findManifestEntry(data: data, expectedToken: token, requestPath: "/turn.patch", maximumFiles: 8) == nil)
            #expect(scanner.parseBranchSessionToken(data: data) == nil)
        }

        let roots = ["/", "/tmp/root", "/tmp/root/", "/var/folders/ab/cd"]
        let files = ["/", "/a", "/tmp/root", "/tmp/root/", "/tmp/root/a.patch", "/tmp/root/sub/b.patch", "/tmp/root2/a.patch", "/var/folders/ab/cd/x"]
        for r in roots {
            for f in files {
                #expect(scanner.isStrictlyContained(filePath: f, insideRoot: r) == Self.refStrictlyContained(filePath: f, rootPath: r))
            }
        }
    }

    // MARK: - 4. Path, Route, Token, Checkpoint, UUID & Hex Parity

    @Test func validatorParityAcrossFuzzedInputs() {
        let validator = DiffPathValidator()
        var rng = SplitMix64(state: 0x0123_4567_89AB_CDEF)
        let segs = ["src", "a", ".", "..", "", ".git", ".GIT", ".GiT", ".gitignore", "~", "~foo", "a\u{0}b", "日本語"]
        for _ in 0..<300 {
            let count = rng.int(in: 0..<5)
            let joined = (0..<count).map { _ in rng.pick(segs) }.joined(separator: "/")
            let path = rng.int(in: 0..<6) == 0 ? "/" + joined : joined
            let refBasic = !path.isEmpty && path.utf8.count <= 4096 && !path.hasPrefix("/") && !path.contains("\u{0}")
                && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
            let refStrict = !path.isEmpty && path.utf8.count <= 4096 && !path.hasPrefix("/") && !path.hasPrefix("~") && !path.contains("\u{0}")
                && !path.split(separator: "/", omittingEmptySubsequences: false).contains {
                    $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git"
                }
            #expect(validator.isRepositoryPath(path) == refBasic)
            #expect(validator.isRepositoryPath(path, maximumBytes: 4096, rejectTildeAndDotGit: true) == refStrict)

            let comps = (0..<rng.int(in: 0..<4)).map { _ in rng.pick(["a", "b.patch", ".", "..", "", "a/b", "a\\b", "é"]) }
            let refReq: String? = (!comps.isEmpty && comps.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\\") })
                ? "/" + comps.joined(separator: "/") : nil
            #expect(validator.requestPath(comps) == refReq)
        }

        // Route control scalar check across all U+0000..U+00FF + multi-byte scalars + length bounds.
        for v: UInt32 in 0...0x110 {
            guard let scalar = UnicodeScalar(v) else { continue }
            let text = "a\(scalar)b"
            let ref = (1...4096).contains(text.utf8.count) && !text.unicodeScalars.contains { $0.properties.generalCategory == .control }
            #expect(validator.isValidRouteText(text) == ref, "Route mismatch for U+\(String(v, radix: 16))")
        }
        #expect(!validator.isValidRouteText(""))
        #expect(validator.isValidRouteText(String(repeating: "a", count: 4096)))
        #expect(!validator.isValidRouteText(String(repeating: "a", count: 4097)))

        // UUID & randomHex checks.
        let uuidSamples = [
            "", "11111111-2222-3333-4444-555555555555", "ABCDEF01-2345-6789-abcd-ef0123456789",
            "11111111-2222-3333-4444-55555555555g", "11111111222233334444555555555555",
            " 11111111-2222-3333-4444-555555555555", "11111111-2222-3333-4444-555555555555 ",
            "11111111-2222-3333-4444-55555555555\u{0665}",
        ]
        for sample in uuidSamples {
            #expect(validator.isUUID(sample) == (UUID(uuidString: sample) != nil))
        }
        for len in [0, 1, 7, 8, 9, 16, 24, 33] {
            let hex = validator.randomHex(bytes: len)
            #expect(hex.utf8.count == len * 2)
            #expect(hex.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) })
        }
    }

    // MARK: - 5. Comment Deduplication, Terminal Prompt Formatting & Revert Undo State Parity

    @Test func commentFormatterAndRevertStateParityAcrossFuzzedCases() {
        var rng = SplitMix64(state: 0xFEDC_BA98_7654_3210)
        let urls = ["https://a.test", "https://b.test"]
        let selectors = ["#a", "#b", ".btn", "div > span", "", "#a"]
        let surfaces = ["browser", "browser", "browser", "diff", "terminal"]
        for _ in 0..<200 {
            var records: [JSONValue] = []
            for i in 0..<rng.int(in: 0..<25) {
                var obj: [String: JSONValue] = [
                    "id": .string("c-\(i)"),
                    "surface": .string(rng.pick(surfaces)),
                    "url": .string(rng.pick(urls)),
                    "selector": .string(rng.pick(selectors)),
                    "message": .string("msg-\(i)"),
                ]
                if rng.bool() { obj["sentIn"] = .string("sess-1") }
                if rng.bool() {
                    obj["replies"] = .array([["author": "user", "text": "hi"], ["author": "agent", "text": .string("ans-\(i)")]])
                }
                records.append(.object(obj))
            }
            let json = JSONValue.array(records)
            for url in urls {
                #expect(BrowserKeptThread.kept(in: json, url: url) == Self.refKeptBrowserThreads(in: json, url: url))
            }
        }

        let titles: [String?] = [nil, "", "zsh", "Build 🚀"]
        let cwds: [String?] = [nil, "", "/tmp/repo"]
        let quotes = [
            "", "\n", "\r", "\r\n", "a\n\n", "a\r\n", "a\n\r", "a\r\n\n",
            "line 1\n\nline 3\r\nline 4\n", "only one line", "  indented\n\t\nend\r\r\n",
        ]
        let messages = ["", "   ", "\t\n ", "hello", "  fix this  \n", "\u{00A0}nbsp\u{00A0}", "\u{3000}wide\u{2028}", "é\n\u{00A0}"]
        for title in titles {
            for cwd in cwds {
                for quote in quotes {
                    for msg in messages {
                        let term = CommentedTerminal(id: "t1", title: title, cwd: cwd)
                        #expect(term.prompt(quote: quote, message: msg) == Self.refTerminalPrompt(title: title, cwd: cwd, quote: quote, message: msg))
                    }
                }
            }
        }

        // Verify DiffRevertState O(1) byte tracking matches reference eviction rules.
        var state = DiffRevertState()
        for i in 0..<30 {
            let patch = String(repeating: "x", count: 300_000)
            let undo = AgentPaneGitDiscard.Undo(patch: patch, path: "src/a.swift", hash: "hash-\(i)")
            state.push(DiffRevertUndo(token: "t-\(i)", repository: "/repo", undo: undo))
            let total = state.undos.reduce(0) { $0 + $1.undo.patch.utf8.count }
            #expect(state.undos.count <= DiffRevertState.maximumUndos)
            #expect(total <= DiffRevertState.maximumUndoBytes)
        }
        #expect(state.take("t-29", in: "/repo")?.token == "t-29")
        #expect(state.take("t-29", in: "/repo") == nil)
        state.reset()
        #expect(state.undos.isEmpty)
    }
}
