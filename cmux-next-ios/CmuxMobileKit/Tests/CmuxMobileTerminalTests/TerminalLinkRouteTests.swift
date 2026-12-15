import Foundation
import Testing
@testable import CmuxMobileTerminal

/// A link opened from a terminal on the iPhone: a tap opens a web link where it can be
/// reached (a public page on the iPhone, where Safari's passkeys work; a page only the Mac
/// reaches in a browser tab beside the terminal). The selection's Open Link opens any link
/// in that browser tab, the in-app browser, as the Mac's Cmd-click does.
@Suite struct TerminalLinkRouteTests {
    let github = URL(string: "https://github.com/login") ?? URL(fileURLWithPath: "/")
    let devServer = URL(string: "http://localhost:3000/") ?? URL(fileURLWithPath: "/")
    let file = URL(fileURLWithPath: "/Users/me/project/README.md")
    let withMac = TerminalLinkRoute(opensOnMac: true)
    let noMac = TerminalLinkRoute(opensOnMac: false)

    @Test func aTappedPublicLinkOpensOnThePhoneEvenWhenTheMacCouldOpenIt() {
        #expect(withMac.destination(for: github, reach: .phone, action: .tap) == .phone(github))
        #expect(noMac.destination(for: github, reach: .phone, action: .tap) == .phone(github))
    }

    @Test func aTappedLinkOnlyTheMacReachesOpensInTheBrowserTab() {
        #expect(withMac.destination(for: devServer, reach: .mac, action: .tap) == .browserTab(devServer))
        // No Mac to open it on: the phone tries, never nothing.
        #expect(noMac.destination(for: devServer, reach: .mac, action: .tap) == .phone(devServer))
    }

    @Test func openLinkOpensTheInAppBrowserTabForEveryLink() {
        #expect(withMac.destination(for: github, reach: .phone, action: .openLink) == .browserTab(github))
        #expect(withMac.destination(for: devServer, reach: .mac, action: .openLink) == .browserTab(devServer))
        #expect(withMac.destination(for: file, reach: .macFile, action: .openLink) == .browserTab(file))
        // Without a Mac: a Safari view on the phone; a file has nowhere to open.
        #expect(noMac.destination(for: github, reach: .phone, action: .openLink) == .phone(github))
        #expect(noMac.destination(for: file, reach: .macFile, action: .openLink) == TerminalLinkDestination.none)
    }

    @Test func openInSafariOpensSafari() {
        #expect(withMac.destination(for: github, reach: .phone, action: .openInSafari) == .systemBrowser(github))
        #expect(withMac.destination(for: file, reach: .macFile, action: .openInSafari) == TerminalLinkDestination.none)
    }

    @Test func theMenuOffersOpenLinkSafariForPublicPagesAndCopyLinkAlways() {
        #expect(withMac.menu(for: github, reach: .phone) == [.openLink, .copyLink, .openInSafari])
        // Safari on the phone can't reach the Mac's localhost.
        #expect(withMac.menu(for: devServer, reach: .mac) == [.openLink, .copyLink])
        #expect(withMac.menu(for: file, reach: .macFile) == [.openLink, .copyLink])
        // A file with no Mac to open it: only its path to copy.
        #expect(noMac.menu(for: file, reach: .macFile) == [.copyLink])
        #expect(noMac.menu(for: github, reach: .phone) == [.openLink, .copyLink, .openInSafari])
    }

    @Test func onlyPagesAndFilesOpen() throws {
        // The terminal's text comes from the Mac: no other scheme runs from it.
        let script = try #require(URL(string: "javascript:alert(1)"))
        for action in [TerminalLinkAction.tap, .openLink, .openInSafari] {
            #expect(withMac.destination(for: script, reach: .notWeb, action: action) == TerminalLinkDestination.none, "\(action)")
        }
        #expect(withMac.menu(for: script, reach: .notWeb).isEmpty)
    }
}
