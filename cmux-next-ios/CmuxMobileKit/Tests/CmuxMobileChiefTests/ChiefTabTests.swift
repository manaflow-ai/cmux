#if os(iOS)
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

    // MARK: The header

    @Test func theRootsLeadingCircleOpensTheTeamDrawer() {
        let teams = ChiefRootChrome.teamsButton
        #expect(teams.symbol == "line.3.horizontal")
        #expect(teams.accessibilityIdentifier == "chief.teams")
    }
}
#endif
