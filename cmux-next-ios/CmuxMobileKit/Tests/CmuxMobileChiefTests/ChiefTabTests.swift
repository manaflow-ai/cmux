#if os(iOS)
import CmuxConversationCore
import CmuxConversationUI
import CmuxMobileAgentChat
import CmuxMobileDesign
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileChief

/// The Chief tab (Aziz, 2026-12-06: "home tab on iOS will turn into Chief and it will simply be a
/// single conversation of the main chief"): its root is the main Chief's conversation, so nothing
/// opens a second copy of it over itself, every other conversation goes over it, and its top toast
/// says one thing at a time.
@MainActor
@Suite struct ChiefTabTests {
    // MARK: Opening a conversation from the tab

    @Test func theMainChiefIsTheRootNeverASecondCopyOverIt() {
        #expect(ChiefTabStep.make(.chief(.mac), primary: .mac, cloudEnabled: false) == .root(focusesComposer: false))
        #expect(ChiefTabStep.make(.chiefComposing(.mac), primary: .mac, cloudEnabled: false) == .root(focusesComposer: true))
        // Once the Cloud Chief is the main one, it is the root and the Mac's Chief goes over it.
        #expect(ChiefTabStep.make(.chief(.cloud), primary: .cloud, cloudEnabled: true) == .root(focusesComposer: false))
        #expect(ChiefTabStep.make(.chief(.mac), primary: .cloud, cloudEnabled: true) == .chief(ChiefRoute(place: .mac)))
        #expect(ChiefTabStep.make(.chiefComposing(.mac), primary: .cloud, cloudEnabled: true)
            == .chief(ChiefRoute(focusesComposer: true, place: .mac)))
    }

    @Test func everyOtherConversationGoesOverTheRoot() {
        let other = MacConversationRoute(conversationID: "conv-builder", chief: "agent_builder", title: "Builder")
        #expect(ChiefTabStep.make(.mac(other), primary: .mac, cloudEnabled: false) == .mac(other))
        let agent = AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude")
        #expect(ChiefTabStep.make(.agent(agent), primary: .mac, cloudEnabled: false) == .agent(agent))
        // A Cloud conversation opens only while Cloud is on the iPhone (CloudGate).
        let cloud = CloudConversationRoute(conversationID: "conv-team", title: "Team", chief: nil)
        #expect(ChiefTabStep.make(.cloud(cloud), primary: .mac, cloudEnabled: false) == ChiefTabStep.none)
        #expect(ChiefTabStep.make(.cloud(cloud), primary: .mac, cloudEnabled: true) == .cloud(cloud))
    }

    // MARK: Notifications and links

    @Test func aNotificationAboutTheMainChiefOpensTheRoot() {
        let feed = MacHomeFeed()
        feed.seedNewMessageRows(macID: "mac-1", macChief: "conv-mac-chief")
        // None named, the main Chief's own row, or one that is gone: the root, nothing pushed.
        #expect(NavigationPath(chiefConversation: nil, feed: feed).isEmpty)
        #expect(NavigationPath(chiefConversation: "conv-mac-chief", feed: feed).isEmpty)
        #expect(NavigationPath(chiefConversation: "conv-gone", feed: feed).isEmpty)
    }

    @Test func aNotificationAboutAnotherChiefOpensItOverTheRoot() {
        let feed = MacHomeFeed()
        feed.seedNewMessageRows(macID: "mac-1", macChief: "conv-mac-chief")
        #expect(NavigationPath(chiefConversation: "conv-builder", feed: feed).count == 1)
        #expect(NavigationPath(chiefConversation: "conv-infra", feed: feed).count == 1)
    }

    @Test func theDemosMacChiefRowIsTheConversationItsMockChiefOpens() {
        // New Message's demo seeds the Mac's rows before or after its mock Chief opens. Either way the
        // Chief row is the mock's own conversation, so it stays the main Chief once the session has its id.
        let feed = MacHomeFeed()
        feed.seedNewMessageRows(macID: "mac-1")
        #expect(feed.macChiefID == ChiefMockBackend.conversationID)
        #expect(feed.rows?.contains { $0.id == ChiefMockBackend.conversationID && $0.kind == .chief } == true)
        #expect(NavigationPath(chiefConversation: ChiefMockBackend.conversationID, feed: feed).isEmpty)
    }

    // MARK: The top toast

    @Test func theToastSaysOneThingMostPressingFirst() {
        // The link to the Mac ("Offline", "Reconnecting…", pairing) speaks first: what Workspaces shows.
        #expect(ChiefNotice.make(link: true, noMac: true, unavailable: "Not started", retrying: false, canRetry: true) == .link)
        // No Mac on the team: connect one.
        #expect(ChiefNotice.make(link: false, noMac: true, unavailable: "Not started", retrying: false, canRetry: true) == .noMac)
        // A linked Mac whose Chief did not start: why, with Try Again while it can be tried.
        #expect(ChiefNotice.make(link: false, noMac: false, unavailable: "Not started", retrying: false, canRetry: true)
            == .unavailable(reason: "Not started", retrying: false, canRetry: true))
        // While a Try Again runs: its spinner, no second Try Again.
        #expect(ChiefNotice.make(link: false, noMac: false, unavailable: "Not started", retrying: true, canRetry: true)
            == .unavailable(reason: "Not started", retrying: true, canRetry: false))
        // Chief answers: no toast.
        #expect(ChiefNotice.make(link: false, noMac: false, unavailable: nil, retrying: false, canRetry: true) == nil)
    }

    // MARK: The header on the bar's row

    @Test func theHeaderSitsOnTheNavigationBarsRow() {
        // iPhone 17 Pro: the status bar ends at 62, the bar at 116: the header rises a bar's height.
        #expect(ChiefConversationContainer.barLift(shownTop: 116, windowTop: 62) == 54)
        // On iPad the floating root tabs occupy their own row above the navigation bar.
        #expect(ChiefConversationContainer.barLift(shownTop: 144, windowTop: 32, navigationTop: 90) == 54)
        #expect(ChiefConversationContainer.barLift(shownTop: 86, windowTop: 32, navigationTop: 32) == 54)
        #expect(ChiefConversationContainer.barLift(shownTop: 86, windowTop: 32, navigationTop: 100) == 0)
        // No bar (hidden): it stays.
        #expect(ChiefConversationContainer.barLift(shownTop: 62, windowTop: 62) == 0)
        #expect(ChiefConversationContainer.barLift(shownTop: 20, windowTop: 62) == 0)
    }

    // MARK: The message box over the tab bar

    @Test func theRootsMessageBoxRestsAboveTheTabBar() {
        // The field rests 6 pt below the safe area's edge, as Messages' does over the home indicator.
        #expect(ConversationViewController.restingFieldDrop == 6)
        // iPhone 16e, measured on the fleet: the bar's top 83 pt over the bottom and a safe area of 83
        // (the field sat 2 pt into the bar): its 6 pt drop and the 8 pt gap.
        let bar = CGRect(x: 0, y: 761, width: 390, height: 83)
        #expect(ChiefConversationContainer.tabBarInset(viewHeight: 844, barFrame: bar, safeBottom: 83) == 14)
        // A safe area 4 pt short of the bar: those too.
        #expect(ChiefConversationContainer.tabBarInset(viewHeight: 844, barFrame: bar, safeBottom: 79) == 18)
        // A safe area that already clears the bar: nothing more.
        #expect(ChiefConversationContainer.tabBarInset(viewHeight: 844, barFrame: bar, safeBottom: 100) == 0)
        // The bar moved off the bottom (hidden): nothing.
        #expect(ChiefConversationContainer.tabBarInset(viewHeight: 844, barFrame: bar.offsetBy(dx: 0, dy: 83), safeBottom: 34) == 0)
        // Sliding off (half way): measured from its top, as before.
        #expect(ChiefConversationContainer.tabBarInset(viewHeight: 844, barFrame: bar.offsetBy(dx: 0, dy: 40), safeBottom: 34) == 23)
        // iPhone 17 Pro Max: the same bar along a taller, wider bottom.
        #expect(ChiefConversationContainer.tabBarInset(viewHeight: 956, barFrame: CGRect(x: 0, y: 873, width: 440, height: 83),
                                                       safeBottom: 83) == 14)
    }

    /// Only a bar along the bottom edge lifts the message box. iPhone Duo's displays put the tabs
    /// in a side bar, and a wide display may put them in a bar across the top: taken for a bottom
    /// bar, the window's whole height went into the bottom safe area, and the message box sat
    /// above the window's top edge (cover display, 466 x 678 pt: a side bar from the top, an
    /// inset of 692, the keyboard guide at -14).
    @Test func onlyABarAlongTheBottomLiftsTheMessageBox() {
        // A side bar from the window's top down its trailing edge.
        #expect(ChiefConversationContainer.tabBarInset(viewHeight: 678, barFrame: CGRect(x: 394, y: 0, width: 72, height: 678),
                                                       safeBottom: 0) == 0)
        // A side bar along the leading edge, inside the safe area.
        #expect(ChiefConversationContainer.tabBarInset(viewHeight: 678, barFrame: CGRect(x: 0, y: 59, width: 72, height: 585),
                                                       safeBottom: 34) == 0)
        // A bar across the top of a wide display.
        #expect(ChiefConversationContainer.tabBarInset(viewHeight: 830, barFrame: CGRect(x: 0, y: 24, width: 1190, height: 50),
                                                       safeBottom: 20) == 0)
        // A bar along the bottom of the same display still lifts it: its height less the safe area, the drop and the gap.
        #expect(ChiefConversationContainer.tabBarInset(viewHeight: 830, barFrame: CGRect(x: 0, y: 760, width: 1190, height: 70),
                                                       safeBottom: 20) == 64)
    }

    // MARK: The header

    @Test func theRootsLeadingCircleOpensTheTeamDrawer() {
        let teams = ChiefRootChrome.teamsButton
        #expect(teams.symbol == "line.3.horizontal")
        #expect(teams.accessibilityIdentifier == "chief.teams")
    }

    /// Aziz, 2026-12-22: "just make teams switch hidden in chief". With the team menu (no drawer) the
    /// root has no leading circle; with the old drawer it keeps ≡.
    @Test func theRootHasNoLeadingCircleWithoutTheTeamDrawer() {
        let session = ChiefSession(backend: ChiefOfflineBackend())
        defer { session.store.stop() }
        let menu = ChiefRootChrome(openTeams: nil, menu: { [] }, notice: { nil })
        #expect(ChiefConversationScreen(session: session, root: menu).options.header.leading == nil)
        let drawer = ChiefRootChrome(openTeams: {}, menu: { [] }, notice: { nil })
        #expect(ChiefConversationScreen(session: session, root: drawer).options.header.leading?.symbol == "line.3.horizontal")
    }

    /// Before its Mac answers (offline, Chief not started, nothing kept), the root's header still
    /// names Chief with its avatar: the store has no conversation info then.
    @Test func theRootsHeaderNamesChiefBeforeItsMacAnswers() {
        let session = ChiefSession(backend: ChiefOfflineBackend(reason: ChiefDaemonBackend.notStarted))
        let root = ChiefRootChrome(openTeams: {}, menu: { [] }, notice: { nil })
        let placeholder = ChiefConversationScreen(session: session, root: root).options.header.placeholder
        #expect(placeholder?.title == ChiefIdentity.standard.title)
        #expect(placeholder?.participants.contains { !$0.isMe && $0.initials == ChiefIdentity.defaultAvatar } == true)
        // A pushed Chief keeps the store's own header.
        #expect(ChiefConversationScreen(session: session).options.header.placeholder == nil)
    }
}
#endif
