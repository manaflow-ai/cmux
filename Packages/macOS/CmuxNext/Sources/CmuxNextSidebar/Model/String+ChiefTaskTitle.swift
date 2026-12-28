import Foundation

/// The Chief's subagent workspaces read like any other workspace (Leo 2026-10-21): tab titles and
/// the Chief's tool lines show the task title, never the `a14` subagent id the Chief refers to them by.
public nonisolated extension String {
    /// This workspace name without the `a345 · ` subagent id a Chief before 2026-10-21 put in
    /// front of its subagents' workspace names (optchat-chief `workspaces.rs`); nil when nothing
    /// is left.
    var chiefTaskTitle: String? {
        // Only the leading blanks go first: "a3 · " keeps the " · " that marks its id.
        var copy = self
        let fast: String?? = copy.withUTF8 { buf in
            let n = buf.count
            var start = 0
            while start < n {
                let b = buf[start]
                if b >= 0x80 { return nil }
                if !SidebarUTF8Helpers.isASCIIWhitespaceOrNewline(b) { break }
                start += 1
            }
            if start == n { return .some(nil) }
            if buf[start] == 0x61 { // 'a'
                var i = start + 1
                while i < n && buf[i] >= 0x30 && buf[i] <= 0x39 { i += 1 }
                if i < n && buf[i] >= 0x80 { return nil } // non-ASCII digit or combining mark: use Unicode path
                // UTF-8 for " · ": [0x20, 0xC2, 0xB7, 0x20]
                if i > start + 1 && i + 4 <= n
                    && buf[i] == 0x20 && buf[i + 1] == 0xC2 && buf[i + 2] == 0xB7 && buf[i + 3] == 0x20 {
                    start = i + 4
                }
            }
            while start < n {
                let b = buf[start]
                if b >= 0x80 { return nil }
                if !SidebarUTF8Helpers.isASCIIWhitespace(b) { break }
                start += 1
            }
            var end = n
            while end > start {
                let b = buf[end - 1]
                if b >= 0x80 { return nil }
                if !SidebarUTF8Helpers.isASCIIWhitespace(b) { break }
                end -= 1
            }
            if start >= end { return .some(nil) }
            if start == 0 && end == n { return .some(self) }
            return .some(String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self))
        }
        if let fast { return fast }
        var rest = drop(while: \.isWhitespace)
        if let dot = rest.range(of: " · "), rest.first == "a",
           rest.distance(from: rest.startIndex, to: dot.lowerBound) > 1,
           rest[rest.index(after: rest.startIndex)..<dot.lowerBound].allSatisfy(\.isNumber) {
            rest = rest[dot.upperBound...]
        }
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public nonisolated extension MachineID {
    /// Whether this is the Chief owner daemon on this Mac (`ServerReach.localChief`, whose
    /// machine id is `server-host_chief<home id>`): an older Chief kept its subagents'
    /// workspaces there, still named `a14 · task`.
    var isLocalChief: Bool { rawValue.hasPrefix(Self.localChiefPrefix) }

    /// The machine id prefix of the local Chief (`ServerReach.localChiefPrefix.host`).
    static let localChiefPrefix = "server-host_chief"
}
