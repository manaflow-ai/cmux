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
        #expect(store.bool(.onboardingMobileQR) == false)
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

    @Test func environmentOverrideWinsOverRemoteAndDefaults() {
        let defaults = freshDefaults()
        let pricingKey = CmuxFeatureFlag.onboardingPricingWall.key
        let qrKey = CmuxFeatureFlag.onboardingMobileQR.key
        let store = CmuxFeatureFlagsStore(
            apiBaseURL: { nil },
            defaults: defaults,
            environment: [CmuxFeatureFlagsStore.envOverrideKey: "\(pricingKey)=true,\(qrKey)=1"]
        )
        #expect(store.bool(.onboardingPricingWall) == true)
        #expect(store.bool(.onboardingMobileQR) == true)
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
}
