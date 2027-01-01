import CmuxNextRemoteViewSessions
import Foundation
@testable import CmuxNextRemoteView
import Testing

@Suite struct RemoteViewTabPolicyTests {
    private let policy = RemoteViewTabPolicy()

    @Test func onlyLoopbackHostsAreAcceptedIncludingReservedNames() {
        #expect(policy.isLoopback("mock"))
        #expect(policy.isLoopback("LOCALHOST"))
        #expect(policy.isLoopback("127.0.0.1"))
        #expect(policy.isLoopback("127.255.255.255"))
        #expect(!policy.isLoopback("127.0.0.01"))
        #expect(!policy.isLoopback("128.0.0.1"))
        #expect(!policy.isLoopback("localhost.example"))
    }

    @Test func remoteRecordsAndUnavailableBuildsNeverConnect() throws {
        let record = try #require(RemoteViewTabRecord(host: "local"))

        #expect(policy.decide(record: record, source: .remoteTree, paneAvailable: true) == .unavailable(.remoteRecord))
        #expect(policy.decide(record: record, source: .person, paneAvailable: false) == .unavailable(.notInThisBuild))
        #expect(policy.decide(record: record, source: .person, paneAvailable: true) == .connect(record))
    }

    @Test func invalidAndNonLoopbackRecordsExplainWhyTheyCannotOpen() throws {
        #expect(policy.decide(record: nil, source: .person, paneAvailable: true) == .unavailable(.invalidAddress))
        let record = try #require(RemoteViewTabRecord(host: "server-1"))
        #expect(policy.decide(record: record, source: .person, paneAvailable: true) == .unavailable(.notLoopback(host: "server-1")))
    }

    /// Open Desktop's native viewer: a Cloud machine's desktop record names only the machine and
    /// goes over the app's Cloud tunnel, so neither the loopback nor the private-network rule
    /// applies; a person's open connects, anything else asks first in view mode.
    @Test func aCloudDesktopRecordRoundTripsAndConnectsOnlyForAPerson() throws {
        let record = try #require(RemoteViewTabRecord(host: "vm-0dd1c008", target: .virtual, mode: .control, cloudDesktop: true))
        #expect(record.url.absoluteString == "cmux://remote-view?host=vm-0dd1c008&target=virtual&mode=control&via=cloud")
        #expect(RemoteViewTabRecord(url: record.url) == record)
        #expect(RemoteViewTabRecord(url: URL(string: "cmux://remote-view?host=vm-1&via=cloud&port=5901")) == nil, "a Cloud desktop names no port")
        #expect(RemoteViewTabRecord(host: "vm-1", vncPort: 5901, cloudDesktop: true) == nil)

        let rd = try #require(RemoteViewTabRecord(host: "vm-0dd1c008", target: .virtual, mode: .control, cloudDesktop: true, cloudRd: true))
        #expect(rd.url.absoluteString == "cmux://remote-view?host=vm-0dd1c008&target=virtual&mode=control&via=cloud-rd")
        #expect(RemoteViewTabRecord(url: rd.url) == rd)
        #expect(RemoteViewTabRecord(host: "vm-1", cloudRd: true) == nil, "cmux-rd is a Cloud desktop engine")
        #expect(policy.decide(record: rd, source: .person, paneAvailable: true) == .connect(rd))
        var rdView = rd
        rdView.mode = .view
        #expect(policy.decide(record: rd, source: .unconfirmed, paneAvailable: true) == .confirm(rdView), "an agent's open asks, view only")
        #expect(policy.decide(record: rd, source: .remoteTree, paneAvailable: true) == .unavailable(.remoteRecord))
        let hello = RemoteRdHello(user: "cmux", install: "test", token: String(repeating: "ab", count: 32))
        #expect(!String(describing: hello).contains("abab"), "a hello's description never shows its token")

        #expect(policy.decide(record: record, source: .person, paneAvailable: true) == .connect(record))
        var view = record
        view.mode = .view
        #expect(policy.decide(record: record, source: .unconfirmed, paneAvailable: true) == .confirm(view))
        #expect(policy.decide(record: record, source: .remoteTree, paneAvailable: true) == .unavailable(.remoteRecord))
    }

