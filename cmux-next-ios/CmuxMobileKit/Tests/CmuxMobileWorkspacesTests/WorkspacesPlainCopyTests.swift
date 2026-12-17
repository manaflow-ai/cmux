#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// Workspaces copy that was a String literal (empty states, alerts, notices, menu titles, VoiceOver
/// labels) now comes from the Workspaces catalog. Before, a German phone read "MacBook isn't
/// connected", "Connect to MacBook first." and "Close 2 tabs?" in English.
@Suite struct WorkspacesPlainCopyTests {
    private let german = Locale(identifier: "de")

    @Test func emptyStatesReadInThePhonesLanguage() {
        #expect(PlainCopy.notConnected("MacBook", locale: german) == "MacBook ist nicht verbunden")
        #expect(PlainCopy.noWorkspacesOn("MacBook", locale: german) == "Keine Arbeitsbereiche auf MacBook")
        #expect(PlainCopy.startingCmux("MacBook", locale: german) == "cmux wird auf MacBook gestartet…")
    }

    @Test func noticesAndAlertsReadInThePhonesLanguage() {
        #expect(PlainCopy.connectFirst("MacBook", locale: german) == "Verbinde dich zuerst mit MacBook.")
        #expect(PlainCopy.closeTabsTitle(1, locale: german) == "1 Tab schließen?")
        #expect(PlainCopy.closeTabsTitle(3, locale: german) == "3 Tabs schließen?")
        #expect(PlainCopy.paneLayout(2, panes: "zsh; vim", locale: german) == "Anordnung von 2 Bereichen: zsh; vim")
        #expect(PlainCopy.leftSide(40, locale: german) == "Linke Seite 40 %")
    }

    @Test func englishStaysTheOldWords() {
        let english = Locale(identifier: "en")
        #expect(PlainCopy.connectFirst("MacBook", locale: english) == "Connect to MacBook first.")
        #expect(PlainCopy.closeTabTitle("zsh", locale: english) == "Close \u{201C}zsh\u{201D}?")
        #expect(PlainCopy.closeTabsTitle(1, locale: english) == "Close 1 tab?")
        #expect(PlainCopy.closesPanes(2, locale: english) == "This closes 2 panes on the Mac.")
        #expect(PlainCopy.paneLayout(1, panes: "zsh", locale: english) == "Layout of 1 pane: zsh")
        #expect(PlainCopy.leftSide(40, locale: english) == "Left side 40%")
    }
}
#endif
