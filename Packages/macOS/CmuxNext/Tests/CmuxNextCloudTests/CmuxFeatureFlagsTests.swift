import CmuxNextCloud
import CmuxNextCompat
import Foundation
import Testing

@MainActor @Suite(.serialized)
struct CmuxFeatureFlagsTests {
    private func freshDefaults() -> UserDefaults {
        let suite = "test.cmux.flags.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    @Test func defaultsWhenOfflineAndRefreshesAndCachesFromEdge() async throws {
        let defaults = freshDefaults()
        let pricingKey = CmuxFeatureFlag.onboardingPricingWall.key
        let qrKey = CmuxFeatureFlag.onboardingMobileQR.key
        let cloudKey = CmuxFeatureFlag.onboardingCloud.key
        let recorded = Mutex<[CmuxFeatureFlagsCall]>([])
        let transport = CmuxFeatureFlagsTransport { req in
            recorded.withLock { $0.append(req) }
            let json = """
            {
              "env": "staging",
              "etag": "\\"abc123\\"",
              "evaluatedAt": "2026-12-07T12:00:00Z",
              "ttlSeconds": 300,
              "flags": {
                "\(pricingKey)": { "key": "\(pricingKey)", "value": true, "reason": "rule_match", "revision": 2 },
                "\(qrKey)": { "key": "\(qrKey)", "value": false, "reason": "fallthrough", "revision": 1 },
                "\(cloudKey)": { "key": "\(cloudKey)", "value": true, "reason": "override", "revision": 4 }
              }
            }
            """
            return (200, Data(json.utf8))
        }

        let store = CmuxFeatureFlagsStore(
            apiBaseURL: { URL(string: "https://cloud-api-staging.cmux.dev") },
            telemetryAllowed: { false },
            channel: "nightly",
            appVersion: "0.95.0",
            defaults: defaults,
            environment: [:],
            transport: transport
        )

        #expect(store.bool(.onboardingPricingWall) == false)
        #expect(store.bool(.onboardingMobileQR) == true)
        #expect(store.bool(.onboardingCloud) == false)

        let ok = await store.refresh()
        #expect(ok)
        #expect(store.hasLoadedRemote)
        #expect(store.bool(.onboardingPricingWall) == true)
        #expect(store.bool(.onboardingMobileQR) == false)
        #expect(store.bool(.onboardingCloud) == true)

        // A new store reading the same defaults starts hydrated from cache without network.
        let offline = CmuxFeatureFlagsStore(
            apiBaseURL: { nil },
            telemetryAllowed: { false },
            channel: "nightly",
            appVersion: "0.95.0",
            defaults: defaults,
            environment: [:],
            transport: transport
        )
        #expect(offline.bool(.onboardingPricingWall) == true)
        #expect(offline.bool(.onboardingCloud) == true)

        let paths = recorded.withLock { $0.map(\.route) }
        #expect(paths == ["evaluate"])
    }

    @Test func releaseChannelsUseEachGatesDefaultWhenAbsent() async {
        let cloudKey = CmuxFeatureFlag.cloudEnvironments.key
        let transport = CmuxFeatureFlagsTransport { req in
            let json = """
            {"env": "production", "etag": "\\"g1\\"", "evaluatedAt": "2026-12-09T00:00:00Z", "ttlSeconds": 300,
             "flags": {"\(cloudKey)": {"key": "\(cloudKey)", "value": true, "reason": "rule_match", "revision": 1}}}
            """
            return (200, Data(json.utf8))
        }
        for channel in ["stable", "nightly", "rc"] {
            let store = CmuxFeatureFlagsStore(apiBaseURL: { URL(string: "https://cloud-api.cmux.dev") }, channel: channel,
                                              defaults: freshDefaults(), environment: [:], transport: transport)
            // Nothing fetched or cached: Particle uses its public fallback, and every gate is sent explicitly.
            #expect(store.releaseGateValues() == ["cloudRelease": false, "particleInferenceRelease": true, "pricingRelease": false])
            #expect(await store.refresh())
            #expect(store.released(.cloudEnvironments))
            #expect(store.released(.particleInference))
            #expect(!store.released(.pricing))
        }
    }