    /// A connecting card names the machine and says nothing more, on every path: the phase-1
    /// development note (loopback or a single-tenant overlay) stays on the consent card.
    @Test @MainActor func aConnectingCardSaysNothingButItsTitle() {
        let cloud = RemoteStateCard.spec(for: .connecting, host: "graceful-amber-owl", viaCloudTunnel: true)
        #expect(cloud.info == nil)
        #expect(cloud.title.contains("graceful-amber-owl"))
        #expect(cloud.detail == nil)
        let other = RemoteStateCard.spec(for: .connecting, host: "local")
        #expect(other.info == nil && other.detail == nil)
        // The consent card's caveats show on hover over its info circle, never as lines under its title.
        let consent = RemoteStateCard.spec(for: .waitingForConsent, host: "local")
        #expect(consent.detail == nil)
        #expect(consent.info?.contains(RemoteViewStrings.developmentOnly) == true)
    }

    /// A Cloud desktop that streamed and lost its path says "Reconnecting" while it connects
    /// again, and the next frame clears it; a first connect says "Connecting".
    @Test @MainActor func aLostCloudDesktopReadsReconnectingUntilItsNextFrame() {
        let reducer = RemotePaneReducer()
        var state = RemotePaneState(hostName: "graceful-amber-owl")
        state.viaCloudTunnel = true
        state = reducer.reduce(state, .status(RemoteViewStatus(path: .compatibility, state: .streaming)))
        state = reducer.reduce(state, .frameShown)
        #expect(state.hasFrame && !state.reconnecting)
        state = reducer.reduce(state, .status(RemoteViewStatus(path: .compatibility, state: .ended(.connectionLost))))
        state = reducer.reduce(state, .status(RemoteViewStatus(path: .compatibility, state: .connecting)))
        #expect(state.reconnecting)
        #expect(RemoteStateCard.spec(for: .connecting, host: "graceful-amber-owl", viaCloudTunnel: true, reconnecting: true).title
            == RemoteViewStrings.reconnectingTitle("graceful-amber-owl"))
        state = reducer.reduce(state, .status(RemoteViewStatus(path: .compatibility, state: .streaming)))
        state = reducer.reduce(state, .frameShown)
        #expect(!state.reconnecting, "the next frame clears it")
        #expect(RemoteStateCard.spec(for: .connecting, host: "graceful-amber-owl", viaCloudTunnel: true).title
            == RemoteViewStrings.connectingTitle("graceful-amber-owl"))
    }

    @Test func unconfirmedRecordsRequireConfirmationAndStartInViewMode() throws {
        let record = try #require(RemoteViewTabRecord(host: "local", mode: .control))
        let expected = try #require(RemoteViewTabRecord(host: "local", mode: .view))
        let decision = policy.decide(record: record, source: .unconfirmed, paneAvailable: true)

        #expect(decision == .confirm(expected))
    }

    /// Leo, 2026-11-16, on "Open chat-800dd580cab0487c" over two centered paragraphs: "is is a weirdly
    /// styled thing :(". The title is the name a person reads and the status is its own chip. Leo, 2026-11-16, on
    /// "Another action opened this tab. Nothing connects until you choose Connect.": "why even say all
    /// that? esp the second line." No sentence under them.
    @Test func connectionGateTitlesTheNameWithStatusApartAndOneLine() {
        let target = RemoteConnectionTarget(name: "Nightly desktop", status: "Running", region: "us-west", kind: .desktop, isLive: true)
        let text = RemoteViewUnavailableView.text(for: .confirmTarget(target))
        #expect(text.title == "Nightly desktop")
        #expect(text.status == "Running · us-west")
        #expect(text.live)
        #expect(text.detail == nil)
    }

    @Test func aMachineWithNoHumanNameIsACloudMachine() {
        for name in ["", "  "] {
            let text = RemoteViewUnavailableView.text(for: .confirmTarget(.desktop(name: name, status: nil, region: nil)))
            #expect(text.title == "Cloud machine")
            #expect(text.status == nil)
        }
    }

    @Test(arguments: RemoteConnectionTarget.Kind.allCases)
    func connectionGateHasNoSentenceForAnyTarget(_ kind: RemoteConnectionTarget.Kind) {
        for confirm in [true, false] {
            let target = RemoteConnectionTarget(name: "Studio", kind: kind, requiresConfirmation: confirm)
            let text = RemoteViewUnavailableView.text(for: .confirmTarget(target))
            #expect(text.title == "Studio")
            #expect(text.detail == nil, "how the tab opened is not the person's to act on")
            let connecting = RemoteViewUnavailableView.text(for: .connecting(target, reconnecting: false))
            #expect(connecting.title == "Studio" && connecting.detail == nil && connecting.spinner)
            #expect(connecting.spoken == RemoteViewStrings.connectingTitle("Studio"))
        }
    }
}
