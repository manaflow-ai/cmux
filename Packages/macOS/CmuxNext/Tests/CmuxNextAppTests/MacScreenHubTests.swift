import AppKit
import CmuxNextDevices
@testable import CmuxNextMacScreen
import CmuxNextServer
import CmuxNextSettings
import CmuxNextWakeups
import CmuxScreenKit
import CmuxNextTestSupport
import CryptoKit
import Foundation
import Testing
import CmuxNextWakeupsTestSupport

// Mac Screen with the device hub (docs/device-hub/PROTOCOL.md): device
// records, the viewer's cards per hub state and error code, View Only
// gating, the approval prompt's answers, the access pickers, the viewer's
// request flow and the pushes Mac Screen routes, and Settings > Devices'
// history and relay drafts.

/// Software keys: tests only (the app's keys are in the Secure Enclave).
nonisolated private struct TestDeviceKeys: DeviceKeyMaterial {
    let signing = P256.Signing.PrivateKey()
    let agreement = P256.KeyAgreement.PrivateKey()
    var signingPublicKey: P256.Signing.PublicKey { signing.publicKey }
    var agreementPublicKey: P256.KeyAgreement.PublicKey { agreement.publicKey }
    func signature(for message: Data) throws -> P256.Signing.ECDSASignature { try signing.signature(for: message) }
    func open(_ ciphertext: Data, encapsulatedKey: Data, info: Data) throws -> Data {
        var recipient = try HPKE.Recipient(privateKey: agreement, ciphersuite: RelaySealing.ciphersuite, info: info,
                                           encapsulatedKey: encapsulatedKey)
        return try recipient.open(ciphertext)
    }
}

/// Calls in order (a class: actor-isolated closures cannot capture a mutable local).
@MainActor
private final class CallLog {
    var items: [String] = []
}

private let hostID = "0b6c1a2e-3d4f-4a5b-8c9d-aabbccddeeff"

nonisolated private final class MachineDevicesURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body = url.path == "/v1/auth/stack"
            ? #"{"session":"hub-session","userId":"u","expiresAt":4102444800000}"#
            : request.value(forHTTPHeaderField: "X-Test-Devices") ?? #"{"devices":[]}"#
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
private func testHub() -> DeviceHub {
    let identity = DeviceIdentity(deviceID: UUID(), keys: TestDeviceKeys())
    let client = DeviceHubClient(baseURL: URL(string: "https://hub.invalid")!, identity: identity,
                                 tokens: DeviceHubAccountToken { throw DeviceHubError.notSignedIn })
    return DeviceHub(client: client, secrets: MemoryRelaySecretStore(), deviceName: "Test Mac")
}

private func ticket(_ id: String = "s1", role: SessionTicket.Role = .viewer, scope: SessionScope = .full,
                    peer: String = hostID, ownerKind: String? = nil) -> SessionTicket {
    SessionTicket(sessionId: id, ticket: "a.b.c", signalURL: URL(string: "wss://hub.invalid/v1/sessions/\(id)/ws")!, ice: [],
                  peer: .init(id: peer, name: "Studio", signingKey: "key"), role: role, scope: scope, ownerKind: ownerKind)
}

/// A signaling that is never opened.
nonisolated private final class IdleSignaling: ScreenSignaling, @unchecked Sendable {
    func messages() -> AsyncThrowingStream<ScreenSignal, any Error> { AsyncThrowingStream { $0.finish() } }
    func send(_ signal: ScreenSignal) async throws {}
    func iceServers() async throws -> [ICEServerConfig] { [] }
    func close() {}
    var endsSessionOnClose: Bool { true }
}

struct MacScreenDeviceRecordTests {
    @Test func deviceRecordsRoundTripAndKeepTheLinkRecord() throws {
        let record = MacScreenRecord(deviceID: hostID.uppercased())
        #expect(record.deviceID == hostID)
        #expect(record.url.absoluteString == "cmux://mac-screen?device=\(hostID)")
        #expect(try #require(MacScreenRecord(url: record.url)) == record)
        // `mac=` (link pairing, DEV builds) still opens its Mac.
        let mac = UUID()
        #expect(MacScreenRecord(url: URL(string: "cmux://mac-screen?mac=\(mac.uuidString)")!)?.macID == mac)
        // A device wins over a Mac; a malformed device opens the home page.
        let both = try #require(MacScreenRecord(url: URL(string: "cmux://mac-screen?mac=\(mac.uuidString)&device=\(hostID)")!))
        #expect(both.deviceID == hostID && both.macID == nil)
        let malformed = try #require(MacScreenRecord(url: URL(string: "cmux://mac-screen?device=not-a-device")!))
        #expect(malformed.isHome)
    }

    @MainActor
    @Test func routesNameTheDeviceAndNothingElse() throws {
        let record = MacScreenRecord(deviceID: hostID)
        let route = MacScreenPages.route(of: record)
        #expect(route == "device:\(hostID)")
        #expect(MacScreenPages.record(route: route) == record)
        #expect(MacScreenPages.record(route: "device:nope") == nil)
        #expect(MacScreenPages.route(of: MacScreenRecord(macID: nil)) == "home")
    }

    @MainActor
    @Test func screenRecordsRequireDeviceIDsInsteadOfMachineNames() async throws {
        let deviceID = "6f1c2a4e-0d3b-4c5a-9e7f-112233445566"
        let devicesBody = #"{"devices":[{"id":"6f1c2a4e-0d3b-4c5a-9e7f-112233445566","name":"Test Studio","platform":"macos","online":true}]}"#
        let identity = DeviceIdentity(deviceID: UUID(), keys: TestDeviceKeys())
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MachineDevicesURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Devices": devicesBody]
        let client = DeviceHubClient(baseURL: URL(string: "https://hub.invalid")!, identity: identity,
                                     tokens: DeviceHubAccountToken { "stack-token" },
                                     session: URLSession(configuration: configuration))
        let hub = DeviceHub(client: client, secrets: MemoryRelaySecretStore(), deviceName: "Test Mac")
        await hub.refreshDevices()

        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        #expect(pages.record(forDevice: deviceID.uppercased()) == MacScreenRecord(deviceID: deviceID))
        pages.hub = hub
        #expect(pages.record(forDevice: deviceID) == MacScreenRecord(deviceID: deviceID))
        #expect(pages.record(forDevice: "joined:\(deviceID)").isHome)
        #expect(pages.record(forDevice: "Test Studio").isHome)
        #expect(pages.record(forDevice: "missing-machine").isHome)
        #expect(pages.pendingScopes.isEmpty)
        let requested = pages.record(forDevice: deviceID, requesting: .view)
        // Automation/restoration does not consume a person's pending connection choice.
        pages.prepare("restored", record: requested, byPerson: false)
        _ = pages.makeView(for: "restored")
        #expect(pages.tab("restored")?.pane?.model.hub?.resumeScope == nil)
        pages.prepare("view", record: requested, byPerson: true)
        _ = pages.makeView(for: "view")
        #expect(pages.tab("view")?.pane?.model.hub?.resumeScope == .view)
        #expect(pages.pendingScopes.isEmpty)
        pages.tabClosed("restored")
        pages.tabClosed("view")
        pages.hub = nil
    }

    @MainActor
    @Test func explicitDeviceRecordNormalizesUUIDAndCarriesRequestedScope() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-record-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        let record = pages.record(forDevice: hostID.uppercased(), requesting: .view)

        #expect(record == MacScreenRecord(deviceID: hostID))
        #expect(pages.pendingScopes[hostID] == .view)
        #expect(pages.record(forDevice: "Studio", requesting: .full).isHome)
        #expect(pages.pendingScopes[hostID] == .view)
    }

    /// `macScreen.open --autoconnect` into a tab that is not selected asks the hub at once,
    /// not when the tab is first shown; a tab opened without a scope still waits.
    @MainActor
    @Test func anAutoconnectIntoABackgroundTabAsksTheHubBeforeItIsShown() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-bg-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        pages.prepare("background", record: pages.record(forDevice: hostID, requesting: .view), byPerson: true)
        pages.connectInBackground("background")
        let viewer = try #require(pages.tab("background")?.pane?.model.hub)
        // No hub in this test: the request ran, so it was refused as signed out rather than left idle.
        #expect(viewer.phase == .refused(.notSignedIn, requested: .view))
        #expect(viewer.resumeScope == nil)

        pages.prepare("waiting", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        pages.connectInBackground("waiting")
        #expect(pages.tab("waiting") == nil)
        pages.tabClosed("background")
        pages.tabClosed("waiting")
    }
}

@MainActor
struct MacScreenHubCardTests {
    @Test func everyHubStateHasItsCard() {
        #expect(MacScreenPaneModel.hubCard(.idle) == .hubConnect)
        #expect(MacScreenPaneModel.hubCard(.requesting(.view)) == .hubRequesting(.view))
        #expect(MacScreenPaneModel.hubCard(.approved(sessionID: "s", scope: .full)) == .hubRequesting(.full))
        #expect(MacScreenPaneModel.hubCard(.waitingForApproval(sessionID: "s", scope: .full)) == .hubWaiting(.full))
        #expect(MacScreenPaneModel.hubCard(.streaming(sessionID: "s", scope: .full)) == nil)
        #expect(MacScreenPaneModel.hubCard(.declined(.view)) == .hubDeclined(.view))
        #expect(MacScreenPaneModel.hubCard(.refused(.hostOffline, requested: .full)) == .hubRefused(.hostOffline, requested: .full))
        #expect(MacScreenPaneModel.hubCard(.revoked(reason: "permission_revoked")) == .hubRevoked(.permissionRevoked))
        #expect(MacScreenPaneModel.hubCard(.ended(reason: "sharing_off")) == .hubEnded(.sharingOff))
    }

    @Test func refusalsFollowTheProtocolsCodes() {
        func refusal(_ code: String, status: Int = 403) -> MacScreenHubRefusal {
            MacScreenHubRefusal(.server(status: status, code: DeviceHubError.Code(code), message: ""))
        }
        #expect(refusal("permission_none") == .permissionNone)
        #expect(refusal("scope_exceeds_permission") == .scopeExceeds)
        #expect(refusal("host_offline", status: 409) == .hostOffline)
        #expect(refusal("not_shared") == .notShared)
        #expect(refusal("not_found", status: 404) == .notFound)
        #expect(refusal("internal", status: 500) == .other(reason: "internal"))
        #expect(MacScreenHubRefusal(.notSignedIn) == .notSignedIn)
        #expect(MacScreenHubRefusal(.transport("offline")) == .other(reason: "offline"))
    }

