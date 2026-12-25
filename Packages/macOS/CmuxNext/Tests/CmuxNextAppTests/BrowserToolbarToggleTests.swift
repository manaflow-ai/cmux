import AppKit
import CmuxNextBrowser
@testable import CmuxNextSettings
import Testing

/// Every switch of Settings > Browser > Toolbar Buttons puts its button on the toolbar (Leo 2026-12-07:
/// "these buttons dont seem to work", "the functional buttons/displays of the buttons are not there").
/// Before, a switched-on Media Controls, Zoom Level or Downloads showed only while it had something to
/// show (media playing, a zoomed page, a download), so on an ordinary page the switch changed nothing.
/// Each test goes the way a switch does: the cmux.json list, the setting's parser, the toolbar's pins.
@MainActor @Suite struct BrowserToolbarToggleTests {
    private typealias JSON = CmuxNextSettings.JSONValue

    private func root(_ ids: [String]?) -> JSON {
        guard let ids else { return .object([:]) }
        return .object(["browser": .object(["toolbarButtons": .array(ids.map(JSON.string))])])
    }

    /// The trailing buttons a toolbar shows on an idle page (nothing playing, 100 %, no download) for `setting`.
    private func shown(_ setting: BrowserToolbarButtonsSetting) -> [String] {
        let buttons = BrowserToolbarButtonsView()
        buttons.pins = { setting.pinned }
        buttons.refresh()
        return buttons.arrangedSubviews.filter { !$0.isHidden }.map { $0.accessibilityIdentifier() }
    }

    private func ids(_ buttons: [BrowserToolbarButton]) -> [String] { buttons.map(\.identifier) }

    /// The Settings switches are the buttons a person can pin, no more and no fewer: a switch whose
    /// button can never show is the bug, and so is a toolbar button with no switch.
    @Test func theSwitchesAreThePinnableButtons() {
        #expect(BrowserToolbarButtonsSetting.values == BrowserToolbarButton.pinnable.map(\.rawValue))
        #expect(BrowserToolbarButton.pinnable == [.media, .favorites, .downloads, .devTools, .profile])
    }

    /// Flipping each switch on, from the default, adds exactly its button to an idle page's toolbar, in
    /// toolbar order; flipping it off again returns the default toolbar.
    @Test(arguments: BrowserToolbarButton.pinnable)
    func eachSwitchShowsItsButtonOnAnIdlePage(_ button: BrowserToolbarButton) {
        let start = BrowserToolbarButtonsSetting.read(root(nil))
        #expect(start.pinned == ["profile"], "the default pins only the profile")
        #expect(shown(start) == ids([.profile, .overflow]))

        let flipped = start.toggling(button.rawValue)
        let expected = BrowserToolbarButton.allCases.filter { $0 == .overflow || Set(flipped.pinned).contains($0.rawValue) }
        #expect(shown(flipped) == ids(expected), "\(button) switched \(start.pinned.contains(button.rawValue) ? "off" : "on")")
        #expect(shown(flipped.toggling(button.rawValue)) == ids([.profile, .overflow]))
    }

    /// Every switch on, then every switch off: the whole list, then More alone.
    @Test func everySwitchOnAndEverySwitchOff() {
        var setting = BrowserToolbarButtonsSetting(pinned: [])
        #expect(shown(setting) == ids([.overflow]))
        for button in BrowserToolbarButton.pinnable { setting = setting.toggling(button.rawValue) }
        #expect(shown(setting) == ids(BrowserToolbarButton.pinnable + [.overflow]))
        for button in BrowserToolbarButton.pinnable { setting = setting.toggling(button.rawValue) }
        #expect(shown(setting) == ids([.overflow]))
    }

    /// Leo's own list (his NIGHTLY's cmux-next.json, 2026-12-07): Media Controls, Zoom Level and Bookmarks
    /// on. The media hub and Bookmarks show on an idle page; zoom, no longer a switch, is dropped quietly.
    @Test func leosListShowsTheMediaHubAndBookmarks() {
        var diagnostics: [SettingsDiagnostic] = []
        let setting = BrowserToolbarButtonsSetting.parse(root(["media", "zoom", "favorites"]), diagnostics: &diagnostics)
        #expect(setting.pinned == ["media", "favorites"])
        #expect(diagnostics.isEmpty, "\(diagnostics)")
        #expect(shown(setting) == ids([.media, .favorites, .overflow]))
    }

