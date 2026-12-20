#if os(iOS)
import CmuxMobileModel
import Testing
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-05: "rex terminal on ios lets me move between pages via horizontal paging
/// gestures. not just via the top toolbar drags. build this for cmux next iOS."
///
/// The workspace's part of the page swipe (`WorkspaceContentPaging`): a terminal and an agent chat
/// page from their content; a web page and a streamed simulator keep their sideways drags (the
/// page's carousels and maps, the simulated phone's own swipes) and page only from their bottom
/// row; the terminal's key row and joystick never page. ContentPagingUITests drives it.
@Suite struct WorkspaceContentPagingTests {
    @Test func terminalAndAgentChatPageFromTheirContent() {
        for kind: WorkspaceTab.Kind in [.terminal, .agent] {
            #expect(WorkspaceContentPaging.allows(kind: kind, onBottomBar: false, inKeptRegion: false), "\(kind)")
            #expect(WorkspaceContentPaging.allows(kind: kind, onBottomBar: true, inKeptRegion: false), "\(kind)")
        }
        // Screen Sharing and a tab still connecting (no Mac tab kind).
        #expect(WorkspaceContentPaging.allows(kind: nil, onBottomBar: false, inKeptRegion: false))
    }

    @Test func webPageAndSimulatorKeepTheirDragsAndPageFromTheBottomRow() {
        for kind: WorkspaceTab.Kind in [.browser, .simulator] {
            #expect(!WorkspaceContentPaging.allows(kind: kind, onBottomBar: false, inKeptRegion: false), "\(kind)")
            #expect(WorkspaceContentPaging.allows(kind: kind, onBottomBar: true, inKeptRegion: false), "\(kind)")
        }
    }

    /// The key row and the joystick (`NavigationPopExclusion`) keep their drags on every kind.
    @Test func keyRowNeverPages() {
        for kind: WorkspaceTab.Kind? in [.terminal, .agent, .browser, .simulator, nil] {
            for onBottomBar in [false, true] {
                #expect(!WorkspaceContentPaging.allows(kind: kind, onBottomBar: onBottomBar, inKeptRegion: true))
            }
        }
    }

    /// Only a terminal draws its bottom bar in its page (its key row and composer, marked in
    /// `PageBottomBar`); every other kind's bar is its row above the toolbar, which TabsKit measures.
    @Test func onlyTheTerminalDrawsItsBarInItsPage() {
        #expect(WorkspaceContentPaging.drawsBarInPage(.terminal))
        for kind: WorkspaceTab.Kind? in [.agent, .browser, .simulator, nil] {
            #expect(!WorkspaceContentPaging.drawsBarInPage(kind), "\(String(describing: kind))")
        }
    }

    /// The switches for the bar swipe's prototypes (Aziz, 2026-12-19), each with its default.
    @Test func barPagingSwitchesAreListed() throws {
        let interrupt = try #require(DevSwitches.named("tabs.interruptPaging"))
        #expect(interrupt.defaultValue == "on")
        #expect(Set(interrupt.options.map(\.value)) == ["on", "off"])
        let surface = try #require(DevSwitches.named("tabs.pagingSurface"))
        #expect(surface.defaultValue == "page")
        #expect(Set(surface.options.map(\.value)) == ["page", "bar"])
        let nav = try #require(DevSwitches.named("tabs.barNav"))
        #expect(nav.defaultValue == "scrub")
        #expect(Set(nav.options.map(\.value)) == ["scrub", "dots", "counter", "chevrons", "off"])
    }

    /// Settings > Developer > Switches lists it, on by default, with off as the strip-only path.
    @Test func devSwitchIsListedAndOnByDefault() throws {
        let entry = try #require(DevSwitches.named("tabs.contentPaging"))
        #expect(entry.key == "devswitch.tabs.contentPaging")
        #expect(entry.defaultValue == "on")
        #expect(Set(entry.options.map(\.value)) == ["on", "off"])
    }
}
#endif
