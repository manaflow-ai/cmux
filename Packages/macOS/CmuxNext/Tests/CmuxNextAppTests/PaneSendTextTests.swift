@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextPages
import Foundation
import Testing

/// A viewer's send as text for a terminal or Chief (``ViewerSendPageProvider/plainText(_:)``,
/// ``PaneSendTargets/terminalLine(_:)``): a terminal gets one line with no control characters, since a
/// new line pasted into a program that did not ask for bracketed paste runs what is before it; each
/// annotation names its own file.
@MainActor @Suite struct PaneSendTextTests {
    private func annotation(_ text: String, comment: String = "", path: String, start: Int? = nil, end: Int? = nil) -> JSONValue {
        var place: [String: JSONValue] = ["kind": "diff", "path": .string(path)]
        if let start { place["startLine"] = .number(Double(start)) }
        if let end { place["endLine"] = .number(Double(end)) }
        var item: [String: JSONValue] = ["id": "a", "text": .string(text), "where": .object(place)]
        if !comment.isEmpty { item["annotation"] = .string(comment) }
        return .object(item)
    }

    @Test func eachAnnotationNamesItsOwnFile() {
        let text = ViewerSendPageProvider.plainText([
            annotation("let a = 1", comment: "rename", path: "/repo/a.swift", start: 3, end: 4),
            annotation("b()", path: "/repo/b.swift", start: 9),
        ])
        #expect(text.contains("/repo/a.swift:3-4"))
        #expect(text.contains("/repo/b.swift:9"))
        #expect(!text.contains("/repo/a.swift:9"))
    }

    @Test func aTerminalGetsOneLineWithNoControlCharacters() {
        let text = ViewerSendPageProvider.plainText([
            annotation("x\n; rm -rf ~", comment: "fix\u{1B}[201~ this", path: "/repo/evil\nname.md", start: 1),
        ])
        let line = PaneSendTargets.terminalLine(text)
        #expect(!line.contains("\n"))
        #expect(!line.contains("\r"))
        #expect(!line.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
        #expect(!line.contains(">"))
        #expect(line.hasPrefix("Annotations:"))
    }

    @Test func aTerminalLineIsCapped() {
        let line = PaneSendTargets.terminalLine(String(repeating: "word ", count: 10_000))
        #expect(line.count <= PaneSendTargets.maximumTerminalLine)
    }
}