    /// A refusal with no card of its own keeps the hub's words (Leo, on a gate audit: a refusal
    /// names its reason); the card says them, and the generic text is left for a refusal with none.
    @Test func anUnknownRefusalKeepsTheHubsReason() {
        let rateLimited = MacScreenHubRefusal(.server(status: 429, code: .rateLimited, message: "too many requests; wait a minute"))
        #expect(rateLimited == .other(reason: "too many requests; wait a minute"))
        #expect(MacScreenHubRefusal(.server(status: 403, code: DeviceHubError.Code("new_code"), message: " ")) == .other(reason: "new_code"))
        #expect(MacScreenHubRefusal(.http(status: 502)) == .other(reason: "HTTP 502"))
        #expect(MacScreenHubRefusal(.decoding("missing session")) == .other(reason: "missing session"))
        #expect(MacScreenHubRefusal(.transport("")) == .other(reason: nil))
        #expect(rateLimited.canRetry)

        let said = MacScreenCardView.refusedBody(rateLimited, host: "Studio")
        #expect(said == String(format: L.t("macScreen.hub.otherBodyReason", "The device hub could not start the session: %@"),
                               "too many requests; wait a minute"))
        #expect(said.contains("too many requests; wait a minute"))
        #expect(MacScreenCardView.refusedBody(.other(reason: nil), host: "Studio")
            == L.t("macScreen.hub.otherBody", "The device hub could not start the session."))
        // A known code keeps its own step.
        #expect(MacScreenCardView.refusedBody(.notFound, host: "Studio")
            == L.t("macScreen.hub.notFoundBody", "This device was removed from your devices."))
        #expect(MacScreenCardView.refusedTitle(rateLimited, host: "Studio") == L.t("macScreen.card.failedTitle", "Couldn’t connect"))
        // A Linux desktop has no cmux app or Settings: its not-shared step names its screen host.
        #expect(MacScreenCardView.refusedBody(.notShared, host: "lane", platform: .linux).contains("linux-host share on"))
        // Zero touch (Z7): offline asks nothing of the other machine, on every platform.
        let waits = L.t("macScreen.hub.offlineBodyWaits", "Its screen shows here as soon as it is back online.")
        for platform in [DevicePlatform.linux, .macos, nil] {
            #expect(MacScreenCardView.refusedBody(.hostOffline, host: "Studio", platform: platform) == waits)
        }
    }

    @Test func endReasonsReadTheProtocolsAuthoritativeReasons() {
        #expect(MacScreenEndReason("permission_revoked") == .permissionRevoked)
        #expect(MacScreenEndReason("permission_changed") == .permissionRevoked)
        #expect(MacScreenEndReason("device_removed:viewer") == .viewerRemoved)
        #expect(MacScreenEndReason("device_removed:host") == .hostRemoved)
        #expect(MacScreenEndReason("device_removed") == .deviceRemoved)
        #expect(MacScreenEndReason("sharing_off") == .sharingOff)
        #expect(MacScreenEndReason("host_stopped") == .hostStopped)
        #expect(MacScreenEndReason("viewer_disconnected") == .viewerDisconnected)
        #expect(MacScreenEndReason("signed_out") == .signedOut)
        #expect(MacScreenEndReason("peer_offline") == .peerOffline)
        #expect(MacScreenEndReason("failed") == .failed)
        #expect(MacScreenEndReason("expired") == .expired)
        #expect(MacScreenEndReason("approve_failed") == .approveFailed)
        #expect(MacScreenEndReason("approve_failed:relay") == .approveFailed)
        #expect(MacScreenPages.hubReason(.revoked(reason: "approve_failed:relay")) == "approve_failed:relay")
        #expect(MacScreenPages.hubReason(.ended(reason: "bye")) == "bye")
        #expect(MacScreenPages.hubReason(.idle) == nil)
        #expect(MacScreenEndReason.approveFailed.text(host: "Mac mini 2").contains("Mac mini 2"))
        #expect(MacScreenEndReason("bye") == .other)
        #expect(MacScreenEndReason(nil) == .other)
        #expect(MacScreenHubReason.hostStopped.rawValue == "host_stopped")
        #expect(MacScreenHubReason.viewerDisconnected.rawValue == "viewer_disconnected")
        #expect(MacScreenHubReason.signedOut.rawValue == "signed_out")
    }

    /// The viewer's card names the host device; "This Mac" is only ever the viewer itself.
    @Test func endTextsNameTheHost() {
        for reason: MacScreenEndReason in [.permissionRevoked, .hostRemoved, .sharingOff, .hostStopped, .peerOffline] {
            #expect(reason.text(host: "Mac mini 2").contains("Mac mini 2"))
        }
        #expect(MacScreenEndReason.hostStopped.text(host: "Mac mini 2") != MacScreenEndReason.other.text(host: "Mac mini 2"))
        #expect(MacScreenEndReason.permissionRevoked.removesAccess && MacScreenEndReason.viewerRemoved.removesAccess)
        #expect(!MacScreenEndReason.hostStopped.removesAccess && !MacScreenEndReason.sharingOff.removesAccess)
    }

    /// A failed stream says why: a relay's refusal or unreachability, a relay-only path, or the host by name.
    @Test func failedCardsSayWhy() {
        let refused = ICECandidateError(code: 401, url: "turn:relay.example:3478", text: "Unauthorized")
        let unreachable = ICECandidateError(code: 701, url: "turns:relay.example:5349", text: "")
        let generic = MacScreenPaneModel.failedDetail(relayErrors: [], relayOnly: false, hubTab: true, name: "Mac mini 2")
        // This Mac lost its own link to the hub: the card says so, not that the host is away.
        let ownLink = MacScreenPaneModel.failedDetail(relayErrors: [], relayOnly: false, hubTab: true, name: "Mac mini 2", hubOnline: false)
        #expect(ownLink != generic && !ownLink.contains("Mac mini 2"))
        #expect(generic.contains("Mac mini 2"))
        let refusedText = MacScreenPaneModel.failedDetail(relayErrors: [unreachable, refused], relayOnly: false, hubTab: true, name: "M")
        let unreachableText = MacScreenPaneModel.failedDetail(relayErrors: [unreachable], relayOnly: true, hubTab: true, name: "M")
        let relayOnly = MacScreenPaneModel.failedDetail(relayErrors: [], relayOnly: true, hubTab: true, name: "M")
        #expect(Set([generic, refusedText, unreachableText, relayOnly]).count == 4)
        #expect(ICERelayCheck.outcome([refused, unreachable]) == .refusedCredentials)
        #expect(ICERelayCheck.outcome([unreachable]) == .unreachable)
        // No relay address and no 401 before the deadline: the relay can't be reached.
        #expect(ICERelayCheck.outcome([]) == .unreachable)
        #expect(!ICECandidateError(code: 701, url: "stun:stun.example:3478", text: "").isTURN)
    }

    /// A device tab shows the stream's controls only while a session streams.
    @Test func deviceTabsShowStreamControlsOnlyWhileStreaming() {
        let viewer = MacScreenHubViewer(deviceID: hostID) { nil }
        let pane = MacScreenPane(hubDevice: viewer, name: "Studio", preferences: ScreenPreferences(), viewerLook: .current)
        #expect(pane.model.card == .hubConnect)
        #expect(!pane.model.showsStreamControls)
        viewer.phase = .streaming(sessionID: "s1", scope: .full)
        #expect(pane.model.showsStreamControls)
        #expect(pane.model.card != .hubConnect)
        pane.close()
    }
}

/// View Only sessions: the picture streams, nothing is sent.
@MainActor
struct MacScreenViewOnlyTests {
    @Test func aViewOnlyScreenTakesNoInput() {
        #expect(MacScreenPaneView.takesInput(gate: .open, card: nil, hasFrame: true, sessionConnected: true))
        #expect(!MacScreenPaneView.takesInput(gate: .open, card: nil, viewOnly: true,
                                              hasFrame: true, sessionConnected: true))
    }

    @Test func theSessionsScopeDecidesViewOnly() {
        let viewer = MacScreenHubViewer(deviceID: hostID) { nil }
        let pane = MacScreenPane(hubDevice: viewer, name: "Studio", preferences: ScreenPreferences(), viewerLook: .current)
        #expect(!pane.model.viewOnly)
        viewer.phase = .streaming(sessionID: "s1", scope: .view)
        #expect(pane.model.viewOnly)
        pane.view.syncInputGate()
        #expect(!pane.view.input.controlMode)
        #expect(!pane.view.input.acceptsPointer)
        viewer.phase = .streaming(sessionID: "s2", scope: .full)
        #expect(!pane.model.viewOnly)
        pane.close()
    }
}

struct MacScreenApprovalChoiceTests {
    private func answer(_ choice: MacScreenApprovalChoice, _ requested: SessionScope) -> String {
        let answer = choice.answer(requested: requested)
        return "\(answer.decision.rawValue)/\(answer.scope.rawValue)/\(answer.thenPermission?.rawValue ?? "-")"
    }

    @Test func eachButtonTellsTheHubTheRightDecisionAndScope() {
        #expect(answer(.deny, .full) == "deny/full/-")
        #expect(answer(.once, .view) == "once/view/-")
        #expect(answer(.once, .full) == "once/full/-")
        // Always Allow View Only lowers a Full request to a View session and permission.
        #expect(answer(.alwaysView, .full) == "always/view/-")
        #expect(answer(.alwaysView, .view) == "always/view/-")
        #expect(answer(.alwaysFull, .full) == "always/full/-")
        // A decision never raises the scope: a View request stays View, then the permission becomes Full.
        #expect(answer(.alwaysFull, .view) == "always/view/full")
    }
}

struct MacScreenAccessTests {
    @Test func pickerValuesAreTheProtocolsScopes() {
        #expect(MacScreenAccess.all.map(\.value) == ["none", "ask", "view", "full"])
        for access in MacScreenAccess.all {
            #expect(MacScreenAccess(value: access.value) == access)
            #expect(!access.title.isEmpty)
        }
        #expect(MacScreenAccess(value: "admin") == nil)
    }

    @Test func whatEachAccessGrantsWithoutAPrompt() {
        #expect(!MacScreenAccess(.none).grants(.view))
        #expect(!MacScreenAccess(.ask).grants(.view))
        #expect(MacScreenAccess(.view).grants(.view))
        #expect(!MacScreenAccess(.view).grants(.full))
        #expect(MacScreenAccess(.full).grants(.full))
    }
}

@MainActor
struct MacScreenHubViewerTests {
    @Test func requestAnswersMoveThePhase() {
        let viewer = MacScreenHubViewer(deviceID: hostID) { nil }
        viewer.phase = .requesting(.full)
        #expect(viewer.hubApproval == nil)
        viewer.requestAnswered(.success(HubSession(id: "s1", state: .pending, scope: .full, hubApproval: "requested")),
                               scope: .full, hub: nil)
        #expect(viewer.phase == .waitingForApproval(sessionID: "s1", scope: .full))
        #expect(viewer.hubApproval == "requested")
        viewer.phase = .requesting(.view)
        viewer.requestAnswered(.success(HubSession(id: "s2", state: .approved, scope: .view, hubApproval: "permission")),
                               scope: .view, hub: nil)
        #expect(viewer.phase == .approved(sessionID: "s2", scope: .view))
        // A stored permission approved it: mac-screens' hub_approval reads `permission`.
        #expect(viewer.hubApproval == "permission")
        viewer.phase = .requesting(.full)
        viewer.requestAnswered(.failure(.server(status: 403, code: .permissionNone, message: "")), scope: .full, hub: nil)
        #expect(viewer.phase == .refused(.permissionNone, requested: .full))
        // A refused request was not approved by anything.
        #expect(viewer.hubApproval == nil)
    }

    /// A ticket can arrive before the request's answer: the answer then changes nothing.
    @Test func anAnswerAfterTheTicketIsIgnored() {
        let viewer = MacScreenHubViewer(deviceID: hostID) { nil }
        viewer.phase = .streaming(sessionID: "s1", scope: .full)
        viewer.requestAnswered(.success(HubSession(id: "s1", state: .approved, scope: .full)), scope: .full, hub: nil)
        #expect(viewer.phase == .streaming(sessionID: "s1", scope: .full))
    }

    @Test func ticketsMatchTheirSessionOrTheRequestedHost() {
        let viewer = MacScreenHubViewer(deviceID: hostID) { nil }
        viewer.phase = .requesting(.full)
        #expect(viewer.accepts(ticket("s9")))
        #expect(!viewer.accepts(ticket("s9", peer: "11111111-2222-3333-4444-555555555555")))
        #expect(!viewer.accepts(ticket("s9", role: .host)))
        viewer.phase = .waitingForApproval(sessionID: "s1", scope: .full)
        #expect(viewer.accepts(ticket("s1")))
        #expect(!viewer.accepts(ticket("s2")))
        viewer.phase = .idle
        #expect(!viewer.accepts(ticket("s1")))
    }

    @Test func aTicketStartsTheStreamWithItsSignalingOnce() throws {
        let hub = testHub()
        let viewer = MacScreenHubViewer(deviceID: hostID) { hub }
        let signaling = IdleSignaling()
        viewer.makeSignaling = { _, _ in signaling }
        var started = 0
        viewer.startStream = { started += 1 }
        viewer.phase = .waitingForApproval(sessionID: "s1", scope: .full)
        // The host lowered Full to View: the ticket's scope wins.
        viewer.accept(ticket("s1", scope: .view))
        #expect(viewer.phase == .streaming(sessionID: "s1", scope: .view))
        #expect(viewer.lastScope == .view)
        #expect(started == 1)
        #expect(viewer.takeSignaling() === signaling)
        #expect(viewer.takeSignaling() == nil)
    }