    /// Design mode, the page theme and zoom left the list; a list that names them is not wrong. An id
    /// that never was one still is.
    @Test func retiredIdsDropQuietlyAndUnknownOnesStillWarn() {
        var diagnostics: [SettingsDiagnostic] = []
        let retired = BrowserToolbarButtonsSetting.parse(root(["designMode", "theme", "zoom", "devTools"]), diagnostics: &diagnostics)
        #expect(retired.pinned == ["devTools"])
        #expect(diagnostics.isEmpty, "\(diagnostics)")
        _ = BrowserToolbarButtonsSetting.parse(root(["devTools", "bogus"]), diagnostics: &diagnostics)
        #expect(diagnostics.count == 1)
    }

    /// Unpinned, the media hub, zoom and Downloads still show by themselves while they have something to
    /// show (as before, and as Chrome and Edge do); the other buttons never show unpinned.
    @Test func unpinnedButtonsShowByThemselvesOnlyWithContent() {
        var busy = BrowserToolbarFacts(engine: .webkit, hostsDevTools: true, zoom: 1.25)
        busy.media.sessions = 1
        busy.downloads.inProgress = true
        let idle = BrowserToolbarFacts(engine: .webkit, hostsDevTools: true)
        for button in BrowserToolbarButton.allCases where button != .overflow {
            let byItself = [.media, .zoom, .downloads].contains(button)
            #expect(button.isShown(at: 0, busy, pinned: []) == byItself, "\(button) unpinned, with content")
            #expect(!button.isShown(at: 0, idle, pinned: []), "\(button) unpinned, idle")
        }
        // Design mode and the theme are never toolbar buttons, even named in the pins.
        #expect(!BrowserToolbarButton.designMode.isShown(at: 0, busy, pinned: [.designMode]))
        #expect(!BrowserToolbarButton.theme.isShown(at: 0, busy, pinned: [.theme]))
    }

    /// A button off the toolbar stays reachable from More: the theme, which is never on it, and an
    /// unpinned profile and DevTools.
    @Test func theMoreMenuKeepsWhatTheToolbarDoesNotShow() {
        let buttons = BrowserToolbarButtonsView()
        buttons.pins = { [] }
        buttons.refresh()
        #expect(buttons.menuButtons.contains(.theme))
        #expect(buttons.menuButtons.contains(.profile))
        #expect(buttons.menuButtons.contains(.devTools))
        buttons.pins = { ["profile", "devTools"] }
        buttons.refresh()
        #expect(!buttons.menuButtons.contains(.profile) && !buttons.menuButtons.contains(.devTools))
        #expect(buttons.menuButtons.contains(.theme))
    }

    /// Pinned buttons stay longest as the pane narrows: at levels 1 and 2 the unpinned ones fold into
    /// More and every pinned one stays; only level 3 folds the pinned ones too. Before, level 2 hid every
    /// button but More, so a narrow pane lost the buttons a person switched on in Settings.
    @Test func pinnedButtonsFoldIntoMoreLast() {
        var busy = BrowserToolbarFacts(engine: .webkit, hostsDevTools: true)
        busy.media.sessions = 1
        busy.downloads.inProgress = true
        let pinned: Set<BrowserToolbarButton> = [.devTools, .favorites, .profile]
        let shown = { (level: Int) in Set(BrowserToolbarButton.allCases.filter { $0.isShown(at: level, busy, pinned: pinned) }) }
        #expect(shown(0) == pinned.union([.media, .downloads, .overflow]))
        // Level 1: the pinned DevTools stays (unpinned, it would hide here).
        #expect(shown(1) == pinned.union([.media, .downloads, .overflow]))
        #expect(BrowserToolbarButton.devTools.isCollapsed(at: 1))
        // Level 2: the unpinned media hub and Downloads fold into More; the pins stay.
        #expect(shown(2) == pinned.union([.overflow]))
        // Level 3: only More.
        #expect(shown(BrowserToolbarButton.pinnedCollapseLevel) == [.overflow])
        #expect(BrowserToolbarButton.maxCollapseLevel == 3)
    }
}
