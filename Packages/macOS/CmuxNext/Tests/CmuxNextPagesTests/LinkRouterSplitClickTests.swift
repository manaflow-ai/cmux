import AppKit
import CmuxNextPages
import Foundation
import Testing

/// Lawrence 2026-12-06: "hold shift click should just open in split to right". Shift alone on a link opens it in
/// the split on the right (``LinkRouter/splitOpener``); Shift with Command keeps picking the other browser.
@MainActor struct LinkRouterSplitClickTests {
    @Test func onlyShiftAloneIsASplitClick() {
        #expect(LinkRouter.opensInSplit(.shift))
        #expect(LinkRouter.opensInSplit([.shift, .capsLock]), "Caps Lock turned a Shift-click into a plain one")
        for flags: NSEvent.ModifierFlags in [[], .command, [.command, .shift], [.shift, .option], [.shift, .control]] {
            #expect(!LinkRouter.opensInSplit(flags), "\(flags.rawValue) opened in the split")
        }
    }

    @Test func aShiftClickOpensTheWebLinkInTheSplitBesideItsTab() throws {
        let (router, log) = Self.router(splitOpens: true)
        let url = try #require(URL(string: "https://example.com/shift"))
        router.open(url, modifiers: .shift, from: NSView())
        #expect(log.split == ["tab-1"], "the split did not open beside the clicked tab")
        #expect(log.plain.isEmpty, "a Shift-click also opened a plain tab")
    }

    /// The split could not open (no pane for the tab, the action unavailable): the link still opens, as a plain
    /// click does, never lost.
    @Test func aSplitThatCannotOpenStillOpensTheLink() throws {
        let (router, log) = Self.router(splitOpens: false)
        let url = try #require(URL(string: "https://example.com/shift"))
        router.open(url, modifiers: .shift, from: NSView())
        #expect(log.plain == [false], "the link was lost, or opened in the background")
    }

    /// A cmux app link (`cmux://`) opens inside the app as a click does, never in a browser split.
    @Test func anAppLinkIsNoSplit() throws {
        let (router, log) = Self.router(splitOpens: true)
        var app: [URL] = []
        router.appLink = { url, _ in app.append(url); return true }
        let url = try #require(URL(string: "cmux://workspace/ws_1"))
        router.open(url, modifiers: .shift, from: NSView())
        #expect(app == [url])
        #expect(log.split.isEmpty && log.plain.isEmpty)
    }

    /// A terminal's click (``LinkRouter/open(_:otherTarget:explicit:split:background:source:)``) takes the same rule.
    @Test func aTerminalsShiftClickTakesTheSameRule() throws {
        let (router, log) = Self.router(splitOpens: true)
        let url = try #require(URL(string: "https://example.com/terminal"))
        router.open(url, split: true, source: "tab-2")
        router.open(url, source: "tab-2")
        #expect(log.split == ["tab-2"])
        #expect(log.plain == [false])
    }

    private final class Log { var split: [String?] = []; var plain: [Bool] = [] }

    private static func router(splitOpens: Bool) -> (LinkRouter, Log) {
        let router = LinkRouter(), log = Log()
        router.routing = { .fallback }
        router.sourceTab = { _ in "tab-1" }
        router.splitOpener = { _, source in log.split.append(source); return splitOpens }
        router.openInCmux = { _, background, _ in log.plain.append(background) }
        return (router, log)
    }
}