    @Test func denialsRevocationsAndEndsShowTheirCards() {
        let viewer = MacScreenHubViewer(deviceID: hostID) { nil }
        var stopped = 0
        viewer.stopStream = { stopped += 1 }
        viewer.phase = .waitingForApproval(sessionID: "s1", scope: .full)
        viewer.denied()
        #expect(viewer.phase == .declined(.full))
        viewer.phase = .streaming(sessionID: "s2", scope: .full)
        viewer.revoked(reason: "permission_revoked")
        #expect(viewer.phase == .revoked(reason: "permission_revoked"))
        #expect(stopped == 1)
        // The end that follows a revocation keeps the revocation's reason.
        viewer.ended(reason: "closed")
        #expect(viewer.phase == .revoked(reason: "permission_revoked"))
        viewer.phase = .streaming(sessionID: "s3", scope: .view)
        viewer.ended(reason: "bye")
        #expect(viewer.phase == .ended(reason: "bye"))
        viewer.phase = .streaming(sessionID: "s4", scope: .view)
        viewer.hubGone()
        #expect(viewer.phase == .ended(reason: MacScreenHubReason.signedOut.rawValue))
    }

    /// Disconnect tells the hub why (`/end viewer_disconnected`) before the stream stops.
    @Test func disconnectEndsOnTheHubBeforeTheStreamStops() async {
        let hub = testHub()
        let viewer = MacScreenHubViewer(deviceID: hostID) { hub }
        let order = CallLog()
        viewer.endSession = { _, id, reason in order.items.append("end \(id) \(reason)") }
        viewer.stopStream = { order.items.append("stop") }
        viewer.phase = .streaming(sessionID: "s1", scope: .full)
        await withCheckedContinuation { done in
            viewer.disconnect(reason: .viewerDisconnected) { done.resume() }
            #expect(viewer.phase == .ended(reason: "viewer_disconnected"))
        }
        #expect(order.items == ["end s1 viewer_disconnected", "stop"])
    }

    /// A stream that failed keeps its card (which says why) when the hub's end for it arrives.
    @Test func aFailedStreamKeepsItsCard() {
        let hub = testHub()
        let viewer = MacScreenHubViewer(deviceID: hostID) { hub }
        viewer.endSession = { _, _, _ in }
        viewer.phase = .streaming(sessionID: "s1", scope: .full)
        viewer.streamFailed()
        // The tab's ended state shows in the hub state too (debug.device_hub), not "streaming".
        #expect(viewer.phase == .streamFailed(sessionID: "s1", scope: .full))
        #expect(viewer.phase.streamingScope == nil && viewer.phase.sessionID == "s1")
        #expect(MacScreenPaneModel.hubCard(viewer.phase) == nil)
        viewer.revoked(reason: "failed")
        #expect(viewer.phase == .streamFailed(sessionID: "s1", scope: .full))
    }

    /// A dropped stream waits before telling the hub "failed", so a host's
    /// cause (signed_out, sharing_off) that is on its way wins at the hub too.
    @Test func aDroppedStreamWaitsBeforeEndingAsFailed() async throws {
        let hub = testHub()
        let viewer = MacScreenHubViewer(deviceID: hostID) { hub }
        let ends = CallLog()
        viewer.endSession = { _, id, reason in ends.items.append("\(id) \(reason)") }
        let clock = ManualClock()
        viewer.failureEnd = DemandTimer(owner: "test.mac-screen.hub-failure-grace", clock: clock)
        viewer.phase = .streaming(sessionID: "s1", scope: .view)
        viewer.streamFailed()
        #expect(ends.items.isEmpty)
        viewer.revoked(reason: "signed_out")
        #expect(!viewer.failureEnd.isScheduled)
        #expect(ends.items.isEmpty)
        #expect(viewer.phase == .revoked(reason: "signed_out"))
        // No push comes: the hub hears "failed" after the grace.
        viewer.phase = .streaming(sessionID: "s2", scope: .view)
        viewer.streamFailed()
        try await clock.waitForSleeper()
        #expect(ends.items.isEmpty)
        clock.advance(by: viewer.failureGrace)
        for _ in 0..<500 where ends.items.isEmpty { await Task.yield() }
        #expect(ends.items == ["s2 failed"])
    }

    /// A stream that failed while this Mac's hub link was down keeps saying so after the link returns.
    @Test func aLostLinkFailureStaysExplained() {
        let viewer = MacScreenHubViewer(deviceID: hostID) { testHub() }
        viewer.endSession = { _, _, _ in }
        viewer.failureGrace = .seconds(60)
        viewer.phase = .streaming(sessionID: "s1", scope: .view)
        viewer.streamFailed()
        #expect(viewer.failedWhileOffline)
        viewer.request(.view)
        #expect(!viewer.failedWhileOffline)
    }

    /// Connect Again asks for what the host now allows: Full re-granted means Full, View means View.
    @Test func connectAgainFollowsTheCurrentPermission() {
        #expect(MacScreenHubViewer.scopeToRequest(last: .view, access: .full) == .full)
        #expect(MacScreenHubViewer.scopeToRequest(last: .full, access: .view) == .view)
        #expect(MacScreenHubViewer.scopeToRequest(last: .full, access: .ask) == .full)
        #expect(MacScreenHubViewer.scopeToRequest(last: .view, access: nil) == .view)
    }

    /// A permission raised again after a revocation never reads as removed access.
    @Test func reGrantedAccessIsNotRemoved() {
        #expect(MacScreenPaneModel.hubCard(.revoked(reason: "permission_revoked"), access: .full) == .hubRevoked(.accessChanged))
        #expect(MacScreenPaneModel.hubCard(.revoked(reason: "permission_revoked"), access: .ask) == .hubRevoked(.accessChanged))
        #expect(!MacScreenEndReason.accessChanged.removesAccess && MacScreenEndReason.accessChanged.canReconnect)
    }

    /// A device that left the user's devices: no Try Again.
    @Test func notFoundOffersNoRetry() {
        #expect(!MacScreenHubRefusal.notFound.canRetry)
        #expect(MacScreenHubRefusal.hostOffline.canRetry && MacScreenHubRefusal.notShared.canRetry)
    }

    /// The pane asks again on its own only after a failure, a drop or an outage, never after a person's own end, and
    /// only while the host's permission grants the scope with no one asked (an Ask would prompt the host's person).
    @Test func retriesOnItsOwnOnlyWhatNobodyMustAnswer() {
        for reason: MacScreenEndReason in [.failed, .peerOffline, .signedOut, .approveFailed, .other] {
            #expect(reason.retriesOnItsOwn, "\(reason)")
        }
        for reason: MacScreenEndReason in [.viewerDisconnected, .hostStopped, .sharingOff, .moved, .expired, .consentRequired,
                                           .permissionRevoked, .accessChanged, .hostRemoved, .viewerRemoved, .deviceRemoved] {
            #expect(!reason.retriesOnItsOwn, "\(reason)")
        }
        #expect(MacScreenPaneModel.grants(.full, .full) && MacScreenPaneModel.grants(.full, .view))
        #expect(MacScreenPaneModel.grants(.view, .view) && !MacScreenPaneModel.grants(.view, .full))
        #expect(!MacScreenPaneModel.grants(.ask, .view) && !MacScreenPaneModel.grants(.none, .view) && !MacScreenPaneModel.grants(nil, .view))
    }

    /// The host's reason wins over a stream that dropped a moment before it arrived (View scope too).
    @Test func theHostsReasonWinsOverTheDroppedStream() {
        for scope: SessionScope in [.view, .full] {
            let hub = testHub()
            let viewer = MacScreenHubViewer(deviceID: hostID) { hub }
            viewer.endSession = { _, _, _ in }
            viewer.failureGrace = .seconds(60)
            viewer.phase = .streaming(sessionID: "s1", scope: scope)
            viewer.streamFailed()
            viewer.revoked(reason: "sharing_off")
            #expect(viewer.phase == .revoked(reason: "sharing_off"))
            viewer.phase = .streaming(sessionID: "s2", scope: scope)
            viewer.streamFailed()
            viewer.ended(reason: "host_stopped")
            #expect(viewer.phase == .ended(reason: "host_stopped"))
        }
    }