    @Test(arguments: ["stable", "nightly", "rc", "dev"])
    func particleUsesItsPublicFallbackOnlyWhenTheFlagIsMissing(channel: String) async {
        let particle = CmuxFeatureFlag.particleInference.key
        let cloud = CmuxFeatureFlag.cloudEnvironments.key
        let pricing = CmuxFeatureFlag.pricing.key
        let decisions = [("not_found", "false", true), ("rule_match", "false", false), ("override", "false", false),
                         ("fallthrough", "false", false), ("rule_match", "true", true), ("rule_match", "null", false)]
        for (reason, value, expected) in decisions {
            let defaults = freshDefaults()
            let token = reason == "override" ? "test-account" : nil
            let transport = CmuxFeatureFlagsTransport { request in
                #expect(request.credential == (token ?? ""))
                let json = """
                {"env":"production","etag":"fixture","evaluatedAt":"2026-12-15T00:00:00Z","ttlSeconds":300,
                 "flags":{
                    "\(particle)":{"key":"\(particle)","value":\(value),"reason":"\(reason)","revision":\(reason == "not_found" ? 0 : 4)},
                    "\(cloud)":{"key":"\(cloud)","value":false,"reason":"rule_match","revision":1},
                    "\(pricing)":{"key":"\(pricing)","value":false,"reason":"rule_match","revision":1}},
                 "featureFlags":{"\(particle)":\(value)}}
                """
                return (200, Data(json.utf8))
            }
            let store = CmuxFeatureFlagsStore(apiBaseURL: { URL(string: "https://cloud-api.cmux.dev") },
                                              accessToken: { token }, channel: channel, defaults: defaults,
                                              environment: [:], transport: transport)
            #expect(await store.refresh())
            #expect(store.released(.particleInference) == expected)
            #expect(store.bool(.particleInference) == expected)
            #expect(store.released(.cloudEnvironments) == (channel == "dev"))
            #expect(store.released(.pricing) == (channel == "dev"))
            let cached = CmuxFeatureFlagsStore(apiBaseURL: { nil }, channel: channel, defaults: defaults, environment: [:])
            #expect(cached.releaseGateValues()["particleInferenceRelease"] == expected)
            let disabled = CmuxFeatureFlagsStore(apiBaseURL: { nil }, channel: channel, defaults: defaults,
                                                 environment: ["CMUX_FEATURE_FLAGS": "\(particle)=false"])
            #expect(!disabled.released(.particleInference))
        }
    }

    /// Every shipped bundle uses release defaults. Only a DEV build opens Cloud and pricing without the server.
    @Test func everyShippedBundleIsAReleaseChannel() {
        for id in ["com.cmuxterm.app", "com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.nightly.cmux-next",
                   "com.cmuxterm.app.nightly.cmux-next-stable", "com.cmuxterm.app.rc", "com.cmuxterm.app.staging"] {
            let channel = CmuxFeatureFlagsStore.detectChannel(bundleID: id)
            #expect(channel != "dev", "\(id)")
            let store = CmuxFeatureFlagsStore(apiBaseURL: { nil }, channel: channel, defaults: freshDefaults(), environment: [:])
            #expect(!store.released(.cloudEnvironments), "\(id) cloud")
            #expect(store.released(.particleInference), "\(id) particle fallback")
            #expect(!store.released(.pricing), "\(id) pricing")
        }
        #expect(CmuxFeatureFlagsStore.detectChannel(bundleID: "com.cmuxterm.app.debug.my-tag") == "dev")
    }

    @Test func releaseGatesStayOpenInDevBuildsAndFollowTheEnvironmentOverride() {
        let dev = CmuxFeatureFlagsStore(apiBaseURL: { nil }, channel: "dev", defaults: freshDefaults(), environment: [:])
        #expect(dev.releaseGateValues().values.allSatisfy { $0 })
        let overridden = CmuxFeatureFlagsStore(apiBaseURL: { nil }, channel: "stable", defaults: freshDefaults(),
                                               environment: ["CMUX_FEATURE_FLAGS": "\(CmuxFeatureFlag.pricing.key)=true"])
        #expect(overridden.released(.pricing))
        #expect(!overridden.released(.cloudEnvironments))
        let devOff = CmuxFeatureFlagsStore(apiBaseURL: { nil }, channel: "dev", defaults: freshDefaults(),
                                           environment: ["CMUX_FEATURE_FLAGS": "\(CmuxFeatureFlag.cloudEnvironments.key)=false"])
        #expect(!devOff.released(.cloudEnvironments))
    }

