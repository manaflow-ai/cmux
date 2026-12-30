import Foundation
import Testing
@testable import CmuxNextTerminal

@Suite("Wave 36A Terminal pure Swift runtime parity")
struct Wave36ATerminalRuntimeParityTests {
    private static func refParseDECSCUSR(_ bytes: Data) -> UInt8? {
        guard bytes.count >= 4 else { return nil }
        return bytes.withUnsafeBytes { raw -> UInt8? in
            let buf = raw.bindMemory(to: UInt8.self)
            var found: UInt8?
            var i = 0
            while i + 3 < buf.count {
                if buf[i] == 0x1B, buf[i + 1] == 0x5B {
                    if buf[i + 2] == 0x20, buf[i + 3] == 0x71 {
                        found = 0
                        i += 4
                        continue
                    }
                    if i + 4 < buf.count, buf[i + 2] >= 0x30, buf[i + 2] <= 0x36,
                       buf[i + 3] == 0x20, buf[i + 4] == 0x71 {
                        found = buf[i + 2] - 0x30
                        i += 5
                        continue
                    }
                }
                i += 1
            }
            return found
        }
    }

    private static func refShellEscaped(_ path: String) -> String {
        let special: Set<Character> = [" ", "\\", "\t", "\n", "\r", "'", "\"", "`", "!", "$", "&", "*", "(", ")", "[", "]", "{", "}", "<", ">", "|", ";", "?", "#", "~", "="]
        var result = ""
        for character in path {
            if special.contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    private static func refUnbindTriggers(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("keybind"), let equals = line.firstIndex(of: "=") else { return nil }
            guard line[line.startIndex..<equals].trimmingCharacters(in: .whitespaces) == "keybind" else { return nil }
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
            guard let last = value.range(of: "=", options: .backwards) else { return nil }
            guard value[last.upperBound...].trimmingCharacters(in: .whitespaces) == "unbind" else { return nil }
            let trigger = value[..<last.lowerBound].trimmingCharacters(in: .whitespaces)
            guard !trigger.isEmpty, !trigger.contains(">"), !trigger.contains("catch_all") else { return nil }
            return trigger
        }
    }

    private static func refFontFamilies(_ text: String, after: [String] = []) -> [String] {
        var result = after
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            guard line[..<equals].trimmingCharacters(in: .whitespaces) == "font-family" else { continue }
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                let inner = String(value.dropFirst().dropLast())
                var decoded = ""
                var esc = false
                for ch in inner {
                    if esc {
                        if ch == "\"" || ch == "\\" { decoded.append(ch) } else { decoded.append("\\"); decoded.append(ch) }
                        esc = false
                    } else if ch == "\\" { esc = true } else { decoded.append(ch) }
                }
                if esc { decoded.append("\\") }
                value = decoded
            }
            if value.isEmpty { result = [] } else { result.append(value) }
        }
        return result
    }

    private static func refWorkingDirectory(_ text: String, after: GhosttyConfigWorkingDirectory? = nil) -> GhosttyConfigWorkingDirectory? {
        var result = after
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            guard line[..<equals].trimmingCharacters(in: .whitespaces) == "working-directory" else { continue }
            var input = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if input.count >= 2, input.hasPrefix("\""), input.hasSuffix("\"") { input = String(input.dropFirst().dropLast()) }
            switch input {
            case "": result = nil
            case "home": result = .home
            case "inherit": result = .inherit
            default: result = .path(input)
            }
        }
        return result
    }

    private static func refCommentingOut(_ keys: Set<String>, in text: String) -> String {
        var lines: [String] = []
        for raw in text.components(separatedBy: "\n") {
            let ending = raw.hasSuffix("\r") ? "\r" : ""
            let line = raw.trimmingCharacters(in: GhosttyColorOverride.lineTrimSet)
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "="),
                  keys.contains(line[..<equals].trimmingCharacters(in: .whitespaces)) else {
                lines.append(raw)
                continue
            }
            lines.append(GhosttyColorOverride.turnedOffMarker + ending)
            lines.append("# " + line + ending)
        }
        return lines.joined(separator: "\n")
    }

    @Test("TerminalWrappedLink isLinkCharacter and wrapped link finding parity")
    func wrappedLinkParity() {
        for code in 0..<128 {
            if let scalar = UnicodeScalar(code) {
                let ch = Character(scalar)
                let expected = (ch.isLetter || ch.isNumber) || "-._~:/?#[]@!$&'()*+,;=%".utf8.contains(UInt8(code))
                #expect(TerminalWrappedLink.isLinkCharacter(ch) == expected, "ascii \(code)")
            }
        }
        #expect(!TerminalWrappedLink.isLinkCharacter("é"))
        #expect(!TerminalWrappedLink.isLinkCharacter("🚀"))

        let rows = [
            "plain text without any links here",
            "visit https://example.com/some/very/long/path/that/wraps",
            "onto-the-next-row/page?a=1&b=(2)) and prose",
            "│ /Users/alice/Projects/cmux/Sources/CmuxNextTerminal/ │",
            "│ TerminalWrappedLink.swift:42                       │",
            "commit 6b3e2bb in repo",
        ]
        let web = TerminalWrappedLink.find(rows: rows, firstRow: 10, columns: 56, column: 20, row: 11)
        #expect(web?.kind == .web)
        #expect(web?.text == "https://example.com/some/very/long/path/that/wrapsonto-the-next-row/page?a=1&b=(2)")
        #expect(web?.segments.count == 2)

        let noHit = TerminalWrappedLink.find(rows: rows, firstRow: 10, columns: 56, column: 2, row: 10)
        #expect(noHit == nil)

        let commit = TerminalWrappedLink.find(rows: rows, firstRow: 10, columns: 56, column: 10, row: 15)
        #expect(commit?.kind == .commit)
        #expect(commit?.text == "6b3e2bb")
    }

    @Test("TerminalEchoPrediction.parseDECSCUSR parity across edge buffers")
    func decscusrParity() {
        let cases: [Data] = [
            Data(),
            Data([0x1B, 0x5B, 0x20]),
            Data([0x1B, 0x5B, 0x20, 0x71]),
            Data([0x1B, 0x5B, 0x30, 0x20, 0x71]),
            Data([0x1B, 0x5B, 0x36, 0x20, 0x71]),
            Data([0x1B, 0x5B, 0x37, 0x20, 0x71]),
            Data("hello world no escape sequences at all".utf8),
            Data("a\u{1B}[2 qmid\u{1B}[5 qend\u{1B}[9 q".utf8),
            Data("prefix\u{1B}[31mred\u{1B}[ qtail\u{1B}[".utf8),
            Data(repeating: 0x1B, count: 64) + Data([0x5B, 0x34, 0x20, 0x71]),
            Data(repeating: 0x41, count: 16_384) + Data([0x1B, 0x5B, 0x32, 0x20, 0x71]) + Data(repeating: 0x42, count: 4096),
        ]
        for buf in cases {
            #expect(TerminalEchoPrediction.parseDECSCUSR(buf) == Self.refParseDECSCUSR(buf))
        }
    }

    @Test("TerminalPasteboard shellEscaped and normalizedLineEndings parity")
    func pasteboardParity() {
        let paths = [
            "", "/Users/alice/Projects/cmux/README.md", "/tmp/my file (1) [copy] $HOME.txt",
            "a'b\"c`d\\e!f&g*h<i|j;k?l#m~n=o\tp\nq\rr",
            "line1\r\nline2\rline3\n", "/Users/café/日本語 file.png", " \u{0301}combining",
        ]
        for p in paths {
            #expect(TerminalPasteboard.shellEscaped(p) == Self.refShellEscaped(p), "shellEscaped mismatch for \(p.debugDescription)")
            let expectedNorm = p.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            #expect(TerminalPasteboard.normalizedLineEndings(p) == expectedNorm, "normalizedLineEndings mismatch for \(p.debugDescription)")
        }
    }

    @Test("Ghostty config text parsers parity across varied configs")
    func ghosttyConfigParsersParity() {
        let configs = [
            "",
            "# comment\nfont-size = 13\nbackground = #1e1e2e\n",
            """
            # User Ghostty config
            keybind = cmd+k=unbind
            keybind = "super+shift+w=unbind"
            keybind = ctrl+a>b=unbind
            keybind = catch_all=unbind
            keybind = cmd+t=new_tab
            keybind = global:all:cmd+==toggle_quick_terminal
            font-family = JetBrains Mono
            font-family = "Fira \\"Code\\" \\\\Mono\\x"
            font-family =
            font-family = Berkeley Mono
            working-directory = ~/Projects
            working-directory = "home"
            working-directory = inherit
            working-directory =
            working-directory = /tmp/work
            background = #000000
            \tforeground = #ffffff\r
            palette = 0=#111111
            """,
            "keybind = cmd+1=unbind\r\nfont-family = \"Café\"\r\nworking-directory = /Users/café\r\n",
            "\u{00A0}keybind = cmd+2=unbind\u{2028}font-family = Mono",
        ]
        let colorKeys: Set<String> = ["background", "foreground", "palette"]
        for cfg in configs {
            #expect(GhosttyKeyClaims.unbindTriggers(in: cfg) == Self.refUnbindTriggers(cfg))
            #expect(GhosttyConfigFontFamily.fontFamilies(configText: cfg) == Self.refFontFamilies(cfg))
            #expect(GhosttyConfigWorkingDirectory.value(configText: cfg) == Self.refWorkingDirectory(cfg))
            #expect(GhosttyColorOverride.commentingOut(colorKeys, in: cfg) == Self.refCommentingOut(colorKeys, in: cfg))
        }

        let diagCfg = "# comment\nkeybind = cmd+t=new_tab\nkeybind = global:performable:ctrl+==reload_config\nkeybind = all:cmd+shift+p=toggle_command_palette\n"
        let actions = GhosttyRuntime.unsupportedKeybindActions(in: diagCfg)
        for (line, entry) in actions {
            #expect(line >= 1 && line <= 4)
            #expect(!entry.name.isEmpty)
        }
    }
}