    /// A ticket that beats the request's HTTP answer: the answer that comes back
    /// afterwards never ends the session it started.
    @Test func aLateAnswerNeverEndsTheSessionItStarted() async {
        let hub = testHub()
        let viewer = MacScreenHubViewer(deviceID: hostID) { hub }
        let ends = CallLog()
        viewer.endSession = { _, id, reason in ends.items.append("\(id) \(reason)") }
        viewer.phase = .streaming(sessionID: "s2", scope: .full)
        #expect(viewer.requestReturned(.success(HubSession(id: "s2", state: .approved, scope: .full)), scope: .full, hub: hub,
                                       cancelled: true) == nil)
        #expect(viewer.phase == .streaming(sessionID: "s2", scope: .full))
        // A request the person cancelled while it was out does end its session.
        viewer.phase = .idle
        await viewer.requestReturned(.success(HubSession(id: "s3", state: .pending, scope: .view)), scope: .view, hub: hub,
                                     cancelled: true)?.value
        #expect(viewer.phase == .idle)
        #expect(ends.items == ["s3 viewer_disconnected"])
    }

    /// A stalled stream whose host the hub lists offline ends now; either alone does not
    /// (a host's short hub drop leaves a live stream alone, and a stall may recover).
    @Test func aStalledStreamOfAnOfflineHostEnds() {
        let viewer = MacScreenHubViewer(deviceID: hostID) { nil }
        let stops = CallLog()
        viewer.stopStream = { stops.items.append("stop") }
        viewer.phase = .streaming(sessionID: "s1", scope: .full)
        viewer.hostOnlineChanged(false)
        #expect(viewer.phase == .streaming(sessionID: "s1", scope: .full))
        viewer.hostOnlineChanged(true)
        viewer.streamStalled(true)
        #expect(viewer.phase == .streaming(sessionID: "s1", scope: .full))
        viewer.hostOnlineChanged(false)
        #expect(viewer.phase == .ended(reason: "peer_offline") && stops.items == ["stop"])
    }

    /// The viewer gives up with the hub: a request nobody answers ends at the five-minute expiry.
    @Test func anUnansweredRequestExpires() async throws {
        let hub = testHub()
        let viewer = MacScreenHubViewer(deviceID: hostID) { hub }
        let ends = CallLog()
        viewer.endSession = { _, id, reason in ends.items.append("\(id) \(reason)") }
        let clock = ManualClock()
        viewer.approvalExpiry = DemandTimer(owner: "test.mac-screen.hub-request-expiry", clock: clock)
        viewer.phase = .requesting(.view)
        viewer.requestAnswered(.success(HubSession(id: "s1", state: .pending, scope: .view)), scope: .view, hub: hub)
        #expect(viewer.phase == .waitingForApproval(sessionID: "s1", scope: .view))
        try await clock.waitForSleeper()
        clock.advance(by: viewer.approvalTimeout)
        // The /end goes out in its own task, after the phase moved: wait for both.
        for _ in 0..<500 where viewer.phase != .ended(reason: "expired") || ends.items.isEmpty { await Task.yield() }
        #expect(viewer.phase == .ended(reason: "expired"))
        #expect(ends.items == ["s1 expired"])
    }

    /// One Mac to another sat on Connecting forever (ask-a85f219369): an own-device session is
    /// approved at once, and its ticket comes only as a push, which has no backlog. Past the wait the
    /// viewer asks the hub for the ticket itself and streams.
    @Test func anApprovedSessionWithNoTicketPushAsksTheHubForIt() async throws {
        let hub = testHub()
        let viewer = MacScreenHubViewer(deviceID: hostID) { hub }
        let asked = CallLog()
        viewer.reattachSession = { _, id in
            asked.items.append(id)
            return ticket(id, scope: .full)
        }
        viewer.makeSignaling = { _, _ in IdleSignaling() }
        let clock = ManualClock()
        viewer.ticketDeadline = DemandTimer(owner: "test.mac-screen.hub-ticket-wait", clock: clock)
        viewer.phase = .requesting(.full)
        viewer.requestAnswered(.success(HubSession(id: "s1", state: .approved, scope: .full)), scope: .full, hub: hub)
        #expect(viewer.phase == .approved(sessionID: "s1", scope: .full))
        try await clock.waitForSleeper()
        clock.advance(by: viewer.ticketWait)
        for _ in 0..<500 where viewer.phase != .streaming(sessionID: "s1", scope: .full) { await Task.yield() }
        #expect(viewer.phase == .streaming(sessionID: "s1", scope: .full))
        #expect(asked.items == ["s1"])
    }

    /// The hub has no ticket either (the host went offline): the tab says so instead of Connecting.
    @Test func anApprovedSessionTheHubCannotAdmitEndsWithItsReason() async throws {
        let hub = testHub()
        let viewer = MacScreenHubViewer(deviceID: hostID) { hub }
        let ends = CallLog()
        viewer.endSession = { _, id, reason in ends.items.append("\(id) \(reason)") }
        viewer.reattachSession = { _, _ in
            throw DeviceHubError.server(status: 409, code: .hostOffline, message: "the host is not connected")
        }
        let clock = ManualClock()
        viewer.ticketDeadline = DemandTimer(owner: "test.mac-screen.hub-ticket-wait", clock: clock)
        viewer.phase = .requesting(.view)
        viewer.requestAnswered(.success(HubSession(id: "s1", state: .approved, scope: .view)), scope: .view, hub: hub)
        try await clock.waitForSleeper()
        clock.advance(by: viewer.ticketWait)
        // The /end goes out in its own task, after the phase moved: wait for both.
        for _ in 0..<500 where viewer.phase.isPending || ends.items.isEmpty { await Task.yield() }
        #expect(viewer.phase == .refused(.hostOffline, requested: .view))
        #expect(ends.items == ["s1 failed"])
    }

    /// `/reattach` answers with the viewer ticket and also pushes it: the second copy of the ticket
    /// for the stream already running starts nothing (a second connect would replay the ticket).
    @Test func theReattachedTicketsPushStartsNoSecondStream() async throws {
        let hub = testHub()
        let viewer = MacScreenHubViewer(deviceID: hostID) { hub }
        viewer.reattachSession = { _, id in ticket(id) }
        viewer.makeSignaling = { _, _ in IdleSignaling() }
        var started = 0
        viewer.startStream = { started += 1 }
        let clock = ManualClock()
        viewer.ticketDeadline = DemandTimer(owner: "test.mac-screen.hub-ticket-wait", clock: clock)
        viewer.phase = .requesting(.full)
        viewer.requestAnswered(.success(HubSession(id: "s1", state: .approved, scope: .full)), scope: .full, hub: hub)
        try await clock.waitForSleeper()
        clock.advance(by: viewer.ticketWait)
        for _ in 0..<500 where started == 0 { await Task.yield() }
        // The push of the same ticket comes after the HTTP answer.
        viewer.accept(ticket("s1"))
        #expect(viewer.phase == .streaming(sessionID: "s1", scope: .full))
        #expect(started == 1)
    }

    /// Full lowered to View: the card says the access changed and offers View Only.
    @Test func accessLoweredToViewIsNotRemoved() {
        #expect(MacScreenPaneModel.hubCard(.revoked(reason: "permission_revoked"), access: .view) == .hubAccessLowered)
        #expect(MacScreenPaneModel.hubCard(.revoked(reason: "permission_revoked"), access: MacScreenAccess(.none).scope)
            == .hubRevoked(.permissionRevoked))
    }

    /// A removed host is gone: its card offers no Connect Again.
    @Test func removedDevicesOfferNoReconnect() {
        #expect(!MacScreenEndReason.hostRemoved.canReconnect && !MacScreenEndReason.viewerRemoved.canReconnect)
        #expect(MacScreenEndReason.hostStopped.canReconnect && MacScreenEndReason.permissionRevoked.canReconnect)
    }

    /// None means the host blocked this device: no Ask for Access (the hub refuses it).
    @Test func noAskForAccessAtNone() {
        #expect(!MacScreenAccess(.none).allowsRequests)
        #expect(MacScreenAccess(.ask).allowsRequests && MacScreenAccess(.view).allowsRequests && MacScreenAccess(.full).allowsRequests)
    }

    @Test func withoutAHubARequestIsRefusedAsSignedOut() {
        let viewer = MacScreenHubViewer(deviceID: hostID) { nil }
        viewer.request(.view)
        #expect(viewer.phase == .refused(.notSignedIn, requested: .view))
        #expect(viewer.lastScope == .view)
    }

    /// An open in the first seconds after launch, before the saved sign-in restored, asks
    /// again once the hub comes, instead of keeping "Not Signed In".
    @Test func aRequestRefusedForNoHubAsksAgainWhenTheHubComes() {
        @MainActor final class Box { var hub: DeviceHub? }
        let current = Box()
        let viewer = MacScreenHubViewer(deviceID: hostID) { current.hub }
        viewer.request(.full)
        #expect(viewer.phase == .refused(.notSignedIn, requested: .full))
        viewer.hubArrived()
        #expect(viewer.phase == .refused(.notSignedIn, requested: .full), "still no hub: nothing to ask")
        current.hub = testHub()
        viewer.hubArrived()
        #expect(viewer.phase == .requesting(.full))
        // Any other card stays as it is when a hub comes.
        viewer.cancel()
        viewer.phase = .refused(.permissionNone, requested: .view)
        viewer.hubArrived()
        #expect(viewer.phase == .refused(.permissionNone, requested: .view))
    }
}

/// Mac Screen routes each `session.*` push to the device tab it names.
@MainActor
struct MacScreenHubPushTests {
    private func makePages() -> MacScreenPages {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        return MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
    }