    @Test func environmentOverrideWinsOverRemoteAndDefaults() {
        let defaults = freshDefaults()
        let pricingKey = CmuxFeatureFlag.onboardingPricingWall.key
        let qrKey = CmuxFeatureFlag.onboardingMobileQR.key
        let store = CmuxFeatureFlagsStore(
            apiBaseURL: { nil },
            defaults: defaults,
            environment: [CmuxFeatureFlagsStore.envOverrideKey: "\(pricingKey)=true,\(qrKey)=0"]
        )
        #expect(store.bool(.onboardingPricingWall) == true)
        #expect(store.bool(.onboardingMobileQR) == false)
        #expect(store.bool(.onboardingCloud) == false)
    }

    @Test func lazyExposuresAreDedupedWhenTelemetryOptedIn() async throws {
        let defaults = freshDefaults()
        let pricingKey = CmuxFeatureFlag.onboardingPricingWall.key
        let (stream, cont) = AsyncStream<CmuxFeatureFlagsCall>.makeStream()
        let transport = CmuxFeatureFlagsTransport { req in
            if req.route == "evaluate" {
                let json = """
                {
                  "env": "production",
                  "etag": "\\"e1\\"",
                  "evaluatedAt": "2026-12-07T12:00:00Z",
                  "ttlSeconds": 300,
                  "flags": {
                    "\(pricingKey)": { "key": "\(pricingKey)", "value": true, "reason": "rule_match", "revision": 2 }
                  }
                }
                """
                return (200, Data(json.utf8))
            }
            cont.yield(req)
            return (202, Data("{\"accepted\":1}".utf8))
        }
        let store = CmuxFeatureFlagsStore(
            apiBaseURL: { URL(string: "https://cloud-api.cmux.dev") },
            telemetryAllowed: { true },
            channel: "stable",
            appVersion: "1.0.0",
            defaults: defaults,
            environment: [:],
            transport: transport
        )

        #expect(await store.refresh())
        // Read the same flag twice -> only one exposure POST.
        #expect(store.bool(.onboardingPricingWall) == true)
        #expect(store.bool(.onboardingPricingWall) == true)
        var iter = stream.makeAsyncIterator()
        let first = await iter.next()
        #expect(first?.route == "exposures")
        let body = try JSONSerialization.jsonObject(with: first!.body) as? [String: Any]
        let exposures = body?["exposures"] as? [[String: Any]]
        #expect(exposures?.count == 1)
        #expect(exposures?.first?["key"] as? String == pricingKey)
        cont.finish()
    }

    @Test func liveToggleNotifiesObserversAndFlipsBackAndForth() async {
        let defaults = freshDefaults()
        let pricingKey = CmuxFeatureFlag.onboardingPricingWall.key
        let qrKey = CmuxFeatureFlag.onboardingMobileQR.key
        let cloudKey = CmuxFeatureFlag.onboardingCloud.key
        let remoteOn = Mutex<Bool>(false)
        let transport = CmuxFeatureFlagsTransport { req in
            let on = remoteOn.withLock { $0 }
            let json = """
            {
              "env": "production",
              "etag": "\\"\(on ? "rev2" : "rev3")\\"",
              "evaluatedAt": "2026-12-08T05:00:00Z",
              "ttlSeconds": 300,
              "flags": {
                "\(pricingKey)": { "key": "\(pricingKey)", "value": \(on), "reason": "fallthrough", "revision": \(on ? 2 : 3) },
                "\(qrKey)": { "key": "\(qrKey)", "value": \(on), "reason": "fallthrough", "revision": \(on ? 2 : 3) },
                "\(cloudKey)": { "key": "\(cloudKey)", "value": \(on), "reason": "fallthrough", "revision": \(on ? 2 : 3) }
              }
            }
            """
            return (200, Data(json.utf8))
        }
        let store = CmuxFeatureFlagsStore(
            apiBaseURL: { URL(string: "https://cloud-api.cmux.dev") },
            telemetryAllowed: { false },
            channel: "nightly",
            appVersion: "2.0.0",
            defaults: defaults,
            environment: [:],
            transport: transport
        )
        var updates = 0
        let unsub = store.observeUpdates { updates += 1 }
        defer { unsub() }

        #expect(await store.refresh())
        #expect(store.peekBool(.onboardingPricingWall) == false)
        #expect(updates == 1)

        remoteOn.withLock { $0 = true }
        #expect(await store.refresh())
        #expect(store.peekBool(.onboardingPricingWall) == true)
        #expect(store.peekBool(.onboardingMobileQR) == true)
        #expect(store.peekBool(.onboardingCloud) == true)
        #expect(updates == 2)

        remoteOn.withLock { $0 = false }
        #expect(await store.refresh())
        #expect(store.peekBool(.onboardingPricingWall) == false)
        #expect(store.peekBool(.onboardingMobileQR) == false)
        #expect(store.peekBool(.onboardingCloud) == false)
        #expect(updates == 3)
    }

