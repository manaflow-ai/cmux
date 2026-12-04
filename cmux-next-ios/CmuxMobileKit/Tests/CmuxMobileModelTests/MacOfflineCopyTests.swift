import CmuxMobileModel
import Foundation
import Testing

/// I37 (2026-12-03): Home and Workspaces say an offline Mac in one set of words
/// (``MacOfflineCopy``). These fail if either tab writes its own copy again.
@Suite struct MacOfflineCopyTests {
    @Test func homeAndWorkspacesSayTheSameThing() {
        let home = MacOfflineCopy(macName: "Studio", shows: .conversations)
        let workspaces = MacOfflineCopy(macName: "Studio", shows: .workspaces)
        #expect(home.title == "Studio is offline")
        #expect(workspaces.title == home.title)
        #expect(home.message == "Open cmux on it to see its conversations.")
        #expect(workspaces.message == "Open cmux on it to see its workspaces.")
        #expect(MacOfflineCopy.symbol == "moon.zzz")
    }

    @Test func aLastSeenLineComesFirst() {
        let copy = MacOfflineCopy(macName: "Studio", shows: .workspaces, lastSeen: "Last seen 5m ago")
        #expect(copy.message == "Last seen 5m ago. Open cmux on it to see its workspaces.")
    }

    /// The empty state's words live only in ``MacOfflineCopy``: neither tab spells them itself.
    /// (Other surfaces' "… is offline" lines, a terminal's or a screen share's, are their own.)
    @Test func noTabWritesItsOwnOfflineCopy() throws {
        let kit = NoRawTimeoutCopyTests.sources
        let enumerator = try #require(FileManager.default.enumerator(at: kit, includingPropertiesForKeys: nil))
        var hits: [String] = []
        for case let file as URL in enumerator where file.pathExtension == "swift" && file.lastPathComponent != "MacOfflineCopy.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                for literal in NoRawTimeoutCopyTests.literals(in: String(line))
                where literal.contains("Open cmux on it to see its") {
                    hits.append("\(file.lastPathComponent):\(number + 1): \"\(literal)\"")
                }
            }
        }
        #expect(hits.isEmpty, "an offline Mac's words outside MacOfflineCopy:\n\(hits.joined(separator: "\n"))")
        let workspaces = try String(contentsOf: kit.appendingPathComponent("CmuxMobileWorkspaces/WorkspacesList.swift"), encoding: .utf8)
        #expect(workspaces.contains("MacOfflineCopy(macName:"))
        let home = try String(contentsOf: kit.appendingPathComponent("CmuxMobileChief/MacHome.swift"), encoding: .utf8)
        #expect(home.contains("MacOfflineCopy(macName:"))
    }
}