    /// A viewer's session starting marks that this Mac has viewed another; a ticket for no tab marks nothing.
    @Test func aStartedViewerEndsTheFirstUseGuide() throws {
        let pages = makePages()
        pages.hub = testHub()
        pages.prepare("a", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        _ = pages.makeView(for: "a")
        let viewer = try #require(pages.tab("a")?.pane?.model.hub)
        viewer.makeSignaling = { _, _ in IdleSignaling() }
        pages.handle(.sessionTicket(ticket("s9")))
        #expect(!pages.store.hasViewedBefore)
        viewer.phase = .waitingForApproval(sessionID: "s1", scope: .view)
        pages.handle(.sessionTicket(ticket("s1", scope: .view)))
        #expect(viewer.phase == .streaming(sessionID: "s1", scope: .view))
        #expect(pages.store.hasViewedBefore)
        pages.hub = nil
        pages.tabClosed("a")
    }

    /// Every path to streaming marks it, also a ticket the viewer takes itself (the hub's answer found it held).
    @Test func aViewerThatAcceptsOnItsOwnAlsoEndsTheFirstUseGuide() throws {
        let pages = makePages()
        pages.hub = testHub()
        pages.prepare("a", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        _ = pages.makeView(for: "a")
        let viewer = try #require(pages.tab("a")?.pane?.model.hub)
        viewer.makeSignaling = { _, _ in IdleSignaling() }
        viewer.phase = .waitingForApproval(sessionID: "s1", scope: .view)
        viewer.accept(ticket("s1", scope: .view))
        #expect(viewer.phase == .streaming(sessionID: "s1", scope: .view))
        #expect(pages.store.hasViewedBefore)
        pages.hub = nil
        pages.tabClosed("a")
    }

    /// The hub's sharing bit for this Mac marks the first share, wherever it was turned on; drawing the page does not.
    @Test func sharingOnMarksTheFirstShare() {
        let pages = makePages()
        pages.hostSharingChanged(false)
        #expect(!pages.store.hasSharedBefore)
        pages.hostSharingChanged(true)
        #expect(pages.store.hasSharedBefore)
    }

    @Test func pushesReachTheTabOfTheirSession() throws {
        let pages = makePages()
        pages.prepare("a", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        pages.prepare("b", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        _ = pages.makeView(for: "a")
        _ = pages.makeView(for: "b")
        let a = try #require(pages.tab("a")?.pane?.model.hub)
        let b = try #require(pages.tab("b")?.pane?.model.hub)
        // Restored or opened by automation: the Connect card, no request.
        #expect(a.phase == .idle && b.phase == .idle)
        #expect(pages.route(for: "a") == "device:\(hostID)")
        a.phase = .waitingForApproval(sessionID: "s1", scope: .full)
        b.phase = .waitingForApproval(sessionID: "s2", scope: .view)
        pages.handle(.sessionDenied(sessionID: "s1"))
        #expect(a.phase == .declined(.full))
        #expect(b.phase == .waitingForApproval(sessionID: "s2", scope: .view))
        b.phase = .streaming(sessionID: "s2", scope: .view)
        pages.handle(.sessionRevoked(sessionID: "s2", reason: "sharing_off"))
        #expect(b.phase == .revoked(reason: "sharing_off"))
        pages.tabClosed("a")
        pages.tabClosed("b")
    }

    /// A restored device tab is titled with the device's last known name before the hub answers.
    @Test func restoredDeviceTabsTakeTheirSavedName() async {
        let pages = makePages()
        await pages.store.load()
        pages.store.rememberDeviceNames([hostID: "Mac mini 2"])
        pages.restore("device:\(hostID)", for: "restored")
        #expect(pages.title(for: "restored") == "Mac mini 2")
        pages.restore("device:11111111-2222-3333-4444-555555555555", for: "unknown")
        #expect(pages.title(for: "unknown") == "Mac")
    }

    /// This Mac removed from the user's devices: its sessions end with that reason, not "signed out".
    @Test func aRemovedViewerSaysItWasRemoved() throws {
        let pages = makePages()
        pages.prepare("a", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        _ = pages.makeView(for: "a")
        let viewer = try #require(pages.tab("a")?.pane?.model.hub)
        pages.hub = testHub()
        viewer.phase = .streaming(sessionID: "s1", scope: .full)
        pages.endHubSessions(reason: "device_removed:viewer")
        pages.hub = nil
        #expect(viewer.phase == .ended(reason: "device_removed:viewer"))
        #expect(MacScreenPaneModel.hubCard(viewer.phase) == .hubEnded(.viewerRemoved))
        pages.tabClosed("a")
    }

    /// A restored, unselected device tab's strip title comes from its route and the saved name.
    @Test func routesTitleRestoredTabsBeforeTheirView() async {
        let pages = makePages()
        await pages.store.load()
        pages.store.rememberDeviceNames([hostID: "Mac mini 2"])
        #expect(pages.title(forRoute: "device:\(hostID)") == "Mac mini 2")
        #expect(pages.title(forRoute: "home") == MacScreenPages.homeTitle)
        #expect(pages.title(forRoute: nil) == nil)
    }

    @Test func signingOutEndsEveryDeviceSession() throws {
        let pages = makePages()
        pages.prepare("a", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        _ = pages.makeView(for: "a")
        let viewer = try #require(pages.tab("a")?.pane?.model.hub)
        pages.hub = testHub()
        viewer.phase = .streaming(sessionID: "s1", scope: .full)
        pages.hub = nil
        #expect(viewer.phase == .ended(reason: MacScreenHubReason.signedOut.rawValue))
        pages.tabClosed("a")
    }

    // MARK: Pushed and moved shares (P7)

    private static let otherHostID = "5d1e2f3a-4b5c-4d6e-8f70-112233445566"

    private func pushedTicket(_ id: String, peer: String = hostID, movedFrom: String? = nil, pushed: Bool = true) -> SessionTicket {
        var made = ticket(id, peer: peer)
        made.pushed = pushed
        made.movedFrom = movedFrom
        return made
    }

    /// Pages whose new tabs open the way the app opens them (made at once, named `p<n>`, logged), and whose
    /// tab replacements fall back to the tab showing the record itself (logged as `replace <key>`).
    private func pagesOpeningPushedTabs(_ opened: CallLog) -> MacScreenPages {
        let pages = makePages()
        pages.hub = testHub()
        pages.makeSignaling = { _, _ in IdleSignaling() }
        pages.events.openInNewTab = { [unowned pages] record, beside in
            let key = "p\(opened.items.count)"
            opened.items.append(key + (beside.isEmpty ? "" : " beside \(beside)"))
            pages.prepare(key, record: record, byPerson: true)
            _ = pages.makeView(for: key)
        }
        pages.events.replaceTab = { _, key in
            opened.items.append("replace \(key)")
            return false
        }
        return pages
    }

    /// A viewer ticket the hub pushed (a share moved here, a host pushed its screen here) opens that host's tab and
    /// streams it with no click.
    @Test func aPushedTicketOpensItsHostsTabAndStreams() throws {
        let opened = CallLog()
        let pages = pagesOpeningPushedTabs(opened)
        pages.handle(.sessionTicket(pushedTicket("s5")))
        #expect(opened.items == ["p0"])
        let viewer = try #require(pages.tab("p0")?.pane?.model.hub)
        #expect(viewer.deviceID == hostID)
        #expect(viewer.phase == .streaming(sessionID: "s5", scope: .full))
        #expect(pages.pushedTickets.isEmpty)
        pages.hub = nil
        pages.tabClosed("p0")
    }

    /// A tab of that host that is not busy gives its place to the pushed screen (selected): no second tab.
    @Test func aPushedTicketReusesAnIdleTabOfItsHost() throws {
        let opened = CallLog()
        let pages = pagesOpeningPushedTabs(opened)
        pages.prepare("a", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        _ = pages.makeView(for: "a")
        let old = try #require(pages.tab("a")?.pane?.model.hub)
        old.phase = .ended(reason: "host_stopped")
        pages.handle(.sessionTicket(pushedTicket("s6")))
        #expect(opened.items == ["replace a"])
        let viewer = try #require(pages.tab("a")?.pane?.model.hub)
        #expect(viewer.phase == .streaming(sessionID: "s6", scope: .full))
        #expect(pages.pushedTickets.isEmpty)
        pages.hub = nil
        pages.tabClosed("a")
    }

    /// A ticket that is not pushed and names no tab's session or request does nothing: no tab opens, an idle tab stays idle.
    @Test func aTicketNoTabAskedForAndNotPushedDoesNothing() throws {
        let opened = CallLog()
        let pages = pagesOpeningPushedTabs(opened)
        pages.prepare("a", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        _ = pages.makeView(for: "a")
        let viewer = try #require(pages.tab("a")?.pane?.model.hub)
        pages.handle(.sessionTicket(pushedTicket("s7", pushed: false)))
        #expect(opened.items.isEmpty)
        #expect(viewer.phase == .idle)
        #expect(pages.pushedTickets.isEmpty)
        pages.hub = nil
        pages.tabClosed("a")
    }

    /// A session that ended because the share moved shows no failed card, also after its stream failed first,
    /// and its replacement from the same host streams in the same tab.
    @Test func aMovedEndShowsNoFailureAndItsReplacementTakesTheTab() throws {
        let opened = CallLog()
        let pages = pagesOpeningPushedTabs(opened)
        pages.prepare("a", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        _ = pages.makeView(for: "a")
        let viewer = try #require(pages.tab("a")?.pane?.model.hub)
        viewer.phase = .streamFailed(sessionID: "s1", scope: .full)
        pages.handle(.sessionEnded(sessionID: "s1", reason: "moved", movedTo: "s2"))
        #expect(viewer.phase == .ended(reason: "moved"))
        #expect(MacScreenPaneModel.hubCard(viewer.phase) == .hubEnded(.moved))
        #expect(MacScreenEndReason.moved.canReconnect && !MacScreenEndReason.moved.removesAccess)
        #expect(viewer.movedSession == "s1")
        pages.handle(.sessionTicket(pushedTicket("s2", movedFrom: "s1")))
        #expect(opened.items.isEmpty)
        #expect(viewer.phase == .streaming(sessionID: "s2", scope: .full))
        #expect(viewer.movedSession == nil)
        pages.hub = nil
        pages.tabClosed("a")
    }

    /// The replacement may come before the old session's end: the streaming tab switches to it, and the late end changes nothing.
    @Test func aMovedTicketBeforeTheEndSwitchesTheStreamingTab() throws {
        let opened = CallLog()
        let pages = pagesOpeningPushedTabs(opened)
        pages.prepare("a", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        _ = pages.makeView(for: "a")
        let viewer = try #require(pages.tab("a")?.pane?.model.hub)
        viewer.phase = .streaming(sessionID: "s1", scope: .full)
        pages.handle(.sessionTicket(pushedTicket("s2", movedFrom: "s1")))
        #expect(viewer.phase == .streaming(sessionID: "s2", scope: .full))
        pages.handle(.sessionEnded(sessionID: "s1", reason: "moved", movedTo: "s2"))
        #expect(viewer.phase == .streaming(sessionID: "s2", scope: .full))
        #expect(opened.items.isEmpty)
        pages.hub = nil
        pages.tabClosed("a")
    }

    /// A share that moved to another host: the old tab gives its place to the new host's tab, which streams.
    @Test func aShareMovedToAnotherHostReplacesTheOldTab() throws {
        let opened = CallLog()
        let pages = pagesOpeningPushedTabs(opened)
        let replaced = CallLog()
        pages.events.replaceTab = { record, key in
            replaced.items.append("\(key)->\(record.deviceID ?? "")")
            return false // no pane lists it: the tab shows the record itself
        }
        pages.prepare("a", record: MacScreenRecord(deviceID: hostID), byPerson: false)
        _ = pages.makeView(for: "a")
        let old = try #require(pages.tab("a")?.pane?.model.hub)
        old.phase = .streaming(sessionID: "s1", scope: .full)
        pages.handle(.sessionEnded(sessionID: "s1", reason: "moved", movedTo: "s2"))
        pages.handle(.sessionTicket(pushedTicket("s2", peer: Self.otherHostID, movedFrom: "s1")))
        #expect(replaced.items == ["a->\(Self.otherHostID)"])
        #expect(opened.items.isEmpty)
        let viewer = try #require(pages.tab("a")?.pane?.model.hub)
        #expect(viewer.deviceID == Self.otherHostID)
        #expect(viewer.phase == .streaming(sessionID: "s2", scope: .full))
        pages.hub = nil
        pages.tabClosed("a")
    }
}

@MainActor
struct MacScreenDevicesSettingsTests {
    @Test func historyRowsShowMetadataAsPeopleReadIt() {
        let names = [hostID: "Studio", "v1": "Laptop"]
        let ended = AuditEntry(id: "e1", ts: Date(timeIntervalSince1970: 1_800_000_000), event: "ended", viewerId: "v1", hostId: hostID,
                               scope: "full", sessionId: "s1", detail: "bye", durationS: 1347)
        let row = MacScreenDevicesSettings.historyRow(ended, names: names, me: hostID)
        #expect(row.device == "Laptop" && row.host == "Studio")
        #expect(row.duration == "22m 27s")
        #expect(row.event == "ended" && !row.eventText.isEmpty)
        #expect(row.scope == SessionScope.full.title)
        let changed = AuditEntry(id: "e2", event: "permission_changed", viewerId: "gone", hostId: hostID, detail: "ask->full")
        let changedRow = MacScreenDevicesSettings.historyRow(changed, names: names, me: hostID)
        #expect(changedRow.detail == "\(MacScreenAccess(.ask).title) → \(MacScreenAccess(.full).title)")
        #expect(changedRow.device == MacScreenDevicesSettings.historyRow(changed, names: [:], me: hostID).device)
        #expect(changedRow.duration.isEmpty && changedRow.time == "—")
        // End reasons name the devices.
        let stopped = AuditEntry(id: "e3", event: "ended", viewerId: "v1", hostId: hostID, detail: "host_stopped")
        #expect(MacScreenDevicesSettings.historyRow(stopped, names: names, me: hostID).detail.contains("Studio"))
        // A removed device no longer listed: never "Removed device was removed".
        let unknownRemoved = AuditEntry(id: "e6", event: "ended", viewerId: "gone", hostId: hostID, detail: "device_removed:viewer")
        #expect(!MacScreenDevicesSettings.historyRow(unknownRemoved, names: names, me: hostID).detail
            .contains(MacScreenDevicesSettings.historyRow(unknownRemoved, names: names, me: hostID).device))
        let removed = AuditEntry(id: "e4", event: "ended", viewerId: "v1", hostId: hostID, detail: "device_removed:viewer")
        #expect(MacScreenDevicesSettings.historyRow(removed, names: names, me: hostID).detail.contains("Laptop"))
        let disconnected = AuditEntry(id: "e5", event: "ended", viewerId: "v1", hostId: hostID, detail: "viewer_disconnected")
        #expect(MacScreenDevicesSettings.historyRow(disconnected, names: names, me: hostID).detail.contains("Laptop"))
        // Devices joining and leaving (the backend's per-device audit): the detail names the device.
        // A removed device's name comes from the entry itself when no list knows it.
        var gone = AuditEntry(id: "e11", event: "ended", viewerId: "gone-id", hostId: hostID, detail: "device_removed:viewer")
        gone.viewerName = "Old Laptop"
        let goneRow = MacScreenDevicesSettings.historyRow(gone, names: names, me: hostID)
        #expect(goneRow.device == "Old Laptop" && goneRow.detail.contains("Old Laptop"))
        // The backend names the device in deviceId.
        let joined = AuditEntry(id: "e9", event: "device_added", deviceId: "v1")
        let joinedRow = MacScreenDevicesSettings.historyRow(joined, names: names, me: hostID)
        #expect(joinedRow.detail.contains("Laptop") && joinedRow.device == "Laptop")
        // A socket close is no longer an end reason: History shows the raw word only for an unknown one.
        let bye = AuditEntry(id: "e10", event: "ended", viewerId: "v1", hostId: hostID, detail: "bye")
        #expect(!MacScreenDevicesSettings.historyRow(bye, names: names, me: hostID).detail.isEmpty)
        let added = AuditEntry(id: "e7", event: "device_added", viewerId: nil, hostId: "v1")
        let addedRow = MacScreenDevicesSettings.historyRow(added, names: names, me: hostID)
        #expect(addedRow.detail.contains("Laptop") && !addedRow.eventText.isEmpty && addedRow.tone == "success")
        let left = AuditEntry(id: "e8", event: "device_removed", viewerId: "v1", hostId: nil)
        #expect(MacScreenDevicesSettings.historyRow(left, names: names, me: hostID).detail.contains("Laptop"))
        #expect(MacScreenDevicesSettings.durationText(8) == "8s")
        #expect(MacScreenDevicesSettings.durationText(3840) == "1h 4m")
    }

    @Test func relayDraftsKeepTheSavedSecretOnlyWhenLeftEmpty() {
        typealias Draft = MacScreenDevicesSettings.Run.RelayDraft
        func draft(_ mode: String, secret: String? = nil, username: String? = nil, password: String? = nil) -> Draft {
            Draft(id: "r1", name: "Home", urls: [" turns:turn.example.com:5349 ", "", "turn:turn.example.com:3478?transport=udp"],
                  mode: mode, secret: secret, username: username, password: password, enabled: true, priority: 0)
        }
        #expect(MacScreenDevicesSettings.secret(draft("shared_secret", secret: "s3cret"), existing: nil) == .sharedSecret("s3cret"))
        #expect(MacScreenDevicesSettings.secret(draft("shared_secret"), existing: .sharedSecret("old")) == .sharedSecret("old"))
        #expect(MacScreenDevicesSettings.secret(draft("shared_secret"), existing: .static(username: "u", password: "p")) == nil)
        #expect(MacScreenDevicesSettings.secret(draft("static", username: "u", password: "p"), existing: nil) == .static(username: "u", password: "p"))
        #expect(MacScreenDevicesSettings.secret(draft("static", username: "u"), existing: nil) == nil)
        #expect(MacScreenDevicesSettings.secret(draft("static"), existing: .static(username: "a", password: "b")) == .static(username: "a", password: "b"))
        #expect(MacScreenDevicesSettings.urls(draft("static")) == ["turns:turn.example.com:5349", "turn:turn.example.com:3478?transport=udp"])
    }

    @Test func checkRelayOutcomesReadAsSuccessOrFailure() {
        #expect(MacScreenDevicesSettings.checkResult(.relayed).tone == "success")
        #expect(MacScreenDevicesSettings.checkResult(.noRelayCandidate).tone == "danger")
        #expect(MacScreenDevicesSettings.checkResult(.failed("x")).tone == "danger")
        let refused = MacScreenDevicesSettings.checkResult(.refusedCredentials).text
        let unreachable = MacScreenDevicesSettings.checkResult(.unreachable).text
        let none = MacScreenDevicesSettings.checkResult(.noRelayCandidate).text
        #expect(Set([refused, unreachable, none]).count == 3)
        #expect(ICERelayCheck.isRelayCandidate("candidate:1 1 udp 2 203.0.113.9 3478 typ relay raddr 0.0.0.0 rport 0"))
        #expect(!ICERelayCheck.isRelayCandidate("candidate:1 1 udp 2 192.168.1.2 5000 typ host"))
    }

    /// The state never carries a secret, even with relays this Mac can open.
    @Test func theStateHoldsNoSecrets() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        let settings = MacScreenDevicesSettings(pages: pages)
        pages.hubConfigured = true
        #expect(settings.state.available && settings.state.thisDevice == nil)
        pages.hub = testHub()
        let data = try JSONEncoder().encode(settings.state)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"signIn\":null"))
        #expect(!text.contains("secret\":\""))
        pages.hubConfigured = false
        #expect(!settings.state.available)
        pages.hub = nil
    }
}

@MainActor
struct MacScreenDeviceActionTests {
    @Test func settingsActionsUseVerifiedMacDevicesAndTheGuidedShareCallback() async throws {
        let identity = DeviceIdentity(deviceID: UUID(), keys: TestDeviceKeys())
        let remote = "6f1c2a4e-0d3b-4c5a-9e7f-112233445566"
        let offline = "7f1c2a4e-0d3b-4c5a-9e7f-112233445566"
        let phone = "8f1c2a4e-0d3b-4c5a-9e7f-112233445566"
        let devicesBody = #"{"devices":[{"id":"\#(identity.id)","name":"This Mac","platform":"macos","online":true},{"id":"\#(remote)","name":"Remote Mac","platform":"macos","online":true},{"id":"\#(offline)","name":"Offline Mac","platform":"macos","online":false},{"id":"\#(phone)","name":"Phone","platform":"ios","online":true}]}"#
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MachineDevicesURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Devices": devicesBody]
        let client = DeviceHubClient(baseURL: URL(string: "https://hub.invalid")!, identity: identity,
                                     tokens: DeviceHubAccountToken { "stack-token" },
                                     session: URLSession(configuration: configuration))
        let hub = DeviceHub(client: client, secrets: MemoryRelaySecretStore(), deviceName: "This Mac")
        await hub.refreshDevices()

        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        pages.hub = hub
        let settings = MacScreenDevicesSettings(pages: pages)
        var opened: String?
        var shares = 0
        settings.openScreen = { opened = $0 }
        settings.shareThisMac = { shares += 1 }
        func run(_ action: String, id: String? = nil, on: Bool? = nil) -> MacScreenDevicesSettings.Run {
            .init(action: action, id: id, name: nil, scope: nil, on: on, relay: nil)
        }

        #expect((await settings.run(run("openScreen", id: remote))).error == nil)
        #expect(opened == remote)
        #expect((await settings.run(run("openScreen", id: identity.id))).error != nil)
        #expect((await settings.run(run("openScreen", id: offline))).error != nil)
        #expect((await settings.run(run("openScreen", id: phone))).error != nil)
        #expect((await settings.run(run("openScreen", id: "unknown"))).error != nil)
        #expect((await settings.run(run("shareThisMac", id: identity.id))).error == nil)
        #expect(shares == 1)
        #expect((await settings.run(run("setSharing", on: true))).error == nil)
        #expect(shares == 2, "enabling from Settings uses the guided Share callback")
        #expect((await settings.run(run("shareThisMac", id: remote))).error != nil)
        #expect(shares == 2)
    }

    /// A Linux desktop (`cmux-rd linux-host`) is a screen this Mac views: Settings > Devices offers View screen and
    /// opens it, and the sidebar's screen actions know it. An iPhone is neither.
    @Test func aLinuxDesktopIsViewableFromSettingsAndTheSidebar() async throws {
        let identity = DeviceIdentity(deviceID: UUID(), keys: TestDeviceKeys())
        let linux = "9a1c2a4e-0d3b-4c5a-9e7f-112233445566"
        let mac = "6f1c2a4e-0d3b-4c5a-9e7f-112233445566"
        let phone = "8f1c2a4e-0d3b-4c5a-9e7f-112233445566"
        let devicesBody = #"{"devices":[{"id":"\#(identity.id)","name":"This Mac","platform":"macos","online":true},{"id":"\#(linux)","name":"Desktop","platform":"linux","macScreenShared":1,"online":true},{"id":"\#(mac)","name":"Remote Mac","platform":"macos","online":true},{"id":"\#(phone)","name":"Phone","platform":"ios","online":true}]}"#
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MachineDevicesURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Devices": devicesBody]
        let client = DeviceHubClient(baseURL: URL(string: "https://hub.invalid")!, identity: identity,
                                     tokens: DeviceHubAccountToken { "stack-token" },
                                     session: URLSession(configuration: configuration))
        let hub = DeviceHub(client: client, secrets: MemoryRelaySecretStore(), deviceName: "This Mac")
        await hub.refreshDevices()

        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        pages.hubConfigured = true
        pages.hub = hub
        let settings = MacScreenDevicesSettings(pages: pages)
        var opened: String?
        settings.openScreen = { opened = $0 }

        let rows = Dictionary(uniqueKeysWithValues: settings.state.others.map { ($0.id, $0) })
        #expect(rows[linux]?.screenAction?.kind == "view", "a Linux desktop row offers View screen")
        #expect(rows[linux]?.screenAction?.disabled == false)
        #expect(rows[mac]?.screenAction?.kind == "view")
        #expect(rows[phone]?.screenAction == nil, "an iPhone hosts no screen this Mac views")

        let result = await settings.run(.init(action: "openScreen", id: linux, name: nil, scope: nil, on: nil, relay: nil))
        #expect(result.error == nil)
        #expect(opened == linux)

        let availability = hub.macScreenAvailability
        #expect(availability[linux] == true, "the sidebar's screen action reaches a Linux desktop")
        #expect(availability[mac] == true)
        #expect(availability[phone] == nil)
    }
}

/// The host's controls tell the hub the cause before anything closes here.
@MainActor
struct MacScreenHubHostOrderTests {
    /// A signaling that stays open until closed (the host serves it meanwhile).
    nonisolated final class OpenSignaling: ScreenSignaling, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncThrowingStream<ScreenSignal, any Error>.Continuation?
        func messages() -> AsyncThrowingStream<ScreenSignal, any Error> {
            let (stream, continuation) = AsyncThrowingStream.makeStream(of: ScreenSignal.self, throwing: (any Error).self)
            lock.withLock { self.continuation = continuation }
            return stream
        }
        func send(_ signal: ScreenSignal) async throws {}
        func iceServers() async throws -> [ICEServerConfig] { [] }
        func close() { lock.withLock { continuation }?.finish() }
        var endsSessionOnClose: Bool { true }
    }

    private func serving() -> (MacScreenHubHost, DeviceHub) {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        let hub = testHub()
        let host = pages.hubHost
        host.hub = { hub }
        host.makeSignaling = { _, _ in OpenSignaling() }
        host.serve(ticket("s1", role: .host, scope: .full, peer: "v1"))
        return (host, hub)
    }

    /// The one-line join's consent (app-owned Mac Screen, so acpmux cannot gate it): with the Labs switch
    /// on and an acpmux without `machine-consent-v1`, a ticket is ended unserved and the one-time sheet shows.
    @Test func aDaemonWithoutConsentSupportRefusesMacScreenAndShowsTheSheet() async {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        let hub = testHub()
        let host = pages.hubHost
        host.hub = { hub }
        let made = CallLog(), ends = CallLog()
        host.makeSignaling = { _, _ in
            made.items.append("signaling")
            return OpenSignaling()
        }
        host.endSession = { _, id, reason in ends.items.append("\(id) \(reason)") }
        let fake = JoinConsentTests.Fake()
        fake.capable = false
        let consent = JoinConsentModel(services: fake.services())
        await consent.refresh()
        host.consentGate = { await consent.allowsMacScreen(control: $0.scope == .full, requester: $0.peer.name) }
        consent.changed = { [weak consent, weak host] in host?.consentChanged { consent?.permitsMacScreen(control: $0 == .full) ?? false } }
        host.serve(ticket("s1", role: .host, scope: .view, peer: "v1"))
        for _ in 0..<1000 where ends.items.isEmpty { await Task.yield() }
        #expect(host.session == nil && made.items.isEmpty, "nothing served")
        #expect(ends.items == ["s1 consent_required"], "the refusal says why")
        #expect(consent.ask == JoinConsentRefusal(requester: "Studio", surface: .screen))
        // The same Mac with consent support and Screen sharing on serves the view (read when it arrives).
        fake.capable = true
        fake.record.screen = true
        host.serve(ticket("s2", role: .host, scope: .view, peer: "v1"))
        for _ in 0..<1000 where host.session == nil { await Task.yield() }
        #expect(host.session?.id == "s2" && made.items == ["signaling"])
        // Turning Screen sharing off stops the running session here at once, before the hub answers.
        let hubAnswers = JoinConsentTests.Gate()
        host.endSession = { _, id, reason in
            ends.items.append("\(id) \(reason)")
            await hubAnswers.wait()
        }
        #expect(await consent.set(.screen, on: false) == nil)
        #expect(host.session == nil)
        for _ in 0..<1000 where ends.items.count < 2 { await Task.yield() }
        #expect(ends.items == ["s1 consent_required", "s2 host_stopped"])
        hubAnswers.open()
    }

    /// Leo, 2026-11-16 (ask-da398bba67): a machine joined to your account is yours to screen share onto.
    /// A ticket the hub admitted as the person's own device (`ownerKind: user`) serves at once on a joined
    /// Mac whose consent allows nothing: no consent read, no sheet. A consent change never stops it.
    @Test func ownAccountTicketServesOnAJoinedMacWithNoConsentAndNoSheet() async {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        let hub = testHub()
        let host = pages.hubHost
        host.hub = { hub }
        host.makeSignaling = { _, _ in OpenSignaling() }
        let ends = CallLog(), reads = CallLog()
        host.endSession = { _, id, reason in ends.items.append("\(id) \(reason)") }
        let fake = JoinConsentTests.Fake()
        fake.record = JoinConsentRecord(screen: false, control: false, consentRequired: true)
        let consent = JoinConsentModel(services: fake.services())
        await consent.refresh()
        #expect(!consent.permitsMacScreen(control: true), "joined, nothing granted")
        host.consentGate = { ticket in
            reads.items.append(ticket.sessionId)
            return await consent.allowsMacScreen(control: ticket.scope == .full, requester: ticket.peer.name)
        }
        host.serve(ticket("s1", role: .host, scope: .full, peer: "v1", ownerKind: "user"))
        #expect(host.session?.id == "s1" && host.session?.scope == .full && host.session?.ownAccount == true, "served at once, Full Control")
        #expect(reads.items.isEmpty && consent.ask == nil && ends.items.isEmpty, "no consent read, no sheet")
        host.consentChanged { consent.permitsMacScreen(control: $0 == .full) }
        #expect(host.session?.id == "s1", "a consent change does not stop the person's own session")
        host.sessionOver("s1")
    }

    /// The three that still go through this Mac's consent (and its sheet): a hub that does not say whose the
    /// session is, a team owner, and shared access. Same account is only what the hub says, never assumed.
    @Test(arguments: [nil, "team", "shared"] as [String?])
    func aTicketTheHubDidNotAdmitAsOwnStillAsks(ownerKind: String?) async {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        let hub = testHub()
        let host = pages.hubHost
        host.hub = { hub }
        let made = CallLog(), ends = CallLog()
        host.makeSignaling = { _, _ in
            made.items.append("signaling")
            return OpenSignaling()
        }
        host.endSession = { _, id, reason in ends.items.append("\(id) \(reason)") }
        let fake = JoinConsentTests.Fake()
        fake.record = JoinConsentRecord(screen: false, control: false, consentRequired: true)
        let consent = JoinConsentModel(services: fake.services())
        await consent.refresh()
        host.consentGate = { await consent.allowsMacScreen(control: $0.scope == .full, requester: $0.peer.name) }
        host.serve(ticket("s1", role: .host, scope: .view, peer: "v1", ownerKind: ownerKind))
        for _ in 0..<1000 where ends.items.isEmpty { await Task.yield() }
        #expect(host.session == nil && made.items.isEmpty, "nothing served")
        #expect(ends.items == ["s1 consent_required"])
        #expect(consent.ask == JoinConsentRefusal(requester: "Studio", surface: .screen), "the sheet asks")
    }

    /// Consent reads that answer out of order: the newer ticket serves and the older one is replaced,
    /// never the other way around.
    @Test func anOlderTicketWhoseReadAnswersLaterNeverReplacesANewerOne() async {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        let hub = testHub()
        let host = pages.hubHost
        host.hub = { hub }
        host.makeSignaling = { _, _ in OpenSignaling() }
        let ends = CallLog()
        host.endSession = { _, id, reason in ends.items.append("\(id) \(reason)") }
        let first = JoinConsentTests.Gate(), second = JoinConsentTests.Gate()
        host.consentGate = { ticket in
            await (ticket.sessionId == "s1" ? first : second).wait()
            return true
        }
        host.serve(ticket("s1", role: .host, scope: .view, peer: "v1"))
        host.serve(ticket("s2", role: .host, scope: .view, peer: "v2"))
        second.open()
        for _ in 0..<1000 where host.session == nil { await Task.yield() }
        #expect(host.session?.id == "s2")
        first.open()
        for _ in 0..<1000 where ends.items.isEmpty { await Task.yield() }
        #expect(host.session?.id == "s2", "the newer session keeps serving")
        #expect(ends.items == ["s1 replaced"])
        host.sessionOver("s2")
    }

    /// Two deliveries of one session, their consent reads answering in either order: the newer delivery
    /// decides it, and the older one never ends or serves it.
    @Test(arguments: [true, false])
    func twoDeliveriesOfOneSessionAreDecidedByTheNewer(newerFirst: Bool) async {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        let hub = testHub()
        let host = pages.hubHost
        host.hub = { hub }
        host.makeSignaling = { _, _ in OpenSignaling() }
        let ends = CallLog()
        host.endSession = { _, id, reason in ends.items.append("\(id) \(reason)") }
        var gates: [JoinConsentTests.Gate] = []
        host.consentGate = { _ in
            let gate = JoinConsentTests.Gate()
            gates.append(gate)
            await gate.wait()
            return gates.count == 2 && gate === gates[1] // only the newer delivery's read allows
        }
        host.serve(ticket("s1", role: .host, scope: .view, peer: "v1"))
        host.serve(ticket("s1", role: .host, scope: .view, peer: "v1"))
        for _ in 0..<1000 where gates.count < 2 { await Task.yield() }
        let order = newerFirst ? [gates[1], gates[0]] : [gates[0], gates[1]]
        for gate in order {
            gate.open()
            for _ in 0..<50 { await Task.yield() }
        }
        #expect(host.session?.id == "s1", "served once, by the newer delivery")
        #expect(ends.items.isEmpty, "the older delivery ends nothing")
        host.sessionOver("s1")
    }

    @Test func stopSharingEndsATicketStillWaitingForConsent() async {
        let (host, _) = serving()
        let ends = CallLog()
        host.endSession = { _, id, reason in ends.items.append("\(id) \(reason)") }
        let read = JoinConsentTests.Gate()
        host.consentGate = { _ in
            await read.wait()
            return true
        }
        host.serve(ticket("s2", role: .host, scope: .view, peer: "v2"))
        await host.stopSession()?.value
        read.open()
        for _ in 0..<1000 where ends.items.count < 2 { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        #expect(host.session == nil, "the waiting ticket never serves")
        #expect(Set(ends.items) == ["s1 host_stopped", "s2 host_stopped"])
    }

    @Test func revokeSetsNoneAndWaitsForTheHubsRevocation() async {
        let (host, _) = serving()
        let revoked = CallLog()
        host.revokePermission = { _, viewer in revoked.items.append(viewer) }
        await host.revokeViewer()?.value
        #expect(revoked.items == ["v1"])
        // Still serving: the hub's session.revoked push closes it, with the reason.
        #expect(host.session?.id == "s1")
        host.sessionOver("s1")
        #expect(host.session == nil)
    }

    @Test func stopSharingEndsOnTheHubThenCloses() async {
        let (host, _) = serving()
        let calls = CallLog()
        host.endSession = { _, id, reason in
            // Still serving while the hub hears why.
            calls.items.append("\(id) \(reason) \(host.session?.id ?? "closed")")
        }
        await host.stopSession()?.value
        #expect(calls.items == ["s1 host_stopped s1"])
        #expect(host.session == nil)
    }
}

/// The host's approval prompt is visible every time, not only the first.
@MainActor @Suite(.closesItsWindows)
struct MacScreenApprovalPanelTests {
    @Test(arguments: [false, true])
    func settlingTheLastRequestClosesItsPanel(observerFirst: Bool) throws {
        let prompt = MacScreenApprovalPrompt()
        defer { prompt.update([]) }
        let hub = testHub()
        let request = SessionRequest(id: "settled", viewerId: "v1", viewerName: "Laptop", scope: .view)
        prompt.update([request])
        _ = try #require(prompt.panelFrame)
        // decide() has removed the request from the hub. Its pending-request observer may
        // run before the answer's settlement, or afterward; both must close the last panel.
        if observerFirst { prompt.update(hub.pendingRequests) }
        prompt.settle(request.id, hub: hub)
        #expect(prompt.current == nil)
        #expect(prompt.panelFrame == nil)
        prompt.update(hub.pendingRequests)
        #expect(prompt.panelFrame == nil)

        // Closing drops the old panel; a later request still gets a usable replacement.
        prompt.update([SessionRequest(id: "next", viewerId: "v1", viewerName: "Laptop", scope: .full)])
        _ = try #require(prompt.panelFrame)
    }

    @Test func everyPromptHasAVisibleFrame() throws {
        let prompt = MacScreenApprovalPrompt()
        defer { prompt.update([]) }
        let first = SessionRequest(id: "s1", viewerId: "v1", viewerName: "Laptop", viewerKeyFingerprint: String(repeating: "ab", count: 32), scope: .view)
        let second = SessionRequest(id: "s2", viewerId: "v1", viewerName: "Laptop", scope: .full)
        prompt.update([first])
        let one = try #require(prompt.panelFrame)
        prompt.update([])
        #expect(prompt.panelFrame == nil)
        prompt.update([second])
        let two = try #require(prompt.panelFrame)
        for frame in [one, two] {
            #expect(frame.width >= 300 && frame.height >= 100)
            if let screen = NSScreen.main ?? NSScreen.screens.first { #expect(screen.frame.intersects(frame)) }
        }
        prompt.update([])
    }
}

/// Screen Sharing from an approved phone (cmux-next-ios SECURITY.md, T45): a phone this Mac paired with Full access on
/// sees and controls the Mac with no prompt, once at the scope it asked, storing nothing; every other requester, and any
/// doubt about which phone asks, still gets the prompt.
@MainActor @Suite(.closesItsWindows)
struct MacScreenApprovedPhoneTests {
    /// The prompt following `hub`, with the viewer listed on it as `platform`, the paired `phones`, and the hub's
    /// answers recorded instead of sent.
    private static func prompt(hub: DeviceHub, platform: DevicePlatform?, stored: DeviceScope? = nil, namesakes: Int = 1,
                               phones: [MacScreenApprovedPhone]) -> (MacScreenApprovalPrompt, Answers) {
        let prompt = MacScreenApprovalPrompt()
        let answers = Answers()
        prompt.hub = { hub }
        prompt.pairedPhones = { phones }
        prompt.viewerOnHub = { _, _ in (platform, stored, namesakes) }
        prompt.allowAtOnce = { _, request, answer in
            answers.items.append("\(request.id) \(answer.decision.rawValue) \(answer.scope.rawValue)")
            return true
        }
        return (prompt, answers)
    }

    @MainActor final class Answers { var items: [String] = [] }

    /// Lets the prompt's check run until `done` holds (it awaits nothing but the test's own closures).
    private static func settle(_ done: () -> Bool) async {
        for _ in 0..<1_000 where !done() { await Task.yield() }
    }

    @Test func anApprovedFullAccessPhoneIsAllowedWithNoPrompt() async {
        let hub = testHub()
        let (prompt, answers) = Self.prompt(hub: hub, platform: .ios, stored: .view,
                                            phones: [MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true)])
        defer { prompt.update([]) }
        prompt.update([SessionRequest(id: "full", viewerId: "phone", viewerName: "Aziz's iPhone", scope: .full)])
        #expect(prompt.panelFrame == nil)
        await Self.settle { answers.items.count == 1 }
        prompt.update([SessionRequest(id: "view", viewerId: "phone", viewerName: "Aziz's iPhone", scope: .view)])
        await Self.settle { answers.items.count == 2 }
        // Once at the scope asked, whatever was stored: nothing is remembered, so each request is decided again.
        #expect(answers.items == ["full once full", "view once view"])
        #expect(prompt.current == nil)
        #expect(prompt.panelFrame == nil)
    }

    /// Why it asks, the viewer's platform on the hub, the paired phone, the access stored for the viewer, and how many
    /// of the account's hub devices carry its name.
    nonisolated static let others: [(String, DevicePlatform, MacScreenApprovedPhone, DeviceScope?, Int)] = [
        ("full access off", .ios, MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: false), nil, 1),
        ("full access unread", .ios, MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: nil), nil, 1),
        ("another phone", .ios, MacScreenApprovedPhone(name: "Other iPhone", fullAccess: true), nil, 1),
        ("a machine", .macos, MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true), nil, 1),
        ("person chose Ask", .ios, MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true), DeviceScope.ask, 1),
        ("a hub namesake", .ios, MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true), nil, 2),
    ]

    @Test(arguments: others)
    func everyOtherRequesterStillGetsThePrompt(_ why: String, platform: DevicePlatform, phone: MacScreenApprovedPhone,
                                                stored: DeviceScope?, namesakes: Int) async throws {
        let hub = testHub()
        let (prompt, answers) = Self.prompt(hub: hub, platform: platform, stored: stored, namesakes: namesakes,
                                            phones: [phone])
        defer { prompt.update([]) }
        let request = SessionRequest(id: "s1", viewerId: "viewer", viewerName: "Aziz's iPhone", scope: .full)
        prompt.update([request])
        await Self.settle { prompt.current != nil }
        #expect(prompt.current == request, "\(why)")
        _ = try #require(prompt.panelFrame)
        #expect(answers.items.isEmpty)
    }

    /// Two paired phones with one name: which one asks is not certain, so the person is asked.
    @Test func twoPairedPhonesWithOneNameStillGetThePrompt() async throws {
        let hub = testHub()
        let twin = MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true)
        let (prompt, answers) = Self.prompt(hub: hub, platform: .ios, phones: [twin, twin])
        defer { prompt.update([]) }
        prompt.update([SessionRequest(id: "s1", viewerId: "viewer", viewerName: "Aziz's iPhone", scope: .full)])
        await Self.settle { prompt.current != nil }
        _ = try #require(prompt.panelFrame)
        #expect(answers.items.isEmpty)
    }

