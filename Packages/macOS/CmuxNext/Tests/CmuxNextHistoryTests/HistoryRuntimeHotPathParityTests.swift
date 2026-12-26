@testable import CmuxNextHistory
import Foundation
import Testing

@Suite("CmuxNextHistory runtime hot-path parity")
struct HistoryRuntimeHotPathParityTests {
    // MARK: - Reference baseline helpers

    private static func referenceFold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    private static func referenceApply(
        query: HistoryQuery,
        to entries: [HistoryEntry],
        now: Date,
        calendar: Calendar = .current
    ) -> [HistoryEntry] {
        let tokens = query.text.split(whereSeparator: \.isWhitespace).map { referenceFold(String($0)) }
        let interval = query.range.interval(now: now, calendar: calendar)
        var matched = entries.filter { entry in
            referenceIsDisplayable(entry)
                && (query.kinds.isEmpty || query.kinds.contains(entry.kind))
                && (interval.map { $0.contains(entry.time) } ?? true)
                && (tokens.isEmpty || {
                    let folded = referenceFold(entry.searchText)
                    return tokens.allSatisfy { folded.contains($0) }
                }())
        }
        matched.sort { ($0.time, $0.id) > ($1.time, $1.id) }
        if let limit = query.limit, matched.count > limit {
            matched.removeLast(matched.count - limit)
        }
        return matched
    }

