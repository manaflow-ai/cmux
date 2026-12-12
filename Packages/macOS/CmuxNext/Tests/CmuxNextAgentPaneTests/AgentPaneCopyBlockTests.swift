import AppKit
@testable import CmuxNextAgentPane
import CmuxNextDesign
import Testing

/// Leo, 2026-12-07: "i noticed right clicking on certain chief responses eg these errors + tables and
/// maybe more... the right click menu has no copy". The page now reports a block's copies with the
/// part under the pointer (webviews conversation/copyBlock.ts): a table, an error, or the text of a
/// row that is not a prompt or reply. Each row kind's report gives its Copy row, which copies the
/// block; a reply keeps Copy Message beside its table's rows.
@Suite(.serialized)
@MainActor
struct AgentPaneCopyBlockTests {
    static func menu(report: [String: Any], selection: String? = nil, copied: @escaping (String) -> Void = { _ in }) -> NSMenu {
        _ = NSApplication.shared
        let menu = NSMenu()
        AgentPaneContextMenu.rebuild(menu, target: AgentPaneMessageTarget(report: report), selection: selection, devTools: false,
                                     scope: ThemeScope.app.fullStrength, actions: .init(copy: copied, fork: { _ in }))
        return menu
    }

    static func titles(_ menu: NSMenu) -> [String] { menu.items.filter { !$0.isSeparatorItem }.map(\.title) }

    /// Runs the row's handler, as choosing it does.
    static func choose(_ title: String, in menu: NSMenu) throws {
        let item = try #require(menu.items.first { $0.title == title }, "no \(title) in \(titles(menu))")
        let action = try #require(item.representedObject as? AgentPaneMenuAction)
        action.run()
    }

    @Test func anErrorRowOffersCopyError() throws {
        var copied: [String] = []
        let menu = Self.menu(report: ["part": ["error": "Claude is rate limited. Try again in 4 minutes."]]) { copied.append($0) }
        #expect(Self.titles(menu).contains(AgentPaneMenuStrings.copyError))
        try Self.choose(AgentPaneMenuStrings.copyError, in: menu)
        #expect(copied == ["Claude is rate limited. Try again in 4 minutes."])
    }

    @Test func aTableOffersTabSeparatedAndMarkdownCopies() throws {
        var copied: [String] = []
        let menu = Self.menu(report: ["part": ["table": "a\tb\n1\t2", "tableMarkdown": "| a | b |\n| --- | --- |\n| 1 | 2 |"]]) {
            copied.append($0)
        }
        try Self.choose(AgentPaneMenuStrings.copyTable, in: menu)
        try Self.choose(AgentPaneMenuStrings.copyTableAsMarkdown, in: menu)
        #expect(copied == ["a\tb\n1\t2", "| a | b |\n| --- | --- |\n| 1 | 2 |"])
    }

    @Test func aTableInAReplyKeepsCopyMessage() throws {
        let menu = Self.menu(report: ["text": "Lanes", "markdown": "Lanes", "part": ["table": "a\tb", "tableMarkdown": "| a | b |\n| --- | --- |"]])
        let titles = Self.titles(menu)
        #expect(titles.contains(AgentPaneMenuStrings.copyMessage))
        #expect(titles.contains(AgentPaneMenuStrings.copyTable))
        #expect(titles.contains(AgentPaneMenuStrings.copyTableAsMarkdown))
    }

    @Test func aNoticeToolOrStatusRowOffersCopyText() throws {
        var copied: [String] = []
        let menu = Self.menu(report: ["part": ["text": "Worked for 15s"]]) { copied.append($0) }
        try Self.choose(AgentPaneMenuStrings.copyText, in: menu)
        #expect(copied == ["Worked for 15s"])
    }

    @Test func aLinkInARowKeepsItsLinkRowsAndAddsCopyText() throws {
        let menu = Self.menu(report: ["part": ["link": "https://cmux.com/x", "text": "Waiting on cmux.com"]])
        let titles = Self.titles(menu)
        #expect(titles.contains(AgentPaneMenuStrings.copyLink))
        #expect(titles.contains(AgentPaneMenuStrings.copyText))
    }

    @Test func aBlockAloneIsAReport() {
        #expect(AgentPaneMessageTarget(report: ["part": ["text": "Context compacted"]])?.part?.text == "Context compacted")
        #expect(AgentPaneMessageTarget(report: ["part": ["error": ""]]) == nil)
        #expect(AgentPaneMenuPart(report: ["table": "a\tb"])?.hasCopies == true)
    }
}