    /// The hub has not loaded this Mac's permissions: the stored access is unknown, so it reads as Ask. Loaded with no
    /// row for the viewer: none stored. Every hub device with the viewer's name counts.
    @Test func theViewerReadsUnloadedPermissionsAsAsk() {
        let request = SessionRequest(id: "s1", viewerId: "phone", viewerName: "Aziz's iPhone", scope: .full)
        let devices = [HubDevice(id: "phone", name: "Aziz's iPhone", platform: .ios)]
        let unloaded = MacScreenApprovedPhone.viewer(request, devices: devices, permissions: nil)
        #expect(unloaded.platform == .ios)
        #expect(unloaded.stored == .ask)
        #expect(unloaded.namesakes == 1)
        #expect(MacScreenApprovedPhone.viewer(request, devices: devices, permissions: []).stored == nil)
        let view = [HubPermission(viewerId: "phone", scope: .view)]
        #expect(MacScreenApprovedPhone.viewer(request, devices: devices, permissions: view).stored == .view)
        let twins = devices + [HubDevice(id: "other", name: "Aziz's iPhone", platform: .ios)]
        #expect(MacScreenApprovedPhone.viewer(request, devices: twins, permissions: []).namesakes == 2)
        // The same request answered with nothing loaded asks.
        let phones = [MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true)]
        #expect(MacScreenApprovedPhone.answer(request, viewerPlatform: .ios, stored: unloaded.stored,
                                              hubNamesakes: 1, phones: phones) == nil)
    }

    @Test func withNoPairedPhonesSetEveryRequestShowsAtOnce() throws {
        let prompt = MacScreenApprovalPrompt()
        defer { prompt.update([]) }
        prompt.hub = { testHub() }
        prompt.update([SessionRequest(id: "s1", viewerId: "v1", viewerName: "Laptop", scope: .view)])
        _ = try #require(prompt.panelFrame)
    }
}

