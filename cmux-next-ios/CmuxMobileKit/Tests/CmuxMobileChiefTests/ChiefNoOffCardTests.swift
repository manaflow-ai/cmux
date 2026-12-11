import Foundation
import Testing
@testable import CmuxMobileChief

/// I37 (Aziz, 2026-12-03): Home never shows a "Chief Is Off" card ("i hate this, remove it
/// completely"; "chief should always be turned on") nor "Couldn't reach Cloud Chief. Check your
/// connection." ("don't show it ever"). A brain that is off and a look that failed leave Home's
/// Chief line empty (``ChiefSources/homeNote``); a failed look is tried again by itself. These
/// fail if either state can reach Home again.
@MainActor
@Suite(.serialized) struct ChiefNoOffCardTests {
    static let hosted = "agent_01HZZZZZZZZZZZZZZZZZZZZZZZ"

    // MARK: Home's line

    static let chief = CloudChief(id: hosted, displayName: "Chief", isDefault: true, mainConversation: "conv_dm_1", rev: 1, brainPlace: nil)

    private func sources() -> ChiefSources {
        let mac = ChiefSession(backend: ChiefOfflineBackend(), clock: ImmediateClock())
        let cloud = ChiefSession(backend: ChiefOfflineBackend(), clock: ImmediateClock())
        return ChiefSources(mac: mac, cloud: cloud,
                            selection: UserDefaults(suiteName: "ChiefNoOffCardTests.\(UUID().uuidString)") ?? .standard)
    }

    @Test func aBrainThatIsOffShowsNothingOnHome() {
        let sources = sources()
        sources.cloudState = .unavailable("Cloud Chief is turned off.", .brainOff(Self.chief))
        #expect(sources.homeNote == nil)
    }

    @Test func aFailedLookShowsNothingOnHome() {
        let sources = sources()
        sources.cloudState = .unavailable(ChiefSources.unavailableNow, .retry)
        #expect(sources.homeNote == nil)
        sources.cloudState = .unavailable("You're offline. Connect to the internet and try again.", .retry)
        #expect(sources.homeNote == nil)
    }

    /// The lines that stay: something to do (Create), or a Cloud Chief that will not come here.
    @Test func onlyCreateAndNotOnThisServerShowALine() {
        let sources = sources()
        sources.cloudState = .unavailable("You don't have a Cloud Chief yet.", .create)
        #expect(sources.homeNote == "You don't have a Cloud Chief yet.")
        sources.cloudState = .unavailable(ChiefSources.notOnThisServer, nil)
        #expect(sources.homeNote == ChiefSources.notOnThisServer)
        sources.cloudState = .ready(Self.chief)
        #expect(sources.homeNote == nil)
        sources.cloudState = .off
        #expect(sources.homeNote == nil)
    }

    @Test func aFailedLookIsTriedAgainByItselfLaterEachTime() {
        #expect(ChiefSources.retryDelay(attempt: 0) == .seconds(15))
        #expect(ChiefSources.retryDelay(attempt: 1) == .seconds(30))
        #expect(ChiefSources.retryDelay(attempt: 3) == .seconds(120))
        #expect(ChiefSources.retryDelay(attempt: 5) == .seconds(300))
        #expect(ChiefSources.retryDelay(attempt: 40) == .seconds(300))
        #expect(ChiefSources.retryDelay(attempt: -1) == .seconds(15))
    }

    // MARK: Over the service

    final class Service: URLProtocol, @unchecked Sendable {
        /// nil: the request fails as with no network.
        nonisolated(unsafe) static var routes: [String: (status: Int, body: String)?] = [:]
        nonisolated(unsafe) static var seen: [String] = []
        static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let key = "\(request.httpMethod ?? "") \(request.url?.path ?? "")"
            let answer = Self.lock.withLock {
                Self.seen.append(key)
                return Self.routes[key] ?? nil
            }
            guard let answer else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, // crash-allow: test stub
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        static func reset(_ routes: [String: (status: Int, body: String)?]) {
            lock.withLock {
                self.routes = routes
                seen = []
            }
        }
    }

    private func http() -> ChiefCloudHTTP {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Service.self]
        return ChiefCloudHTTP(base: URL(string: "https://cloud-api-staging.cmux.dev")!, // crash-allow: test literal
                              accessToken: { _ in "token" }, session: URLSession(configuration: configuration))
    }

    static let list = #"{"ok":true,"value":{"chiefs":[{"id":"\#(hosted)","display_name":"Chief","is_default":true,"main_conversation":"conv_dm_1","rev":1}]}}"#

    /// The old banner's case: no network. The look says `.retry`, and Home says nothing.
    @Test func noNetworkIsARetryHomeDoesNotShow() async {
        Service.reset([:])
        let found = await ChiefSources.lookUp(http(), selected: nil)
        guard case let .unavailable(reason, action, _, _) = found else {
            Issue.record("expected unavailable, got \(found)")
            return
        }
        #expect(action == .retry)
        #expect(!reason.contains("Couldn't reach Cloud Chief"))
        let sources = sources()
        sources.cloudState = .unavailable(reason, action)
        #expect(sources.homeNote == nil)
    }

    /// A brain that is off reads as `.brainOff`, and the read never turns it on (no PUT).
    @Test func aBrainOffReadsAsBrainOffAndTheReadTurnsNothingOn() async {
        Service.reset([
            "POST /v1/read": (200, Self.list),
            "GET /v1/chiefs/\(Self.hosted)/brain": (200, #"{"ok":true,"value":{"config":{"enabled":false}}}"#),
        ])
        let found = await ChiefSources.lookUp(http(), selected: nil)
        guard case let .unavailable(_, action, _, _) = found else {
            Issue.record("expected unavailable, got \(found)")
            return
        }
        #expect(action == .brainOff(Self.chief))
        let sent = Service.lock.withLock { Service.seen }
        #expect(!sent.contains(where: { $0.hasPrefix("PUT ") }))
    }

    /// A working Cloud Chief stays Home's Chief through a failed look: with no banner any more,
    /// a blip must not swap Home to the Mac Chief either.
    @Test func aFailedLookNeverTakesDownAWorkingCloudChief() {
        let sources = sources()
        sources.cloudState = .ready(Self.chief)
        sources.apply(.unavailable("You're offline. Connect to the internet and try again.", .retry, chiefs: nil, brains: nil),
                      userID: "user_test", http: http())
        #expect(sources.cloudState == .ready(Self.chief))
        #expect(sources.homeNote == nil)
        sources.stop()
    }

    /// New Chief still turns its new Chief's brain on (the person's own Create); a refused turn-on
    /// says nothing on Home, and no red line either.
    @Test func newChiefTurnsItsBrainOnAndARefusalSaysNothing() async {
        let made = "agent_01HXXXXXXXXXXXXXXXXXXXXXXX"
        Service.reset([
            "POST /v1/ops": (200, #"{"ok":true,"value":{"id":"\#(made)","rev":1,"display_name":"nee","main_conversation":"conv_dm_2"}}"#),
            "PUT /v1/chiefs/\(made)/brain": (403, #"{"error":{"code":"chief_claude_unavailable","message":"Claude is not enabled for this owner"}}"#),
        ])
        let sources = sources()
        sources.http = http()
        sources.showDemoCloudChief(named: "Atlas", brains: true)
        await sources.createChief(named: "nee")
        let sent = Service.lock.withLock { Service.seen }
        #expect(sent == ["POST /v1/ops", "PUT /v1/chiefs/\(made)/brain"])
        #expect(sources.changeError == nil)
        #expect(sources.creatingChief == nil)
        #expect(!sources.isChanging)
    }
}