    @Test func productEventsAndExposuresCarrySentryCorrelationAndBearerToken() async throws {
        let defaults = freshDefaults()
        let pricingKey = CmuxFeatureFlag.onboardingPricingWall.key
        let (stream, cont) = AsyncStream<CmuxFeatureFlagsCall>.makeStream()
        let transport = CmuxFeatureFlagsTransport { req in
            if req.route == "evaluate" {
                let json = """
                {
                  "env": "production",
                  "etag": "\\"e9\\"",
                  "evaluatedAt": "2026-12-08T12:00:00Z",
                  "ttlSeconds": 300,
                  "flags": {
                    "\(pricingKey)": { "key": "\(pricingKey)", "value": true, "reason": "rule_match", "revision": 5 }
                  }
                }
                """
                return (200, Data(json.utf8))
            }
            cont.yield(req)
            return (202, Data("{\"accepted\":1}".utf8))
        }
        let store = CmuxFeatureFlagsStore(
            apiBaseURL: { URL(string: "https://cloud-api.cmux.dev") },
            accessToken: { "tok_verified_123" },
            telemetryAllowed: { true },
            crashInstallID: "11111111-2222-3333-4444-555555555555",
            commit: "abcdef0123456789deadbeef",
            channel: "nightly",
            appVersion: "2.0.0",
            defaults: defaults,
            environment: [:],
            transport: transport
        )

        #expect(await store.refresh())
        #expect(store.effectiveBooleanFlags().map(\.key) == [pricingKey])
        store.trackEvent(CmuxFlagAnalyticsEvent.onboardingStageViewed.rawValue, properties: ["stage": "pricing_wall", "active_stage_count": "8"])

        var iter = stream.makeAsyncIterator()
        let req = try #require(await iter.next())
        #expect(req.route == "events")
        #expect(req.credential == "tok_verified_123")
        let body = try #require(try JSONSerialization.jsonObject(with: req.body) as? [String: Any])
        #expect(body["crashInstallId"] as? String == "11111111-2222-3333-4444-555555555555")
        #expect(body["commit"] as? String == "abcdef012345")
        let flags = try #require(body["flags"] as? [String: Any])
        #expect(flags[pricingKey] as? Bool == true)
        let events = try #require(body["events"] as? [[String: Any]])
        #expect(events.first?["event"] as? String == "onboarding_stage_viewed")
        cont.finish()
    }

    @Test func onboardingMobileQRURLDefaultsRefreshesPrefersValueOverVariantAndHonorsOverride() async {
        let defaults = freshDefaults()
        let qrURLKey = CmuxFeatureFlag.onboardingMobileQRURL.key
        let remoteURL = "https://testflight.apple.com/join/Custom99"
        let transport = CmuxFeatureFlagsTransport { req in
            let json = """
            {
              "env": "production",
              "etag": "\\"qr1\\"",
              "evaluatedAt": "2026-12-09T12:00:00Z",
              "ttlSeconds": 300,
              "flags": {
                "\(qrURLKey)": { "key": "\(qrURLKey)", "value": "\(remoteURL)", "variant": "beta-v2", "reason": "rule_match", "revision": 3 }
              }
            }
            """
            return (200, Data(json.utf8))
        }

        let store = CmuxFeatureFlagsStore(
            apiBaseURL: { URL(string: "https://cloud-api.cmux.dev") },
            telemetryAllowed: { false },
            channel: "nightly",
            appVersion: "2.0.0",
            defaults: defaults,
            environment: [:],
            transport: transport
        )

        #expect(store.peekString(.onboardingMobileQRURL) == "https://apps.apple.com/us/app/cmux/id6783338052")
        #expect(await store.refresh())
        #expect(store.peekString(.onboardingMobileQRURL) == remoteURL)
        #expect(store.string(.onboardingMobileQRURL) == remoteURL)

        let overrideURL = "https://testflight.apple.com/join/LocalTest"
        let overridden = CmuxFeatureFlagsStore(
            apiBaseURL: { nil },
            defaults: freshDefaults(),
            environment: [CmuxFeatureFlagsStore.envOverrideKey: "\(qrURLKey)=\(overrideURL)"]
        )
        #expect(overridden.peekString(.onboardingMobileQRURL) == overrideURL)
        #expect(overridden.string(.onboardingMobileQRURL) == overrideURL)
    }

