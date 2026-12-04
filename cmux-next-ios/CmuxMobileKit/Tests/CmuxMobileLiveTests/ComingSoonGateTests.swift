#if canImport(CmuxMobileLinkFFI)
import Foundation
import Testing
@testable import CmuxMobileLive

/// The App Store pause's flag (`ComingSoonGate`, decided in Rust `coming_soon.rs`): fetched at
/// launch, the last answer stored and used at once (offline included), off on a first launch with
/// no network, and never shown to the App Review demo account.
@MainActor
@Suite struct ComingSoonGateTests {
    /// The flag endpoint, in memory: an answer (or a failure) and every request it got.
    final class FakeEndpoint: @unchecked Sendable { // crash-allow: lock-guarded
        private let lock = NSLock()
        private var answer: Result<(Int, String), URLError>
        private var seen: [URLRequest] = []

        init(_ answer: Result<(Int, String), URLError>) { self.answer = answer }

        var requests: [URLRequest] { lock.withLock { seen } }
        func set(_ answer: Result<(Int, String), URLError>) { lock.withLock { self.answer = answer } }

        var fetch: ComingSoonGate.Fetch {
            { [self] request in
                let answer = lock.withLock { seen.append(request); return self.answer }
                let (status, body) = try answer.get()
                guard let url = request.url,
                      let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
                else { throw URLError(.badURL) }
                return (Data(body.utf8), response)
            }
        }
    }

    static func config(_ flag: Bool?) -> String {
        let flags = flag.map { "{\"ios-coming-soon-enabled-release\":\($0)}" } ?? "{\"cmux-for-windows\":false}"
        return "{\"featureFlags\":\(flags),\"featureFlagPayloads\":{},\"errorsWhileComputingFlags\":false}"
    }

    /// A defaults suite with the developer switch at `remote`, so this DEBUG test build reads the
    /// flag as a release build does.
    func suite(cached: Bool? = nil, devSwitch: String? = "remote") throws -> (UserDefaults, String) {
        let name = "ComingSoonGateTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        if let cached { defaults.set(cached, forKey: ComingSoonGate.cacheKey) }
        if let devSwitch { defaults.set(devSwitch, forKey: ComingSoonGate.switchKey) }
        return (defaults, name)
    }

    func makeGate(_ defaults: UserDefaults, _ endpoint: FakeEndpoint) -> ComingSoonGate {
        ComingSoonGate(defaults: defaults, endpoint: URL(fileURLWithPath: "/client-config"),
                       fetch: endpoint.fetch)
    }