/// The viewer picks the protocol with its offer: a WebRTC offer (the iPhone's
/// Screen Sharing viewer) is served by the WebRTC host, never by cmux.rd/1.
struct MacScreenRdHostRoutingTests {
    /// Signals the test feeds, and what the host sent back.
    nonisolated final class FedSignaling: ScreenSignaling, @unchecked Sendable {
        let signals: [ScreenSignal]
        private let lock = NSLock()
        private var sentSignals: [ScreenSignal] = []
        init(_ signals: [ScreenSignal]) { self.signals = signals }
        func messages() -> AsyncThrowingStream<ScreenSignal, any Error> {
            let signals = signals
            return AsyncThrowingStream { continuation in
                for signal in signals { continuation.yield(signal) }
                continuation.finish()
            }
        }
        func send(_ signal: ScreenSignal) async throws { lock.withLock { sentSignals.append(signal) } }
        func iceServers() async throws -> [ICEServerConfig] { [] }
        func close() {}
        var endsSessionOnClose: Bool { true }
        var sent: [ScreenSignal] { lock.withLock { sentSignals } }
    }

    nonisolated final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [ScreenSignal] = []
        func append(_ signal: ScreenSignal) { lock.withLock { items.append(signal) } }
        var signals: [ScreenSignal] { lock.withLock { items } }
    }

    private let session = MacScreenRdHost.Session(id: "s1", name: "Studio", viewerID: "v1", viewOnly: false,
                                                  servers: MacScreenRdServers([]))

    @Test func aWebRTCOfferAndTheSignalsAfterItGoToTheWebRTCHost() async throws {
        let offer = ScreenSignal.offer("v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\na=fingerprint:sha-256 AB:CD\r\n")
        let candidate = ScreenSignal.candidate(ScreenICECandidate(candidate: "candidate:1 1 udp 1 10.0.0.2 5000 typ host",
                                                                  sdpMid: "0", sdpMLineIndex: 0))
        let received = Received()
        let host = MacScreenRdHost(session: session) { signaling in
            for try await signal in signaling.messages() { received.append(signal) }
        }
        let signaling = FedSignaling([offer, candidate, .bye])
        try await host.serve(signaling)
        #expect(received.signals == [offer, candidate, .bye])
        #expect(!host.startedProcess, "no cmux.rd/1 host for a WebRTC viewer")
    }

    @Test func aCmuxRdOfferNeverReachesTheWebRTCHost() async throws {
        var document = MacScreenRdDocument(key: String(repeating: "ab", count: 32))
        document.maxFps = 60
        let received = Received()
        let host = MacScreenRdHost(session: session) { signaling in
            for try await signal in signaling.messages() { received.append(signal) }
        }
        // No bundled cmux in the test runner: the rd host fails to start instead.
        let failures = Received()
        host.onEvent = { event in if case .sourceFailed = event { failures.append(.bye) } }
        try await host.serve(FedSignaling([.offer(document.text), .bye]))
        #expect(received.signals.isEmpty)
        #expect(failures.signals.count == 1)
    }
}

