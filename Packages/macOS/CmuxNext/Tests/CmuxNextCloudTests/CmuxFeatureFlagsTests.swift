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
                "onboarding-pricing-wall-release": { "key": "onboarding-pricing-wall-release", "value": true, "reason": "rule_match", "revision": 2 },
                "onboarding-mobile-qr-release": { "key": "onboarding-mobile-qr-release", "value": false, "reason": "fallthrough", "revision": 1 },
                "onboarding-cloud-release": { "key": "onboarding-cloud-release", "value": true, "reason": "override", "revision": 4 }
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

        // Before refresh, safe compiled defaults apply.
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

        // Telemetry off -> only the single /v1/flags/evaluate call was sent, zero exposures.
        let paths = recorded.withLock { $0.map { $0.url?.path ?? "" } }
        #expect(paths == ["/v1/flags/evaluate"])
    }

    @Test func environmentOverrideWinsOverRemoteAndDefaults() {
        let defaults = freshDefaults()
        let store = CmuxFeatureFlagsStore(
            apiBaseURL: { nil },
            defaults: defaults,
            environment: [CmuxFeatureFlagsStore.envOverrideKey: "onboarding-pricing-wall-release=true,onboarding-mobile-qr-release=1"]
        )
        #expect(store.bool(.onboardingPricingWall) == true)
        #expect(store.bool(.onboardingMobileQR) == true)
        #expect(store.bool(.onboardingCloud) == false)
    }

    @Test func lazyExposuresAreDedupedWhenTelemetryOptedIn() async throws {
        let defaults = freshDefaults()
        let (stream, cont) = AsyncStream<URLRequest>.makeStream()
        let transport = CmuxFeatureFlagsTransport { req in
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

        // Read the same flag twice -> only one exposure POST.
        _ = store.bool(.onboardingPricingWall)
        _ = store.bool(.onboardingPricingWall)
        var iter = stream.makeAsyncIterator()
        let first = await iter.next()
        #expect(first?.url?.path == "/v1/flags/exposures")
        let body = try JSONSerialization.jsonObject(with: first!.httpBody!) as? [String: Any]
        let exposures = body?["exposures"] as? [[String: Any]]
        #expect(exposures?.count == 1)
        #expect(exposures?.first?["key"] as? String == "onboarding-pricing-wall-release")
        cont.finish()
    }
}
