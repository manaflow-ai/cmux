import CmuxNextCompat
public import Foundation

/// The Theme section's Let Themes Set Colors: turns off the color lines of the user's Ghostty
/// config that no theme can change, so the theme sets those colors. Each line becomes a comment
/// that keeps its old value, so the person can turn it on again by hand. A file is written in
/// place (through a symlink, keeping its mode and hard links). File I/O: call off the main thread.
nonisolated extension GhosttyColorOverride {
    /// The comment put before each turned-off line.
    public static let turnedOffMarker = "# Turned off by cmux so themes can set this color:"

    /// Comments out every line in the overrides' files that sets one of their keys (all
    /// `palette` lines, not only the last). Returns the files it changed.
    @discardableResult
    public static func turnOff(_ overrides: [GhosttyColorOverride]) throws -> [URL] {
        var keysByFile: [URL: Set<String>] = [:]
        for override in overrides {
            keysByFile[URL(fileURLWithPath: override.file).resolvingSymlinksInPath(), default: []].insert(override.key)
        }
        var changed: [URL] = []
        for (file, keys) in keysByFile.sorted(by: { $0.key.path < $1.key.path }) {
            let text = try String(blockingContentsOf: file, encoding: .utf8)
            let edited = commentingOut(keys, in: text)
            guard edited != text else { continue }
            try Data(edited.utf8).blockingWrite(to: file)
            changed.append(file)
        }
        return changed
    }

    /// `text` with each line that sets one of `keys` turned into the marker and the line as a
    /// comment. Lines as Ghostty reads them: trimmed, `#` starts a comment, `key = value`.
    nonisolated static let lineTrimSet = CharacterSet(charactersIn: " \t\r")

    static func commentingOut(_ keys: Set<String>, in text: String) -> String {
        guard !keys.isEmpty, !text.isEmpty else { return text }
        var copy = text
        let fast: String? = copy.withUTF8 { buf in
            let count = buf.count
            var out = ""
            var modified = false
            var lineStart = 0
            var i = 0
            while i <= count {
                let atEnd = (i == count)
                if atEnd || buf[i] == 0x0A {
                    let (lo, hi) = GhosttyConfigLineScanner.trimLineSet(buf, lo: lineStart, hi: i)
                    var matched = false
                    if lo < hi, buf[lo] != 0x23, // '#'
                       let eq = GhosttyConfigLineScanner.findByte(buf, lo: lo, hi: hi, byte: 0x3D) {
                        guard let (kLo, kHi) = GhosttyConfigLineScanner.trimASCIIWhitespaces(buf, lo: lo, hi: eq) else { return nil }
                        let key = GhosttyConfigLineScanner.decode(buf, lo: kLo, hi: kHi)
                        if keys.contains(key) {
                            matched = true
                            if !modified {
                                modified = true
                                out.reserveCapacity(count + 128)
                                if lineStart > 0 {
                                    out.append(GhosttyConfigLineScanner.decode(buf, lo: 0, hi: lineStart))
                                }
                            }
                            let hasCR = i > lineStart && buf[i - 1] == 0x0D
                            out.append(turnedOffMarker)
                            if hasCR { out.append("\r") }
                            out.append("\n# ")
                            out.append(GhosttyConfigLineScanner.decode(buf, lo: lo, hi: hi))
                            if hasCR { out.append("\r") }
                            if !atEnd { out.append("\n") }
                        }
                    }
                    if !matched && modified {
                        out.append(GhosttyConfigLineScanner.decode(buf, lo: lineStart, hi: i))
                        if !atEnd { out.append("\n") }
                    }
                    lineStart = i + 1
                }
                i += 1
            }
            return modified ? out : text
        }
        if let fast { return fast }
        var lines: [String] = []
        for raw in text.components(separatedBy: "\n") {
            let ending = raw.hasSuffix("\r") ? "\r" : ""
            let line = raw.trimmingCharacters(in: Self.lineTrimSet)
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "="),
                  keys.contains(line[..<equals].trimmingCharacters(in: .whitespaces)) else {
                lines.append(raw)
                continue
            }
            lines.append(turnedOffMarker + ending)
            lines.append("# " + line + ending)
        }
        return lines.joined(separator: "\n")
    }
}