/// Auto streams no wider than the pane shows (a Retina host's full size costs every stage).
struct MacScreenRdWishTests {
    @Test func autoFollowsThePaneWidthAndTheFixedPresetsDoNot() {
        #expect(MacScreenRdDocument.wish(.auto, refresh: 60).maxWidth == nil, "no pane yet: the display's own")
        #expect(MacScreenRdDocument.wish(.auto, refresh: 60, paneWidth: 2081).maxWidth == 2096, "rounded up to 16")
        #expect(MacScreenRdDocument.wish(.auto, refresh: 60, paneWidth: 600).maxWidth == 1280, "never under 1280")
        #expect(MacScreenRdDocument.wish(.high, refresh: 60, paneWidth: 1000).maxWidth == nil, "High keeps the full size")
        #expect(MacScreenRdDocument.wish(.smooth, refresh: 120, paneWidth: 1000) == (1920, 120))
    }
}

/// The `remoteDesktop.*` defaults seed a new session's toolbar picks, and its offer carries them:
/// the quality's wish, the frame rate limit as a cap on `a=cmux-rd-max-fps`, the bitrate limit as `a=cmux-rd-max-kbps`.
struct MacScreenRemoteDesktopDefaultsTests {
    @Test func autoDefaultsAreTodaysPicks() {
        #expect(MacScreenPages.preferences(RemoteDesktopDefaults()) == ScreenPreferences())
    }

    @Test func eachQualityMapsToTheToolbarsPreset() {
        var defaults = RemoteDesktopDefaults()
        let presets: [(RemoteDesktopQuality, ScreenQuality)] = [(.auto, .auto), (.sharpText, .high), (.smoothMotion, .smooth), (.lowBandwidth, .low)]
        for (quality, preset) in presets {
            defaults.quality = quality
            #expect(MacScreenPages.preferences(defaults).quality == preset)
        }
    }

    @Test func theLimitsReachTheOffer() throws {
        var defaults = RemoteDesktopDefaults()
        defaults.quality = .smoothMotion
        defaults.maxFps = 30
        defaults.maxBitrateMbps = 4
        let preferences = MacScreenPages.preferences(defaults)
        let wish = MacScreenRdDocument.wish(preferences.quality, refresh: 120, paneWidth: 1000, maxFps: defaults.maxFps)
        #expect(wish == (1920, 30))
        var offer = MacScreenRdDocument(key: String(repeating: "ab", count: 32))
        offer.maxWidth = wish.maxWidth
        offer.maxFps = wish.maxFps
        offer.customize(preferences)
        #expect(offer.text.contains("a=cmux-rd-max-fps:30\r\n"))
        #expect(offer.text.contains("a=cmux-rd-max-kbps:4000\r\n"))
        #expect(try #require(MacScreenRdDocument(text: offer.text)) == offer)
    }

    @Test func theFrameRateLimitOnlyLowers() {
        #expect(MacScreenRdDocument.wish(.low, refresh: 120, maxFps: 90).maxFps == 60, "a cap over the preset's rate raised it")
        #expect(MacScreenRdDocument.wish(.auto, refresh: 120, maxFps: 15).maxFps == 15, "the cap is not floored at 30")
        #expect(MacScreenRdDocument.wish(.auto, refresh: 120).maxFps == 120, "no cap changed the rate")
    }
}

/// Customize's bitrate cap and cursor ride the offer; the defaults add no line (today's offer).
struct MacScreenRdCustomizeTests {
    @Test func customizeWishesRoundTripAndDefaultsAddNothing() throws {
        var document = MacScreenRdDocument(key: String(repeating: "ab", count: 32))
        document.customize(ScreenPreferences())
        #expect(!document.text.contains("max-kbps") && !document.text.contains("cmux-rd-cursor"))
        document.customize(ScreenPreferences(maxKbps: 10_000, showCursorInStream: false))
        #expect(document.text.contains("a=cmux-rd-max-kbps:10000\r\n"))
        #expect(document.text.contains("a=cmux-rd-cursor:0\r\n"))
        let parsed = try #require(MacScreenRdDocument(text: document.text))
        #expect(parsed == document)
    }
}

/// Screen Sharing Profile (`remote.screenSharingProfile`): Ultra travels in the offer as
/// `a=cmux-rd-encode-profile:ultra` (cmux-hub-host rd_doc.rs); Balanced sends no line.
struct MacScreenRdEncodeProfileTests {
    private let key = String(repeating: "ab", count: 32)

    @Test func anUltraOfferRoundTripsItsEncodeProfile() throws {
        var offer = MacScreenRdDocument(key: key)
        offer.maxFps = 120
        offer.encodeProfile = "ultra"
        #expect(offer.text.contains("\r\na=cmux-rd-encode-profile:ultra\r\n"))
        let parsed = try #require(MacScreenRdDocument(text: offer.text))
        #expect(parsed == offer)
        #expect(parsed.encodeProfile == "ultra")
    }

    @Test func aBalancedOfferSendsNoProfileLine() throws {
        var offer = MacScreenRdDocument(key: key)
        offer.encodeProfile = MacScreenPages.encodeProfile(ScreenSharingProfile.balanced)
        #expect(!offer.text.contains("encode-profile"))
        #expect(try #require(MacScreenRdDocument(text: offer.text)).encodeProfile == nil)
        #expect(MacScreenPages.encodeProfile(ScreenSharingProfile.ultra) == "ultra")
        #expect(RemoteSettings().screenSharingProfile == .balanced, "Balanced stays the default")
    }
}

/// The app pane: `a=cmux-rd-window:<CGWindowID>` in the offer asks the host for one window instead of a display
/// (cmux-rd-proto rd_doc.rs, the same line); a display offer sends none, so an older host reads it as before.
struct MacScreenRdWindowPickTests {
    private let key = String(repeating: "ab", count: 32)

    @Test func aWindowOfferRoundTripsItsWindow() throws {
        var offer = MacScreenRdDocument(key: key)
        offer.window = 4242
        #expect(offer.text.contains("\r\na=cmux-rd-window:4242\r\n"))
        let parsed = try #require(MacScreenRdDocument(text: offer.text))
        #expect(parsed == offer)
        #expect(parsed.window == 4242)
    }

    @Test func aDisplayOfferNamesNoWindowAndWindowZeroIsNone() throws {
        let plain = MacScreenRdDocument(key: key).text
        #expect(!plain.contains("cmux-rd-window"))
        #expect(try #require(MacScreenRdDocument(text: plain + "a=cmux-rd-window:0\r\n")).window == nil)
    }
}
