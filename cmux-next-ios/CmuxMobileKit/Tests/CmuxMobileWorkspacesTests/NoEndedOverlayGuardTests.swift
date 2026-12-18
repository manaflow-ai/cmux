import Foundation
import Testing

/// Aziz, 2026-12-03: "remove the shell ended banner completely, I never want to see it or anything
/// that looks similar to it in UI UX again. it's poor design." A terminal or agent surface shows no
/// card over its content for a session that ended, exited, closed or dropped: the Mac's status
/// line by the composer ("Process exited", with Restart Shell Here) and silent reconnects are what
/// the Mac does. This guard reads the sources of every terminal and agent surface and fails on the
/// words of such a card, so none comes back unnoticed.
@Suite struct NoEndedOverlayGuardTests {
    /// The surfaces: the terminal page and its chrome, the workspace's tab pages, the agent chat.
    static let surfaces = ["CmuxMobileTerminal", "CmuxMobileWorkspaces", "CmuxMobileShell", "CmuxMobileAgentChat"]

    /// Words of an ended/exited/closed card. Each is a phrase a card said (or would say); the
    /// composer's one-line "Process exited" is the Mac's own status line, not one of them.
    static let cardWords = [
        "The shell ended", "Shell ended", "shell has ended", "Session ended", "Session closed",
        "Terminal ended", "This terminal ended", "Tab closed", "This agent tab is no longer open",
        "Process ended", "The process exited",
    ]

    static func sourcesRoot() throws -> URL {
        var root = URL(fileURLWithPath: CheckoutPath.of(#filePath))
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("Sources/CmuxMobileTerminal").path) {
            let parent = root.deletingLastPathComponent()
            try #require(parent.path != root.path, "no Sources/CmuxMobileTerminal above \(#filePath)")
            root = parent
        }
        return root.appendingPathComponent("Sources")
    }

    /// Every Swift file of the surfaces, its comment lines dropped (a comment may name the card it
    /// replaced), with its path relative to Sources.
    static func surfaceCode() throws -> [(path: String, code: String)] {
        let root = try sourcesRoot()
        var files: [(String, String)] = []
        for surface in surfaces {
            let dir = root.appendingPathComponent(surface)
            guard let walk = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walk where url.pathExtension == "swift" {
                let text = try String(contentsOf: url, encoding: .utf8)
                let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .joined(separator: "\n")
                files.append((surface + "/" + url.lastPathComponent, code))
            }
        }
        return files
    }

    @Test func noSurfaceSaysAnEndedCardsWords() throws {
        let files = try Self.surfaceCode()
        #expect(files.count > 50, "the guard reads the surfaces' sources (\(files.count) files)")
        var found: [String] = []
        for (path, code) in files {
            for words in Self.cardWords where code.localizedCaseInsensitiveContains("\"" + words) {
                found.append("\(path): \"\(words)")
            }
        }
        #expect(found.isEmpty, "an ended/exited/closed card is back: \(found)")
    }

    /// The pages a terminal or an agent chat is drawn in: none draws a card (a centered
    /// `ContentUnavailableView`, a material panel) for a state of its session. Their states are
    /// the status line by the composer, as on the Mac.
    static let pages = [
        "CmuxMobileTerminal/TerminalTabPage.swift", "CmuxMobileTerminal/TerminalScreen.swift",
        "CmuxMobileTerminal/TerminalConnectingView.swift", "CmuxMobileWorkspaces/TerminalTabContent.swift",
        "CmuxMobileWorkspaces/WorkspaceTabsSource.swift", "CmuxMobileWorkspaces/WorkspaceTabPage.swift",
        "CmuxMobileShell/GhosttyTerminalTabContent.swift",
        "CmuxMobileAgentChat/AgentSessionDirectory.swift", "CmuxMobileAgentChat/AgentChatScreen.swift",
    ]

    @Test func noTerminalOrChatPageDrawsACard() throws {
        let files = try Self.surfaceCode()
        var found: [String] = []
        for page in Self.pages {
            let source = try #require(files.first { $0.path == page }, "\(page) moved: update the guard's list")
            for card in ["ContentUnavailableView", "regularMaterial", "thinMaterial", "ultraThinMaterial"]
            where source.code.contains(card) {
                found.append("\(page): \(card)")
            }
        }
        #expect(found.isEmpty, "a terminal or chat page draws a card again: \(found)")
    }

    /// The terminal page draws nothing over the terminal for its tab's state: the page is the
    /// terminal content alone (`terminalPage`), never an `.overlay` with a message and a button.
    @Test func theTerminalPageHasNothingOverIt() throws {
        let files = try Self.surfaceCode()
        let source = try #require(files.first { $0.path == "CmuxMobileWorkspaces/WorkspaceTabPage.swift" })
        let start = try #require(source.code.range(of: "private func terminalPage("))
        let rest = source.code[start.upperBound...]
        let end = try #require(rest.range(of: "\n    }\n"))
        let body = rest[..<end.lowerBound]
        #expect(!body.contains(".overlay"), "the terminal page has an overlay again: \(body)")
        #expect(!body.contains("Button"), "the terminal page has a button over it again: \(body)")
    }
}