    @Test func flagOffShowsTheApp() async throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let gate = makeGate(defaults, FakeEndpoint(.success((200, Self.config(false)))))
        gate.start()
        await gate.refresh().value
        #expect(!gate.shows(exempt: false, devSwitch: "remote"))
        #expect(defaults.object(forKey: ComingSoonGate.cacheKey) as? Bool == false)
        #expect(gate.isSettled)
    }

    @Test func flagOnShowsComingSoon() async throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let gate = makeGate(defaults, FakeEndpoint(.success((200, Self.config(true)))))
        gate.start()
        await gate.refresh().value
        #expect(gate.shows(exempt: false, devSwitch: "remote"))
        #expect(defaults.object(forKey: ComingSoonGate.cacheKey) as? Bool == true)
    }

    @Test func flagOnWithTheReviewDemoAccountShowsTheApp() async throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let gate = makeGate(defaults, FakeEndpoint(.success((200, Self.config(true)))))
        gate.start()
        await gate.refresh().value
        #expect(!gate.shows(exempt: true, devSwitch: "remote"))
        #expect(!gate.shows(exempt: true, devSwitch: "on"))
    }

    @Test func aMissingFlagIsOff() async throws {
        // Production today: the flag is not created, so the answer does not name it.
        let (defaults, name) = try suite(cached: true)
        defer { defaults.removePersistentDomain(forName: name) }
        let gate = makeGate(defaults, FakeEndpoint(.success((200, Self.config(nil)))))
        gate.start()
        await gate.refresh().value
        #expect(!gate.shows(exempt: false, devSwitch: "remote"))
    }

    @Test func offlineWithAStoredAnswerUsesItAtOnce() async throws {
        let (defaults, name) = try suite(cached: true)
        defer { defaults.removePersistentDomain(forName: name) }
        let gate = makeGate(defaults, FakeEndpoint(.failure(URLError(.notConnectedToInternet))))
        gate.start()
        // Before any answer: the stored one applies, and launch does not wait.
        #expect(gate.isSettled)
        #expect(gate.shows(exempt: false, devSwitch: "remote"))
        await gate.refresh().value
        #expect(gate.shows(exempt: false, devSwitch: "remote"))
        #expect(defaults.object(forKey: ComingSoonGate.cacheKey) as? Bool == true)
    }

    @Test func anUnreadableAnswerKeepsTheStoredOne() async throws {
        let (defaults, name) = try suite(cached: true)
        defer { defaults.removePersistentDomain(forName: name) }
        let endpoint = FakeEndpoint(.success((503, "{\"error\":\"client_config_unavailable\"}")))
        let gate = makeGate(defaults, endpoint)
        gate.start()
        await gate.refresh().value
        #expect(gate.shows(exempt: false, devSwitch: "remote"))
        endpoint.set(.success((200, "<html>")))
        await gate.refresh().value
        #expect(gate.shows(exempt: false, devSwitch: "remote"))
        #expect(defaults.object(forKey: ComingSoonGate.cacheKey) as? Bool == true)
    }

    @Test func aFirstLaunchOfflineIsOff() async throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let gate = makeGate(defaults, FakeEndpoint(.failure(URLError(.notConnectedToInternet))))
        gate.start()
        // Nothing stored: launch holds the mark until an answer or the deadline.
        #expect(!gate.isSettled)
        await gate.refresh().value
        #expect(gate.isSettled)
        #expect(!gate.shows(exempt: false, devSwitch: "remote"))
        #expect(defaults.object(forKey: ComingSoonGate.cacheKey) == nil)
    }

    @Test func aLateAnswerAppliesLive() async throws {
        let (defaults, name) = try suite(cached: false)
        defer { defaults.removePersistentDomain(forName: name) }
        let endpoint = FakeEndpoint(.success((200, Self.config(false))))
        let gate = makeGate(defaults, endpoint)
        gate.start()
        await gate.refresh().value
        #expect(!gate.shows(exempt: false, devSwitch: "remote"))
        endpoint.set(.success((200, Self.config(true))))
        await gate.refresh().value
        #expect(gate.shows(exempt: false, devSwitch: "remote"))
    }

    @Test func aDeveloperBuildIsOffAndAsksNothingUnlessTheSwitchSays() async throws {
        let (defaults, name) = try suite(cached: true, devSwitch: nil)
        defer { defaults.removePersistentDomain(forName: name) }
        let endpoint = FakeEndpoint(.success((200, Self.config(true))))
        let gate = makeGate(defaults, endpoint)
        gate.start()
        #expect(gate.isSettled)
        #expect(endpoint.requests.isEmpty)
        #expect(!gate.shows(exempt: false, devSwitch: nil))
        #expect(!gate.shows(exempt: false, devSwitch: "off"))
        #expect(gate.shows(exempt: false, devSwitch: "on"))
    }

    @Test func theRequestNamesNoAccount() async throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let endpoint = FakeEndpoint(.success((200, Self.config(false))))
        let gate = makeGate(defaults, endpoint)
        await gate.refresh().value
        await gate.refresh().value
        let requests = endpoint.requests
        #expect(requests.count == 2)
        let request = try #require(requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == ComingSoonGate.launchDeadline)
        let firstBody = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: firstBody) as? [String: Any])
        let distinct = try #require(body["distinctId"] as? String)
        #expect(distinct.hasPrefix("ios-"))
        // One random id per install, the same on every ask.
        let secondBody = try #require(requests[1].httpBody)
        let second = try #require(try JSONSerialization.jsonObject(with: secondBody) as? [String: Any])
        #expect(second["distinctId"] as? String == distinct)
        let context = try #require(body["context"] as? [String: Any])
        let properties = try #require(context["personProperties"] as? [String: Any])
        #expect(properties["platform"] as? String == "ios")
        #expect(Set(properties.keys) == ["platform", "bundle_id", "app_version"])
    }

    @Test func aForegroundAsksAgainOnlyAfterTheInterval() async throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let endpoint = FakeEndpoint(.success((200, Self.config(false))))
        let gate = makeGate(defaults, endpoint)
        await gate.refresh().value
        gate.refreshIfStale()
        #expect(endpoint.requests.count == 1)
    }

    @Test func aStoredLaunchArgumentReads() {
        #expect(ComingSoonGate.storedBool("YES") == true)
        #expect(ComingSoonGate.storedBool("NO") == false)
        #expect(ComingSoonGate.storedBool(true) == true)
        #expect(ComingSoonGate.storedBool(NSNumber(value: false)) == false)
        #expect(ComingSoonGate.storedBool("maybe") == nil)
        #expect(ComingSoonGate.storedBool(nil) == nil)
    }
}
#endif
