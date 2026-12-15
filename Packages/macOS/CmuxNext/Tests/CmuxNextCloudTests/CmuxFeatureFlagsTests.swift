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
        let recorded = Mutex<[URLRequest]>([])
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
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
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

        let paths = recorded.withLock { $0.map { $0.url?.path ?? "" } }
        #expect(paths == ["/v1/flags/evaluate"])
    }

    @Test func releaseGatesAreClosedOnReleaseChannelsUntilTheServerOpensThem() async {
        let cloudKey = CmuxFeatureFlag.cloudEnvironments.key
        let transport = CmuxFeatureFlagsTransport { req in
            let json = """
            {"env": "production", "etag": "\\"g1\\"", "evaluatedAt": "2026-12-09T00:00:00Z", "ttlSeconds": 300,
             "flags": {"\(cloudKey)": {"key": "\(cloudKey)", "value": true, "reason": "rule_match", "revision": 1}}}
            """
            return (Data(json.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        for channel in ["stable", "nightly", "rc"] {
            let store = CmuxFeatureFlagsStore(apiBaseURL: { URL(string: "https://cloud-api.cmux.dev") }, channel: channel,
                                              defaults: freshDefaults(), environment: [:], transport: transport)
            // Nothing fetched or cached: every gate closed, and every gate is sent explicitly.
            #expect(store.releaseGateValues() == ["cloudRelease": false, "particleInferenceRelease": false, "pricingRelease": false])
            #expect(await store.refresh())
            #expect(store.released(.cloudEnvironments))
            #expect(!store.released(.particleInference))
            #expect(!store.released(.pricing))
        }
    }

    /// cmux NEXT ships as the cmux app (`com.cmuxterm.app`, the 2.0.0 track), as cmux NEXT, and on nightly: every one
    /// is a release channel whose gates start closed. Only a DEV build (`.debug`) opens them without the server.
    @Test func everyShippedBundleIsAReleaseChannel() {
        for id in ["com.cmuxterm.app", "com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.nightly.cmux-next",
                   "com.cmuxterm.app.nightly.cmux-next-stable", "com.cmuxterm.app.rc", "com.cmuxterm.app.staging"] {
            let channel = CmuxFeatureFlagsStore.detectChannel(bundleID: id)
            #expect(channel != "dev", "\(id)")
            let store = CmuxFeatureFlagsStore(apiBaseURL: { nil }, channel: channel, defaults: freshDefaults(), environment: [:])
            #expect(store.releaseGateValues().values.allSatisfy { !$0 }, "\(id)")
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
        let (stream, cont) = AsyncStream<URLRequest>.makeStream()
        let transport = CmuxFeatureFlagsTransport { req in
            if req.url?.path == "/v1/flags/evaluate" {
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
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            }
            cont.yield(req)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!
            return (Data("{\"accepted\":1}".utf8), resp)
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
        #expect(first?.url?.path == "/v1/flags/exposures")
        let body = try JSONSerialization.jsonObject(with: first!.httpBody!) as? [String: Any]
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
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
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
        let (stream, cont) = AsyncStream<URLRequest>.makeStream()
        let transport = CmuxFeatureFlagsTransport { req in
            if req.url?.path == "/v1/flags/evaluate" {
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
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            }
            cont.yield(req)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!
            return (Data("{\"accepted\":1}".utf8), resp)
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
        #expect(req.url?.path == "/v1/flags/events")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tok_verified_123")
        let body = try #require(try JSONSerialization.jsonObject(with: req.httpBody!) as? [String: Any])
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
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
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
}
