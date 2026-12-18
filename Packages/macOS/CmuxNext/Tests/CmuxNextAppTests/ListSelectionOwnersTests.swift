import Foundation
import Testing

/// One selection implementation per kind of list (Lawrence 2026-12-05: "we should reuse all code from
/// tabbar tabs, but in screens"). The screen bar shipped with Cmd- and Shift-click turned off
/// (cfeffb4594f5, `allowsMultiSelection: false`) and with a right-click menu and an intent handler
/// that ignored the selection. These source checks keep that class out:
/// - Cmd- and Shift-click selection state lives in its owners only: the strips' `TabMultiSelection`
///   (pane tab bar, vertical tab list, screen bar) and the sidebar's classic list selection. A new
///   list uses `TabStripView`/`TabStripModel`, never its own anchor, toggle or range code.
/// - No strip can opt out of multi-selection (`allowsMultiSelection` is gone).
/// - Every App strip's menu reads the selection it is given, and every intent handler moves a
///   multi-tab drop (`.reorderTabs`).
struct ListSelectionOwnersTests {
    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources")

    /// Every Swift source file, path relative to `Sources/`, with its text.
    private static func files() throws -> [(path: String, text: String)] {
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var found: [(String, String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let path = String(url.path.dropFirst(sources.path.count + 1))
            found.append((path, try String(contentsOf: url, encoding: .utf8)))
        }
        return found
    }

    /// The owners of Cmd- and Shift-click selection state. The sidebar keeps classic's Finder-style
    /// rules (a Cmd-click adds a row without showing it, #27701); every strip shares `TabMultiSelection`.
    private static let owners: Set<String> = [
        "CmuxNextTabs/TabMultiSelection.swift",
        "CmuxNextTabs/TabStripModel+MultiSelection.swift",
        "CmuxNextSidebar/Model/SidebarModel.swift",
        "CmuxNextSidebar/Model/SidebarModel+Selection.swift",
    ]

    @Test func onlyTheOwnersKeepModifierClickSelectionState() throws {
        let pattern = try NSRegularExpression(pattern: #"(\bvar\s+\w*[sS]electionAnchor\b|\bfunc\s+(toggleSelection|extendSelection)\b|\bstruct\s+\w*MultiSelection\b|\ballowsMultiSelection\b)"#)
        var offenders: [String] = []
        for (path, text) in try Self.files() where !Self.owners.contains(path) {
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//"), pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil else { continue }
                offenders.append("\(path):\(index + 1)")
            }
        }
        #expect(offenders.isEmpty, "Cmd/Shift-click selection belongs to TabMultiSelection (use TabStripView/TabStripModel): \(offenders)")
    }

    @Test func everyStripMenuReadsItsSelection() throws {
        var offenders: [String] = []
        for (path, text) in try Self.files() where path.hasPrefix("CmuxNextApp/") {
            // A strip's menu provider: the selection a right-click hands it decides what its rows act on.
            guard let start = text.range(of: "func contextMenu(for target: TabContextTarget)") else { continue }
            let body = String(text[start.upperBound...].prefix(1_500))
            if body.range(of: #"case \.tab\(let \w+, let selection\)"#, options: .regularExpression) == nil { offenders.append(path) }
        }
        #expect(offenders.isEmpty, "a strip's menu drops the Cmd/Shift-click selection: \(offenders)")
    }

    @Test func everyStripMovesAMultiTabDrop() throws {
        var offenders: [String] = []
        for (path, text) in try Self.files() where path.hasPrefix("CmuxNextApp/") {
            guard text.contains("func handle(_ intent: TabStripIntent)") else { continue }
            if !text.contains("case .reorderTabs(let") { offenders.append(path) }
        }
        #expect(offenders.isEmpty, "a strip ignores the drop of several selected tabs (.reorderTabs): \(offenders)")
    }
}