    /// Each flags request goes to the daemon's `cloud.owner.flags`: the route, the body as the app's JSON text, the
    /// app's version on the evaluation, no team, and an empty credential signed out (Rust then sends no
    /// Authorization); a refusal is an answer, never a snapshot.
    @Test(.timeLimit(.minutes(1))) func flagsRequestsGoThroughTheDaemonsOwnerFlagsCall() async throws {
        let pricingKey = CmuxFeatureFlag.onboardingPricingWall.key
        let snapshot = #"{"env":"production","etag":"e1","evaluatedAt":"2026-12-10T00:00:00Z","ttlSeconds":300,"flags":{"\#(pricingKey)":{"key":"\#(pricingKey)","value":true,"reason":"rule_match","revision":3}}}"#
        let (requests, received) = AsyncStream<Data>.makeStream()
        defer { received.finish() }
        var sent = requests.makeAsyncIterator()
        let status = Mutex(200)
        let run: CloudAccountAPI.Run = { input, _ in
            let request = try #require(try JSONSerialization.jsonObject(with: input) as? [String: Any])
            received.yield(input)
            let body = request["args"].flatMap { ($0 as? [String: Any])?["route"] as? String } == "evaluate" ? snapshot : "{}"
            let answer: [String: Any] = ["ok": true, "body": ["status": status.withLock { $0 }, "body": body]]
            return try JSONSerialization.data(withJSONObject: answer)
        }
        let token = Mutex<String?>(nil)
        let store = CmuxFeatureFlagsStore(
            apiBaseURL: { URL(string: "https://cloud-api.cmux.dev") },
            accessToken: { token.withLock { $0 } },
            telemetryAllowed: { true },
            channel: "stable",
            appVersion: "1.2.3",
            defaults: freshDefaults(),
            environment: [:],
            transport: .daemon(machineIO: { nil }, run: run)
        )

        #expect(await store.refresh())
        // Inspect the snapshot without queuing an exposure ahead of the explicit signed-in event.
        #expect(store.peekBool(.onboardingPricingWall) == true)
        let decode = { (data: Data) throws -> [String: Any] in try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any]) }
        let evaluate = try decode(try #require(await sent.next()))
        #expect(evaluate["call"] as? String == "owner.flags")
        #expect(evaluate["auth"] as? String == "owner")
        #expect(evaluate["api"] as? String == "https://cloud-api.cmux.dev")
        #expect(evaluate["credential"] as? String == "")
        #expect(evaluate["team"] == nil)
        let args = try #require(evaluate["args"] as? [String: Any])
        #expect(args["route"] as? String == "evaluate")
        #expect(args["client_version"] as? String == "1.2.3")
        #expect(args["timeout_ms"] as? Int == 5_000)
        let bodyJSON = try #require(args["body_json"] as? String)
        let payload = try #require(try JSONSerialization.jsonObject(with: Data(bodyJSON.utf8)) as? [String: Any])
        #expect(payload["appVersion"] as? String == "1.2.3")
        #expect(payload["platform"] as? String == "macos")

        // Signed in, the event carries the session; Rust sends it as the bearer.
        token.withLock { $0 = "tok_session" }
        store.trackEvent(CmuxFlagAnalyticsEvent.onboardingStarted.rawValue)
        let event = try decode(try #require(await sent.next()))
        #expect(event["call"] as? String == "owner.flags")
        #expect(event["credential"] as? String == "tok_session")
        let eventArgs = try #require(event["args"] as? [String: Any])
        #expect(eventArgs["route"] as? String == "events")
        #expect(eventArgs["client_version"] == nil)

        // A refusal keeps the last snapshot.
        status.withLock { $0 = 503 }
        #expect(await store.refresh() == false)
        #expect(store.peekBool(.onboardingPricingWall) == true)
    }
}
