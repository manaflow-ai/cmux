@testable import CmuxNextRemote
import CryptoKit
import Foundation
import Testing

/// Exhaustive BEFORE-vs-AFTER parity tests covering all Wave 28C `CmuxNextRemote` hot-path optimizations.
@Suite
struct RemoteRuntimeHotPathParityTests {
    private struct DeterministicRNG {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        mutating func next() -> UInt64 {
            state ^= state >> 12; state ^= state << 25; state ^= state >> 27
            return state &* 0x2545_F491_4F6C_DD1D
        }
        mutating func int(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
    }

    private func refParseDestination(_ text: String) -> Result<(String?, String, Int?), SSHDestinationError> {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty else { return .failure(.empty) }
        guard !rest.hasPrefix("-") else { return .failure(.optionLike) }
        if rest.lowercased().hasPrefix("ssh://") {
            rest = String(rest.dropFirst(6))
            if let slash = rest.firstIndex(of: "/") {
                guard rest[slash...] == "/" else { return .failure(.path) }
                rest = String(rest[..<slash])
            }
        }
        var user: String?
        if let at = rest.lastIndex(of: "@") {
            let name = String(rest[..<at])
            if name.contains(":") { return .failure(.password) }
            let ok = !name.isEmpty && name.count <= 64 && !name.hasPrefix("-")
                && name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_.+-".unicodeScalars.contains($0)) }
            guard ok else { return .failure(.invalidUser) }
            user = name; rest = String(rest[rest.index(after: at)...])
        }
        var host = rest, port: Int?
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return .failure(.invalidHost) }
            host = String(rest[rest.index(after: rest.startIndex)..<close])
            let tail = rest[rest.index(after: close)...]
            if !tail.isEmpty {
                guard tail.hasPrefix(":") else { return .failure(.invalidHost) }
                guard let v = Int(String(tail.dropFirst())), (1...65535).contains(v) else { return .failure(.invalidPort) }
                port = v
            }
            guard host.contains(":"), host.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) else { return .failure(.invalidHost) }
        } else {
            if let colon = rest.lastIndex(of: ":") {
                host = String(rest[..<colon])
                guard let v = Int(String(rest[rest.index(after: colon)...])), (1...65535).contains(v) else { return .failure(.invalidPort) }
                port = v
            }
            let ok = !host.isEmpty && host.count <= 253 && !host.hasPrefix("-")
                && host.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
            guard ok else { return .failure(.invalidHost) }
        }
        return .success((user, host, port))
    }

    private func refDNSLabel(_ name: String) -> String? {
        var out = ""
        for scalar in name.lowercased().unicodeScalars where scalar.isASCII {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "-" { out.unicodeScalars.append(scalar) }
            else if scalar == " " || scalar == "_" { if !out.hasSuffix("-") { out.append("-") } }
        }
        let label = out.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return label.isEmpty ? nil : label
    }

    private func refFailureCause(_ raw: String) -> RemoteFailureCause {
        if raw.contains("in use by another cmux daemon") || raw.contains("already owned by another daemon") { return .sessionInUse }
        let head = raw.components(separatedBy: " (")[0].components(separatedBy: "; ")[0]
        let cause = (head.components(separatedBy: ": ").last ?? "").trimmingCharacters(in: CharacterSet(charactersIn: " .;:\n"))
        return cause.isEmpty || cause.allSatisfy(\.isNumber) || cause.contains("/") || cause.count > 120 ? .unknown : .cause(cause)
    }

    private func refClassify(status: Int32, stderr: String) -> SSHFailure? {
        guard status != 0 else { return nil }
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        func line(_ needles: [String]) -> String? { lines.first { l in needles.contains { l.localizedCaseInsensitiveContains($0) } } }
        if line(SSHFailure.hostKeyNeedles) != nil {
            return .hostKeyUntrusted(line(["Host key verification failed", "IDENTIFICATION HAS CHANGED"]) ?? lines.last ?? "")
        }
        if let denied = line(SSHFailure.authNeedles) { return .authFailed(denied) }
        if let network = line(SSHFailure.networkNeedles) { return .unreachable(network) }
        return .remoteFailed(lines.last ?? "ssh exited \(status)")
    }

    private func refClassifyRemoteCommand(stderr: String, reason: String) -> SSHFailure {
        let lines = stderr.split(whereSeparator: \.isNewline).map(String.init)
        let named = lines.indices.filter { lines[$0].hasSuffix("; redialing") }
        let last = lines[(named.dropLast().last.map { $0 + 1 } ?? 0)...]
        let said = last.filter { l in !l.hasPrefix("remote connect: ") && !SSHFailure.sshOwnPrefixes.contains { l.hasPrefix($0) } }
        let namesInUse: (String) -> Bool = { l in SSHFailure.sessionInUseNeedles.contains { l.localizedCaseInsensitiveContains($0) } }
        let current = said.lastIndex(where: namesInUse).map { $0 == said.indices.last ? said[$0...] : said[($0 + 1)...] } ?? said[...]
        var seen = Set<String>()
        let uniq = current.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !uniq.isEmpty else { return .remoteFailed(reason) }
        if let inUse = uniq.first(where: namesInUse) {
            return .sessionInUse(inUse.hasPrefix("cmux-tui: ") ? String(inUse.dropFirst(10)) : inUse)
        }
        return .remoteFailed(uniq.suffix(SSHFailure.linkCauseLines).joined(separator: "\n"))
    }

    @Test func sshDestinationSessionAndPathParity() throws {
        var rng = DeterministicRNG()
        var inputs = [
            "", "   \t\n ", "-oProxyCommand=x", "box", "  alice@box.example.com:2222 \r\n",
            "SSH://user@dev-1.local/", "ssh://user@dev-1.local/path", "ssh://user@dev-1.local/\u{0301}",
            "user:pw@box", "-bad@box", "good@-bad", "[fe80::1]:22", "[::1]", "[::1]:+22", "[::1]:022",
            "[::1]:0", "[::1]:65536", "[::1]:99999999999999", "[::1]bad", "[nope]", "[2001:db8::1.2.3.4]:443",
            "a@b@c:22", "..foo.bar", "192.168.1.10", "example.com", "single", "\u{00A0}alice@box\u{3000}",
            "[\u{FF11}::1]:22", "alice@BOX.EXAMPLE.COM:22",
        ]
        let users = ["", "alice@", "u_1.2+3-4@", "-bad@", "a:b@", "u\u{00E9}@"]
        let hosts = ["box", "dev-01.internal.net", "10.0.0.1", "[fe80::1]", "[2001:db8::abcd]", "-bad", "..a.b", "h/x"]
        let ports = ["", ":22", ":+80", ":00443", ":0", ":65536", ":abc", ":"]
        let prefixes = ["", "ssh://", "SSH://", "  ", "\t\n"]
        let suffixes = ["", "/", "/foo", "  \n", "\u{00A0}"]
        for _ in 0..<350 {
            inputs.append(prefixes[rng.int(prefixes.count)] + users[rng.int(users.count)] + hosts[rng.int(hosts.count)]
                + ports[rng.int(ports.count)] + suffixes[rng.int(suffixes.count)])
        }
        var validDests: [SSHDestination] = []
        for raw in inputs {
            let expected = refParseDestination(raw)
            let actual: Result<(String?, String, Int?), SSHDestinationError>
            do {
                let d = try SSHDestination(parsing: raw)
                actual = .success((d.user, d.host, d.port))
                validDests.append(d)
                let refDisp = (d.host.contains(":") || d.host.allSatisfy({ $0.isNumber || $0 == "." }))
                    ? d.host : (d.host.split(separator: ".").first.map(String.init) ?? d.host)
                #expect(d.displayName == refDisp)
            } catch { actual = .failure(error) }
            switch (expected, actual) {
            case (.success(let e), .success(let a)): #expect(e.0 == a.0 && e.1 == a.1 && e.2 == a.2)
            case (.failure(let e), .failure(let a)): #expect(e == a)
            default: Issue.record("Mismatch for \(raw.debugDescription)")
            }
        }
        for i in 0..<min(validDests.count, 80) {
            let a = validDests[i], b = validDests[(i * 7 + 3) % validDests.count]
            #expect(a.namesSameMachine(as: b) == (a.host.caseInsensitiveCompare(b.host) == .orderedSame && a.user == b.user && a.port == b.port))
            if let host = try? SSHHost(destination: a, session: "main", remoteStateDir: i % 2 == 0 ? "/tmp/s" : nil,
                                       remoteMuxSocket: i % 3 == 0 ? "/tmp/m.sock" : nil, name: "  My Box \nsecond ") {
                let key = ([a.route, host.session, host.remoteStateDir ?? ""] + (host.remoteMuxSocket.map { [$0] } ?? [])).joined(separator: "\n")
                let expectedID = "ssh-" + SHA256.hash(data: Data(key.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
                #expect(host.machineID == expectedID && host.name == "My Box")
            }
        }
        for s: String? in [nil, "", "   ", "\n\t", "main", " dev_1.2-3 ", "-bad", ".bad", "a/b", String(repeating: "a", count: 65), "\u{00A0}ok\u{00A0}"] {
            let trimmed = (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let refOK = trimmed.isEmpty || (trimmed.count <= 64 && !trimmed.hasPrefix("-") && !trimmed.hasPrefix(".")
                && trimmed.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) })
            let got = try? RemoteSessionName.validate(s)
            #expect((got != nil) == refOK)
            if refOK { #expect(got == (trimmed.isEmpty ? "main" : trimmed)) }
        }
        for p in ["", "~", "~/", "~/bin/cmux", "~/a'b'c", "/usr/local/bin/tool", "-bad", "/tmp/a b", "plain'quote'", "'", "'''", "a\u{00E9}'b"] {
            let refSafe = !p.isEmpty && p.count <= 512 && !p.hasPrefix("-")
                && p.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "/._~+-".unicodeScalars.contains($0)) }
            #expect(RemotePath.isSafe(p) == refSafe)
            let refQuote = "'" + p.replacingOccurrences(of: "'", with: "'\\''") + "'"
            #expect(RemotePath.quote(p) == refQuote)
            let refWord = p == "~" ? "\"$HOME\"" : (p.hasPrefix("~/") ? "\"$HOME\"/" + ("'" + String(p.dropFirst(2)).replacingOccurrences(of: "'", with: "'\\''") + "'") : refQuote)
            #expect(RemotePath.shellWord(p) == refWord)
        }
    }

    @Test func serverReachAndSecretsParity() throws {
        var rng = DeterministicRNG(state: 42)
        for n in ["", "   ", "---...", "Alice's Mac mini", "My_Server__01", "a. b", " .a", "İstanbul", "Kelvin Box",
                  "host---name...test", String(repeating: "Ab_1 ", count: 40), "🚀 Rocket Server!"] {
            #expect(ServerReach.dnsLabel(n) == refDNSLabel(n))
        }
        let alphabet = Array("AaZz09 _-.!/\u{00E9}\u{0130}\u{212A}")
        for _ in 0..<250 {
            let s = String((0..<rng.int(40)).map { _ in alphabet[rng.int(alphabet.count)] })
            #expect(ServerReach.dnsLabel(s) == refDNSLabel(s))
        }
        for p in ["/", "/tmp/a.sock", "/tmp/my socket+1~2_3-4", "/..", "/a/..", "/a//..", "/a/...", "/a/b..",
                  "relative/path", "/" + String(repeating: "a", count: 1024), "/tmp/bad$sock", "/tmp/\u{00E9}"] {
            let ref = p.hasPrefix("/") && p.count <= 1024 && !p.split(separator: "/").contains("..")
                && p.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "/._~+- ".unicodeScalars.contains($0)) }
            #expect(ServerReach.isLocalSocket(p) == ref)
        }
        for id in ["host_12345678", "host_1234567", "host_12345678!", "host_" + String(repeating: "a", count: 64), "host_" + String(repeating: "a", count: 65), "wrong_12345678"] {
            let ref = id.hasPrefix("host_") && (8...64).contains(id.dropFirst(5).count) && id.dropFirst(5).unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
            #expect(ServerReach.isID(id, prefix: "host_") == ref)
        }
        for u in ["ssh://alice@box:9000", "SSH://[fe80::1]:9000", "  ssh://box:9000", "https://box", "ssh://-bad:22", "ssh://box/path"] {
            let ref: SSHDestination? = {
                guard u.lowercased().hasPrefix("ssh://"), let parsed = try? SSHDestination(parsing: u) else { return nil }
                let h = parsed.host.contains(":") ? "[\(parsed.host)]" : parsed.host
                return try? SSHDestination(parsing: parsed.user.map { "\($0)@\(h)" } ?? h)
            }()
            #expect(SSHMachineSecrets.destination(peerURL: u) == ref)
        }
        for argv in [[], ["sh"], ["sh", "$HOME/a/b", "t_1.2-3"], ["sh", "bad space"], ["sh", ""], ["a", "b;c"]] {
            let plain = argv.allSatisfy { w in !w.isEmpty && w.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "$/._-".unicodeScalars.contains($0)) } }
            let ref = (plain && !argv.isEmpty) ? ([argv[0]] + argv.dropFirst().map { "\"\($0)\"" }).joined(separator: " ") : nil
            #expect(SSHMachineSecrets.remoteCommand(argv) == ref)
        }
        for t in ["", "\n\n", "one line", "  line1 \n  line2  \n", "foo\n   \n", "a\r\n  b\t \r\n", "café\n\u{00A0}fin\u{00A0}\n"] {
            #expect(SSHMachineSecrets.lastLine(t) == (t.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? "ssh failed"))
        }
    }

    @Test func sshFailureCauseProbeAndRefusalParity() throws {
        var rng = DeterministicRNG(state: 1337)
        for s in ["", "   ", "12345", "a/b/c", "plain error", "prefix: detail (extra); hint", "a: b: actual reason; see log",
                  "err: in use by another cmux daemon (pid 4)", "already owned by another daemon", "x: " + String(repeating: "a", count: 121),
                  "x: " + String(repeating: "a", count: 120) + " ...;: \n", "err: café (hint)"] {
            #expect(RemoteFailureCause(s) == refFailureCause(s))
        }
        let causeParts = ["prefix: ", "sub: ", "connection refused", "1234", "/var/lock", " (extra)", "; hint", " ... ", "\n", "café"]
        for _ in 0..<250 {
            let raw = (0..<(1 + rng.int(5))).map { _ in causeParts[rng.int(causeParts.count)] }.joined()
            #expect(RemoteFailureCause(raw) == refFailureCause(raw))
        }
        let failureLines = [
            "debug1: connecting", "IDENTIFICATION HAS CHANGED", "Host key for box has changed", "Host key verification failed.",
            "Permission denied (publickey).", "Connection refused", "ssh: connect to host box port 22: Operation timed out",
            "remote connect: dial 1; redialing", "cmux-tui: this session is in use by another cmux daemon",
            "cmux-tui: failed to bind socket", "   ", "\tduplicate line  ", "kex_exchange_identification: banner closed", "café non-ascii line",
        ]
        for _ in 0..<300 {
            let stderr = (0..<rng.int(14)).map { _ in failureLines[rng.int(failureLines.count)] }.joined(separator: rng.int(4) == 0 ? "\r\n" : "\n")
            let status: Int32 = rng.int(5) == 0 ? 0 : 255
            #expect(SSHFailure.classify(status: status, stderr: stderr) == refClassify(status: status, stderr: stderr))
            #expect(SSHFailure.classifyRemoteCommand(stderr: stderr, reason: "fallback") == refClassifyRemoteCommand(stderr: stderr, reason: "fallback"))
            let refLink: SSHFailure? = {
                guard let f = refClassify(status: 255, stderr: stderr) else { return nil }
                guard case .remoteFailed = f else { return f }
                var seen = Set<String>()
                let ls = stderr.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted }
                guard !ls.isEmpty else { return f }
                if let inUse = ls.first(where: { l in SSHFailure.sessionInUseNeedles.contains { l.localizedCaseInsensitiveContains($0) } }) {
                    return .sessionInUse(inUse.hasPrefix("cmux-tui: ") ? String(inUse.dropFirst(10)) : inUse)
                }
                return .remoteFailed(ls.suffix(SSHFailure.linkCauseLines).joined(separator: "\n"))
            }()
            #expect(SSHFailure.classifyLink(stderr: stderr) == refLink)
        }
        for r in ["the ssh link ended (ssh exit 0)", "the ssh link ended (ssh exit 1)", "the ssh link ended (ssh exit 2)",
                  "the ssh link ended (ssh exit 126)", "the ssh link ended (ssh exit 127)", "the ssh link ended (ssh exit 255)",
                  "the ssh link ended (ssh exit 999999999999)", "the ssh link ended (ssh exit 1) then the ssh link ended (ssh exit 255)",
                  "unrelated", "the ssh link ended (ssh exit \u{0661})"] {
            let ref: Bool = {
                guard let m = r.range(of: "the ssh link ended (ssh exit ", options: .backwards),
                      let st = Int32(r[m.upperBound...].prefix { $0.isNumber }) else { return false }
                return ![0, 126, 127, 255].contains(st)
            }()
            #expect(SSHFailure.remoteCommandFailed(r) == ref)
        }
        for uname in ["Linux x86_64", "Linux amd64", "Darwin arm64", "Darwin aarch64", "  Linux\tarm64\n", "FreeBSD x86_64", "Linux", "Linux\u{00A0}arm64"] {
            let words = uname.split(whereSeparator: \.isWhitespace).map(String.init)
            let os: RemotePlatform.OS? = words.first == "Linux" ? .linux : (words.first == "Darwin" ? .macOS : nil)
            let arch: RemotePlatform.Arch? = words.count >= 2 ? ((words[1] == "x86_64" || words[1] == "amd64") ? .x86_64 : ((words[1] == "aarch64" || words[1] == "arm64") ? .arm64 : nil)) : nil
            #expect(RemotePlatform(uname: uname) == os.flatMap { o in arch.map { RemotePlatform(os: o, arch: $0) } })
        }
        for s in ["", "[remote-protocol-older]", "[remote-build-mismatch] [remote-wrong-app]", "err [remote-protocol-newer] [remote-protocol-older]",
                  "[remote-distribution-mismatch]", "[remote-wrong-app]\u{0301}", "prefix [remote-unknown] [remote-build-mismatch] tail"] {
            #expect(RemoteRefusal.parse(s) == RemoteRefusal.allCases.first { s.contains("[\($0.rawValue)]") })
        }
        let banner = String(repeating: "Welcome to host\n", count: 25)
        for stdout in [
            "\(banner)cmux-probe-uname: Linux x86_64\ncmux-probe-missing\ncmux-probe-end\n",
            "\(banner)cmux-probe-uname: Darwin arm64\ncmux-probe-failed 127\ncmux-probe-end\n",
            "cmux-probe-uname: Linux aarch64\n{\"app\":\"cmux-tui\",\"version\":\"1.0\",\"remote_protocol\":2,\"os\":\"linux\",\"arch\":\"aarch64\"}\ncmux-probe-end\n",
            "cmux-probe-uname: Linux x86_64\n{bad json\ncmux-probe-end\n",
            "cmux-probe-uname: Linux x86_64\ncmux-probe-end\n", "no markers at all",
        ] {
            let lines = stdout.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            let ref: SSHProbeReport? = {
                guard let s = lines.lastIndex(where: { $0.hasPrefix(SSHProbeReport.unameMarker) }),
                      let e = lines[s...].firstIndex(of: SSHProbeReport.endMarker) else { return nil }
                let body = lines[(s + 1)..<e].filter { !$0.isEmpty }
                let bin: SSHProbeReport.Binary
                if body.contains(SSHProbeReport.missingMarker) { bin = .missing }
                else if let f = body.first(where: { $0.hasPrefix(SSHProbeReport.failedMarker) }) {
                    bin = .unrunnable("exit " + f.dropFirst(SSHProbeReport.failedMarker.count).trimmingCharacters(in: .whitespaces))
                } else if let j = body.first(where: { $0.hasPrefix("{") }), let p = try? RemoteProbe.decode(j) { bin = .installed(p) }
                else { bin = .unrunnable(body.first ?? "no output") }
                return SSHProbeReport(platform: RemotePlatform(uname: String(lines[s].dropFirst(SSHProbeReport.unameMarker.count))), binary: bin)
            }()
            #expect(SSHProbeReport.parse(stdout: stdout) == ref)
        }
    }

    @Test func relayPolicyWireJSONAndLineBufferParity() throws {
        var rng = DeterministicRNG(state: 9999)
        let words = ["workspace", "tab", "pane", "surface", "terminal", "browser", "window", "screen", "column", "remotelayer",
                     "create", "new", "split", "open", "duplicate", "fork", "reopen", "move", "list", "get", "read", "status",
                     "send", "text", "key", "keys", "input", "paste", "spawn", "respawn", "eval", "exec", "run", "script",
                     "command", "url", "link", "navigate", "resume", "launch", "debug", "foo", "bar"]
        for _ in 0..<300 {
            let m = (0..<(1 + rng.int(4))).map { _ in words[rng.int(words.count)] }.joined(separator: rng.int(2) == 0 ? "." : "_")
            let refWords = Set(m.lowercased().split { !$0.isLetter }.map(String.init))
            let refBlocked = !refWords.isDisjoint(with: RemoteRelayPolicy.neverAllowedWords)
                || (!refWords.isDisjoint(with: RemoteRelayPolicy.spawningNouns) && !refWords.isDisjoint(with: RemoteRelayPolicy.spawningVerbs))
            #expect(RemoteRelayPolicy.isNeverAllowed(m) == refBlocked)
        }
        let policy = RemoteRelayPolicy(allowed: ["workspace.list", "surface.read", "tab.select"])
        let owned = RemoteRelayPolicy.Ownership(workspaces: ["w1", "w2"], surfaces: ["s1", "42.0"], tabs: ["t1"])
        let paramSets: [[String: RelayValue]] = [
            ["workspace_id": .string("w1"), "surface_ids": .array([.string("s1"), .number(42)])],
            ["z_command": .string("ok"), "tmux_start_command": .string("a"), "command": .string("b")],
            ["z_workspace_id": .string("bad"), "a_tab_id": .string("bad-tab"), "m_surface_id": .string("bad-s")],
            ["source_terminal_ids": .array([.string("s1"), .string("nope")]), "pane_id": .string("t1")],
            ["WORK_WORKSPACE_ID": .string("w9"), "other": .bool(true)],
        ]
        for params in paramSets {
            let expected: RemoteRelayPolicy.Decision = {
                for k in params.keys.sorted() where RemoteRelayPolicy.commandParams.contains(k) { return .deny(.commandParam(k)) }
                for (k, v) in params.sorted(by: { $0.key < $1.key }) {
                    let l = k.lowercased()
                    let b = l.hasSuffix("_ids") ? String(l.dropLast(4)) : l.hasSuffix("_id") ? String(l.dropLast(3)) : nil
                    guard let b else { continue }
                    let owners: Set<String>? = (b == "workspace" || b.hasSuffix("_workspace")) ? owned.workspaces
                        : (b == "surface" || b.hasSuffix("_surface") || b == "terminal" || b.hasSuffix("_terminal")) ? owned.surfaces
                        : (b == "tab" || b.hasSuffix("_tab") || b == "pane" || b.hasSuffix("_pane")) ? owned.tabs : nil
                    if let owners { for id in RemoteRelayPolicy.strings(v) where !owners.contains(id) { return .deny(.unownedTarget(k, id)) } }
                }
                return .allow
            }()
            #expect(policy.decide(method: "workspace.list", params: params, owned: owned) == expected)
        }
        for u: String? in [nil, "", "  ", "https://example.com/a", "HTTP://Example.com:8080", "http://", "https:",
                           "about:blank", "  ABOUT:BLANK \n", "about:srcdoc", "file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi"] {
            let ref: URL? = {
                guard let t = u?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
                      let url = URL(string: t), let scheme = url.scheme?.lowercased() else { return nil }
                switch scheme {
                case "http", "https": return url.host?.isEmpty == false ? url : nil
                case "about": return t.lowercased() == "about:blank" ? url : nil
                default: return nil
                }
            }()
            #expect(RemoteRelayPolicy.remoteBrowserURL(u) == ref)
        }
        let wireStrings: [String?] = [nil, "", "127.0.0.1", "/Users/a/b", "quote\"slash\\ctrl\u{0001}\u{0008}\u{000C}\n\r\t/café"]
        for h in wireStrings {
            for r in wireStrings {
                var obj: [String: Any] = ["method": "port-forward", "port": 8080]
                if let h, !h.isEmpty { obj["host"] = h }
                if let r, !r.isEmpty { obj["workspace_root"] = r }
                let ref = String(decoding: (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
                #expect(SSHLinkPortWire.forwardLine(port: 8080, host: h, workspaceRoot: r) == ref)
            }
            var obj: [String: Any] = ["method": "port-close", "port": 3000]
            if let h, !h.isEmpty { obj["host"] = h }
            let ref = String(decoding: (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
            #expect(SSHLinkPortWire.closeLine(port: 3000, host: h) == ref)
        }
        for j in [#"{"ok":true,"result":{"state":"connected","reason":null}}"#,
                  #"{"ok":true,"result":{"reason":"err \"quoted\" \\ / \n","state":"reconnecting"}}"#,
                  #"{"ok":false,"error":"not running"}"#, #"{"ok":1,"result":{"state":"connected"}}"#,
                  #"{"ok":true,"result":{"state":"connected","reason":"café \u0041"}}"#,
                  #"{"ok":true,"result":{"state":"connected"}} trailing"#,
                  #"not json"#, #"{"ok":true,"result":{"state":"connected","reason":123}}"#] {
            let d = Data(j.utf8)
            let ref: SSHLinkState? = {
                guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], o["ok"] as? Bool == true,
                      let r = o["result"] as? [String: Any], let st = r["state"] as? String else { return nil }
                return SSHLinkState(state: st, reason: r["reason"] as? String)
            }()
            #expect(SSHLinkState.decode(d) == ref)
        }
        for keep in [0, 4, 16] {
            var buf = LineBuffer(keep: keep), refPending = Data(), refKept: [String] = []
            for _ in 0..<40 {
                let chunk = Data((0..<(1 + rng.int(12))).map { i in "  line-\(i)-\(rng.int(100))  " }.joined(separator: rng.int(3) == 0 ? "" : "\n").utf8)
                let gotLines = buf.append(chunk)
                refPending.append(chunk)
                var refLines: [String] = []
                while let nl = refPending.firstIndex(of: 0x0A) {
                    refLines.append(String(decoding: refPending[refPending.startIndex..<nl], as: UTF8.self))
                    refPending.removeSubrange(refPending.startIndex...nl)
                }
                if keep > 0 { refKept = Array((refKept + refLines.map { $0.trimmingCharacters(in: .whitespaces) }).filter { !$0.isEmpty }.suffix(keep)) }
                #expect(gotLines == refLines && buf.kept == refKept)
            }
            #expect(buf.flush() == (refPending.isEmpty ? [] : [String(decoding: refPending, as: UTF8.self)]))
        }
    }
}