    private static func referenceIsDisplayable(_ entry: HistoryEntry) -> Bool {
        switch entry.payload {
        case .page(let text, _):
            guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" || scheme == "file" else { return false }
            if url.isFileURL {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    return false
                }
            }
            return true
        case .location(let location, _):
            if let url = location.url, let parsed = URL(string: url) {
                if parsed.scheme?.lowercased() == "cmux" || parsed.absoluteString.lowercased() == "about:blank" {
                    return false
                }
                if parsed.isFileURL {
                    var isDirectory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: parsed.path, isDirectory: &isDirectory), isDirectory.boolValue {
                        return false
                    }
                }
            }
            return location.title != "~"
        default:
            return true
        }
    }

    private static let refSecretMarkers = [
        "password=", "passwd=", "token=", "secret=", "api_key=", "apikey=",
        "authorization:", "bearer ", "api-key", "aws_secret_access_key", "aws_session_token",
        "client_secret", "private_key", "refresh_token", "-----begin", "_authtoken", "--with-token",
    ]
    private static let refRiskyPatterns = ["rm -rf", "rm -r ", "git reset --hard", "git push --force", "sudo "]
    private static let refWhitespaceRegex = try? NSRegularExpression(pattern: #"\s+"#)
    private static let refPipesToShellRegex = try? NSRegularExpression(pattern: #"\|\s*(?:(?:/bin/)?(?:ba|z)?sh)\b"#)
    private static let refCredentialRegexes = [
        #"(?:^|\s)--?(?:password|passwd|pass|token|auth-token|access-token|secret|client-secret|private-key)(?:[=\s]|$)"#,
        #"(?:^|\s)(?:-u|--user)(?:\s+|=)?['"]?[^\s:'"]*:\S"#,
        #"(?:^|[\s;&|('"])(?:[^\s'"]*/)?(?:mysql|mariadb)[\w-]*['"]?\s(?:.*[\s'"])?-p\S"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static func referenceIsEligible(_ command: TerminalCommand) -> Bool {
        guard command.exitCode == 0,
              let text = command.command, !text.isEmpty,
              let cwd = command.cwd, !cwd.isEmpty,
              text.first?.isWhitespace != true else { return false }
        let lower = text.lowercased()
        guard !refSecretMarkers.contains(where: lower.contains),
              !referenceHasURLCredentials(in: lower) else { return false }
        let lowerRange = NSRange(lower.startIndex..., in: lower)
        guard !refCredentialRegexes.contains(where: { $0.firstMatch(in: lower, range: lowerRange) != nil }) else { return false }
        let normalized = refWhitespaceRegex?.stringByReplacingMatches(in: lower, range: lowerRange, withTemplate: " ") ?? lower
        let normalizedRange = NSRange(normalized.startIndex..., in: normalized)
        return refPipesToShellRegex?.firstMatch(in: normalized, range: normalizedRange) == nil
            && !refRiskyPatterns.contains(where: normalized.contains)
    }

    private static func referenceHasURLCredentials(in text: String) -> Bool {
        let end = text.endIndex
        var searchStart = text.startIndex
        while searchStart < end {
            let http = text.range(of: "http://", range: searchStart..<end)
            let https = text.range(of: "https://", range: searchStart..<end)
            guard let scheme = [http, https].compactMap({ $0 }).min(by: { $0.lowerBound < $1.lowerBound }) else {
                return false
            }
            let authorityStart = scheme.upperBound
            let authorityEnd = text[authorityStart...].firstIndex(where: { "/?# \t\r\n\"'<>".contains($0) }) ?? end
            let authority = text[authorityStart..<authorityEnd]
            if let at = authority.lastIndex(of: "@"), authority[..<at].contains(":") {
                return true
            }
            guard authorityEnd < end else { return false }
            searchStart = text.index(after: authorityEnd)
        }
        return false
    }

    private static func referenceLastPullRequest(in data: Data) -> URL? {
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(separator: "\n").reversed() where line.contains("pr-link") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["type"] as? String == "pr-link", let link = object["prUrl"] as? String,
                  let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
            return url
        }
        return nil
    }

    // MARK: - HistoryQuery parity

    @Test("HistoryQuery ASCII folding matches Foundation across all 128 ASCII bytes")
    func historyQueryAllASCIIBytesParity() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var entries: [HistoryEntry] = []
        for byte: UInt8 in 0..<128 {
            let ch = String(UnicodeScalar(byte))
            entries.append(HistoryEntry(
                id: "cmd:local:\(byte)",
                kind: .command,
                time: now.addingTimeInterval(-Double(byte)),
                title: "prefix_\(ch)_suffix",
                detail: "/tmp/dir",
                machineName: "local",
                payload: .command(TerminalCommand(
                    id: UInt64(byte),
                    machine: "local",
                    terminal: "t1",
                    command: "echo \(ch)",
                    cwd: "/tmp/dir",
                    exitCode: 0,
                    startedAt: now.addingTimeInterval(-Double(byte)),
                    duration: nil
                ))
            ))
        }
        for byte: UInt8 in 0..<128 {
            let ch = String(UnicodeScalar(byte))
            let q = HistoryQuery(text: ch)
            let actual = q.apply(to: entries, now: now)
            let expected = Self.referenceApply(query: q, to: entries, now: now)
            #expect(actual == expected, "Mismatch for ASCII byte \(byte)")
        }
    }

    @Test("HistoryQuery parity across Unicode, URLs, directories, ties, kinds, ranges, and limits")
    func historyQueryComprehensiveParity() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let existingDirURL = URL(fileURLWithPath: NSTemporaryDirectory()).absoluteString
        let missingFileURL = "file:///nonexistent-cmux-parity-path/index.html"
        let pageURLs = [
            "https://github.com/manaflow-ai/cmux/pull/89262?tab=files#diff-1",
            "HTTP://EXAMPLE.COM:8080/path/to/page",
            "http://foo:bar:baz/invalid-port",
            "http://[::1]:8080/ipv6",
            "https://example.com/a%20b?x=1&y=2",
            "https://example.com/two#hashes#here",
            "cmux://settings",
            "about:blank",
            "ABOUT:BLANK",
            "javascript:alert(1)",
            "not a url at all",
            existingDirURL,
            missingFileURL,
        ]
        var entries: [HistoryEntry] = []
        for (i, u) in pageURLs.enumerated() {
            entries.append(HistoryEntry(
                id: "page:p1:\(i)",
                kind: .page,
                time: now.addingTimeInterval(-Double(i * 1_000)),
                title: i % 3 == 0 ? "Café Résumé \(i)" : "Page Title \(i)\r\nLine2",
                detail: u,
                machineName: nil,
                payload: .page(url: u, profile: "p1")
            ))
        }
        // Location rows including `~`, `cmux://`, `about:blank`, directory file URL, and standard https.
        let locCases: [(String, String?)] = [
            ("~", "https://example.com"),
            ("Home", "cmux://home"),
            ("Blank", "about:blank"),
            ("TempDir", existingDirURL),
            ("Docs", "https://docs.swift.org/swift-book/"),
            ("BadURL", "http://bad url with spaces"),
            ("NoURL", nil),
            ("Fullwidth ＡＢＣ", "https://example.org/width"),
        ]
        for (i, (title, u)) in locCases.enumerated() {
            let loc = HistoryLocation(
                key: .init(machine: "local", tab: "t\(i)"), window: "w1", workspace: "ws1",
                pane: "p1", content: .browser, title: title, workspaceTitle: "Workspace \(i)",
                url: u, cwd: "/Users/dev/project"
            )
            entries.append(HistoryEntry(
                id: "loc:local:\(i)",
                kind: .location,
                time: now.addingTimeInterval(-Double(i * 400)),
                title: title,
                detail: u,
                machineName: "local",
                payload: .location(loc, isCurrent: i == 0)
            ))
        }
        // Duplicate timestamp + duplicate id stability check.
        let sharedTime = now.addingTimeInterval(-500)
        for i in 0..<6 {
            let id = i < 3 ? "dup:id" : "dup:id:\(i)"
            entries.append(HistoryEntry(
                id: id,
                kind: .command,
                time: sharedTime,
                title: "git status \(i)",
                detail: "/repo",
                machineName: "local",
                payload: .command(TerminalCommand(
                    id: UInt64(i), machine: "local", terminal: "term",
                    command: "git status --short \(i)", cwd: "/repo", exitCode: 0,
                    startedAt: sharedTime, duration: nil
                ))
            ))
        }
        // Closed + Agent entries.
        entries.append(HistoryEntry(
            id: "closed:local:1", kind: .closed, time: now.addingTimeInterval(-120),
            title: "Closed Tab", detail: "/work/naïve", machineName: "local",
            payload: .closed(ClosedItem(
                id: "1", kind: .conversationTab, title: "Closed Tab", machine: "local",
                workspace: "ws", cwd: "/work/naïve", url: nil,
                agentSession: ClosedItem.AgentSession(sessionID: "sess-99", harness: "claude")
            ))
        ))
        entries.append(HistoryEntry(
            id: "agent:local:1", kind: .agent, time: now.addingTimeInterval(-60),
            title: "Agent Run", detail: "/work/cmux", machineName: "local",
            payload: .agent(AgentSession(
                machine: "local", provider: "codex", sessionID: "abc-123",
                cwd: "/work/cmux", startedAt: now.addingTimeInterval(-60), lastActivityAt: now.addingTimeInterval(-60)
            ))
        ))

        let queries = [
            "", "   ", "github", "cafe", "CAFÉ", "resume", "abc", "naive", "git short",
            "claude sess-99", "codex abc-123", "line2", "nonexistent-token-xyz", "example.com 8080",
        ]
        let kindSets: [Set<HistoryEntry.Kind>] = [[], [.page], [.location, .command], [.closed, .agent]]
        let ranges: [HistoryRange] = [.all, .hour, .today, .week]
        let limits: [Int?] = [nil, 0, 1, 3, 5, 10, 100]

        for text in queries {
            for kinds in kindSets {
                for range in ranges {
                    for limit in limits {
                        let q = HistoryQuery(text: text, kinds: kinds, range: range, limit: limit)
                        let actual = q.apply(to: entries, now: now)
                        let expected = Self.referenceApply(query: q, to: entries, now: now)
                        #expect(actual == expected, "Mismatch for text=\(text) kinds=\(kinds) range=\(range) limit=\(String(describing: limit))")
                    }
                }
            }
        }
    }

    // MARK: - TerminalCommandEligibility & SuggestionStore parity

    @Test("TerminalCommandSuggestionStore.isEligible matches baseline NSRegularExpression across adversarial inputs")
    func terminalCommandEligibilityParity() {
        let samples = [
            "", " ", "\tleading", "\r\nleading",
            "git status", "cargo test --release", "pnpm test --filter web",
            "PASSWORD=123 cmd", "env Passwd=abc run", "TOKEN=xyz ./a.sh", "SECRET=1",
            "API_KEY=1", "apikey=1", "Authorization: Basic abc", "curl -H Bearer tok",
            "curl -H X-API-Key: k", "export AWS_SECRET_ACCESS_KEY=x", "AWS_SESSION_TOKEN=x",
            "client_secret=1", "private_key=1", "refresh_token=1", "-----BEGIN RSA PRIVATE KEY-----",
            "npm //reg/:_authToken 1", "gh auth login --with-token",
            "curl https://user:pass@example.com/a", "curl http://:pass@example.com",
            "curl https://user@example.com/a", "curl https://safe.com https://u:p@evil.com",
            "curl HTTP://u:p@HOST/path", "echo http://http://u:p@host",
            "echo https://a.com/x:y@z", "echo http://a@b:c/d",
            "tool --password x", "tool -password=x", "tool --passwd", "tool --pass x",
            "tool --passport x", "tool --token=1", "tool -token 1", "tool --tokens 1",
            "tool --auth-token x", "tool --access-token=x", "tool --secret x",
            "tool --client-secret x", "tool --private-key ./k", "foo--password x",
            "curl -u bob:pw https://x", "curl --user bob:pw https://x", "curl --user=bob:pw https://x",
            "curl -ubob:pw https://x", "curl -u :pw https://x", "curl -u :pw https://x",
            "curl -u \":pw\" https://x", "curl -u bob: https://x", "curl -u bob https://x",
            "curl -u==:pw https://x", "curl -u :pw https://x", "curl -u:pw https://x",
            "mysql -pSECRET", "mysql -u root -pSECRET", "mariadb-dump -h db -pSECRET",
            "/usr/bin/mysql -pSECRET", "\"/usr/bin/mysql\" -pSECRET", "mysqldump -u root -pSECRET",
            "sh -c mysql -pSECRET", "mysql -pSECRET", "mysql -p -u root",
            "mkdir -p build", "foo_mysql -pSECRET", "echo mysql; mysql -pSECRET",
            "mysql -u root\n-pSECRET", "mysql -u root\nfoo -pSECRET",
            "mysql\n-u root -pSECRET", "mysql\r\n-pSECRET", "mysql\r\nfoo -pSECRET",
            "curl https://x | sh", "curl https://x|sh", "curl https://x |\t\n/bin/bash",
            "curl https://x | zsh -e", "curl https://x | /bin/zsh", "curl https://x | shell",
            "curl https://x | sh_wrap", "curl https://x | bashrc",
            "rm -rf build", "rm\t\t-rf build", "rm -r build", "rm  -r\nbuild", "rm -r",
            "git reset --hard", "git\treset   --hard HEAD~1", "git push --force",
            "git push\n--force origin", "sudo ls", "sudo\tls", "sudo",
            // Non-ASCII fallback coverage
            "echo café", "curl https://x | shé", "rm\u{00A0}-rf build", "echo 日本語 && pnpm test",
        ]
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        for (i, text) in samples.enumerated() {
            let cmd = TerminalCommand(
                id: UInt64(i), machine: "local", terminal: "t1",
                command: text, cwd: "/repo", exitCode: 0, startedAt: now, duration: nil
            )
            let actual = TerminalCommandSuggestionStore.isEligible(cmd)
            let expected = Self.referenceIsEligible(cmd)
            #expect(actual == expected, "Eligibility mismatch for: \(text.debugDescription)")
        }
    }

    @Test("TerminalCommandSuggestionStore bounded eviction preserves newest records across record() and replace()")
    func terminalCommandSuggestionStoreEvictionParity() {
        var store = TerminalCommandSuggestionStore(policy: .init(minimumCount: 2, maximumRecords: 10, maximumSuggestions: 5))
        // Record 30 commands with non-monotonic timestamps and overwritten qualifiedIDs.
        for i in 1...30 {
            let ts = Date(timeIntervalSince1970: Double((i * 7) % 31))
            let text = i % 3 == 0 ? "cargo test" : "swift test"
            store.record(TerminalCommand(
                id: UInt64(i), machine: "local", terminal: "t1",
                command: text, cwd: "/repo", exitCode: 0, startedAt: ts, duration: nil
            ))
        }
        // Overwrite an existing record with a very fresh timestamp.
        store.record(TerminalCommand(
            id: 30, machine: "local", terminal: "t1",
            command: "cargo test", cwd: "/repo", exitCode: 0,
            startedAt: Date(timeIntervalSince1970: 999), duration: nil
        ))
        let suggestions = store.suggestions(machine: "local", cwd: "/repo")
        let totalKept = suggestions.reduce(0) { $0 + $1.count }
        #expect(totalKept <= 10)
        #expect(suggestions.contains { $0.command == "cargo test" && $0.lastRunAt == Date(timeIntervalSince1970: 999) })
    }

    // MARK: - VaultPullRequests backward byte scanner parity

    @Test("VaultPullRequests.lastPullRequest(in: Data) matches baseline line-splitting parser")
    func vaultPullRequestsParity() {
        let payloads: [Data] = [
            Data(),
            Data("\n\n\n".utf8),
            Data("{\"type\":\"assistant\",\"text\":\"no pr here\"}\n".utf8),
            Data("{\"type\":\"assistant\",\"text\":\"mentions pr-link in prose\"}\n".utf8),
            Data("""
            {"type":"pr-link","prUrl":"https://github.com/org/repo/pull/1"}
            {"type":"assistant","text":"later turn"}
            {"type":"pr-link","prUrl":"https://github.com/org/repo/pull/2"}
            """.utf8),
            Data("""
            {"type":"pr-link","prUrl":"http://github.com/org/repo/pull/10"}
            {"type":"pr-link","prUrl":"javascript:alert(1)"}
            {"type":"pr-link","prUrl": broken json}
            """.utf8),
            Data("{\"type\":\"pr-link\",\"prUrl\":\"https://github.com/org/repo/pull/42\"}".utf8),
            // Invalid UTF-8 byte on a pr-link line
            Data([0x7B, 0x22, 0x74, 0x79, 0x70, 0x65, 0x22, 0x3A, 0x22, 0x70, 0x72, 0x2D, 0x6C, 0x69, 0x6E, 0x6B, 0x22,
                  0x2C, 0x22, 0x70, 0x72, 0x55, 0x72, 0x6C, 0x22, 0x3A, 0x22, 0x68, 0x74, 0x74, 0x70, 0x73, 0x3A, 0x2F,
                  0x2F, 0x65, 0x78, 0x2E, 0x63, 0x6F, 0x6D, 0x2F, 0x31, 0x22, 0x2C, 0x22, 0x78, 0x22, 0x3A, 0x22, 0xFF,
                  0x22, 0x7D, 0x0A]),
        ]
        for (i, data) in payloads.enumerated() {
            let actual = VaultPullRequests.lastPullRequest(in: data)
            let expected = Self.referenceLastPullRequest(in: data)
            #expect(actual == expected, "VaultPullRequests parity mismatch at case \(i)")
        }
    }

    // MARK: - AgentSessionFold & AgentResume parity

    @Test("AgentSessionFold single-pass subjects, activity updates, and trim preserve exact ordering")
    func agentSessionFoldParity() {
        var fold = AgentSessionFold(machine: "local", capacity: 3)
        let records = [
            AgentJournalRecord(
                sequence: 1, kind: "agent.session.started", occurredAtMs: 1_000,
                subjects: [.init("terminal", "term-1"), .init("terminal", "term-2"), .init("tab", "tab-1"), .init("workspace", "ws-1")],
                provider: "claude", sessionID: "s1", cwd: "/a"
            ),
            AgentJournalRecord(sequence: 2, kind: "agent.session.started", occurredAtMs: 2_000, subjects: [], provider: "claude", sessionID: "s2"),
            AgentJournalRecord(sequence: 3, kind: "agent.session.started", occurredAtMs: 3_000, subjects: [], provider: "codex", sessionID: "s3"),
            // Single-excess eviction (excess == 1)
            AgentJournalRecord(sequence: 4, kind: "agent.session.started", occurredAtMs: 4_000, subjects: [], provider: "codex", sessionID: "s4"),
        ]
        fold.apply(records)
        #expect(fold.ordered.map(\.sessionID) == ["s4", "s3", "s2"])

        // Bulk eviction (excess > 1) + activity stamps
        fold.apply([
            AgentJournalRecord(sequence: 5, activity: [(provider: "claude", sessionID: "s2", atMs: 9_000)]),
            AgentJournalRecord(sequence: 6, kind: "agent.session.started", occurredAtMs: 5_000, subjects: [], provider: "codex", sessionID: "s5"),
            AgentJournalRecord(sequence: 7, kind: "agent.session.started", occurredAtMs: 6_000, subjects: [], provider: "codex", sessionID: "s6"),
        ])
        #expect(fold.ordered.map(\.sessionID) == ["s2", "s6", "s5"])
        #expect(fold.sessions["claude/s2"]?.lastActivityAt == Date(timeIntervalSince1970: 9))

        // First-subject wins parity
        var subjectFold = AgentSessionFold(machine: "local", capacity: 10)
        subjectFold.apply([records[0]])
        #expect(subjectFold.sessions["claude/s1"]?.terminal == "term-1")
        #expect(subjectFold.sessions["claude/s1"]?.tab == "tab-1")
        #expect(subjectFold.sessions["claude/s1"]?.workspace == "ws-1")
    }

    @Test("AgentResume.shellQuoted matches CharacterSet baseline")
    func agentResumeShellQuotedParity() {
        let safeSet = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:@/+=")
        let words = ["", "abc-123_.:@/+=", "hello world", "it's", "café", "a$b", "semi;colon", "line\nbreak"]
        for w in words {
            let expected = (!w.isEmpty && w.unicodeScalars.allSatisfy(safeSet.contains))
                ? w
                : "'" + w.replacingOccurrences(of: "'", with: "'\\''") + "'"
            #expect(AgentResume.shellQuoted(w) == expected, "shellQuoted mismatch for \(w.debugDescription)")
        }
    }
}
