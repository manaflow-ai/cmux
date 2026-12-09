@testable import CmuxNextBrowser
import CryptoKit
import Foundation
import Testing
import WebKit

@MainActor
@Suite struct SafeBrowsingTests {
    private actor FakeBackend: SafeBrowsingBackend {
        var requests: [[Data]] = []
        var handler: @Sendable ([Data]) async throws -> SafeBrowsingSearchResult

        init(handler: @escaping @Sendable ([Data]) async throws -> SafeBrowsingSearchResult) {
            self.handler = handler
        }

        func search(prefixes: [Data]) async throws -> SafeBrowsingSearchResult {
            requests.append(prefixes)
            return try await handler(prefixes)
        }

        func requestCount() -> Int { requests.count }
    }

    @Test func canonicalizesURLAndGeneratesSpecExpressions() throws {
        let parsed = try #require(SafeBrowsingURL("HTTP://%31%36%38%2e%31%38%38%2e%39%39%2e%32%36:8080/a/../b//c%2525d?q=1#frag"))
        #expect(parsed.scheme == "http")
        #expect(parsed.host == "168.188.99.26")
        #expect(parsed.hostIsAddress)
        #expect(parsed.path == "/b/c%25d")
        #expect(parsed.query == "q=1")
        #expect(parsed.expressions.contains("168.188.99.26/b/c%25d?q=1"))
        #expect(parsed.expressions.contains("168.188.99.26/b/"))
        #expect(parsed.expressions.contains("168.188.99.26/"))
        #expect(!parsed.expressions.contains("99.26/"))

        let deep = try #require(SafeBrowsingURL("https://a.b.c.d.e.example.com/1/2/3/4/page.html?x=1"))
        #expect(!deep.hostIsAddress)
        #expect(deep.expressions.contains("a.b.c.d.e.example.com/1/2/3/4/page.html?x=1"))
        #expect(deep.expressions.contains("example.com/"))
        #expect(!deep.expressions.contains("com/"))
        #expect(deep.expressions.count <= 30)
    }

    @Test func decodesV5AndWebRiskWireResponses() throws {
        let hash = Data(repeating: 0xAB, count: 32)
        let canaryHash = Data(repeating: 0xCD, count: 32)
        let v5JSON = """
        {
          "fullHashes": [
            {
              "fullHash": "\(hash.base64EncodedString())",
              "fullHashDetails": [
                {"threatType": "SOCIAL_ENGINEERING", "attributes": ["FRAME_ONLY"]},
                {"threatType": "MALWARE", "attributes": ["UNKNOWN_ATTR"]}
              ]
            },
            {
              "fullHash": "\(canaryHash.base64EncodedString())",
              "fullHashDetails": [
                {"threatType": "MALWARE", "attributes": ["CANARY"]}
              ]
            }
          ],
          "cacheDuration": "600s"
        }
        """
        let v5 = try SafeBrowsingHTTPBackend.decodeV5(Data(v5JSON.utf8))
        #expect(v5.cacheDuration == .seconds(600))
        #expect(v5.matches.count == 1)
        #expect(v5.matches[0].fullHash == hash)
        #expect(v5.matches[0].threats == [.socialEngineering])
        #expect(v5.matches[0].frameOnly)

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let webRiskJSON = """
        {
          "threats": [
            {
              "threatTypes": ["MALWARE", "SOCIAL_ENGINEERING_EXTENDED_COVERAGE"],
              "hash": "\(hash.base64EncodedString())",
              "expireTime": "2023-11-14T22:23:20Z"
            }
          ],
          "negativeExpireTime": "2023-11-14T22:33:20Z"
        }
        """
        let wr = try SafeBrowsingHTTPBackend.decodeWebRisk(Data(webRiskJSON.utf8), now: now)
        #expect(wr.matches.count == 1)
        #expect(wr.matches[0].threats == [.malware, .socialEngineering])
        #expect(wr.cacheDuration == .seconds(600))

        let fractionalJSON = """
        {
          "threats": [
            {
              "threatTypes": ["MALWARE"],
              "hash": "\(hash.base64EncodedString())",
              "expireTime": "2023-11-14T22:23:20.500Z"
            }
          ],
          "negativeExpireTime": "2023-11-14T22:33:20.250Z"
        }
        """
        let wrFrac = try SafeBrowsingHTTPBackend.decodeWebRisk(Data(fractionalJSON.utf8), now: now)
        #expect(wrFrac.matches.count == 1)
        #expect(wrFrac.cacheDuration == .milliseconds(600_500))
    }

    @Test func resolvesConfigurationFromEnvironmentAndInfoPlist() {
        #expect(SafeBrowsingConfiguration.resolve(environment: [:], info: [:]) == nil)

        let fromEnv = SafeBrowsingConfiguration.resolve(
            environment: [
                "CMUX_SAFE_BROWSING_API": "webrisk",
                "CMUX_SAFE_BROWSING_API_KEY": "test-key",
            ],
            info: [:]
        )
        #expect(fromEnv?.api == .webRisk)
        #expect(fromEnv?.endpoint.host() == "webrisk.googleapis.com")
        #expect(fromEnv?.apiKey == "test-key")

        let relay = SafeBrowsingConfiguration.resolve(
            environment: [:],
            info: ["CMUXSafeBrowsingEndpoint": "https://sb-relay.cmux.dev"]
        )
        #expect(relay?.api == .safeBrowsingV5)
        #expect(relay?.endpoint.absoluteString == "https://sb-relay.cmux.dev")
        #expect(relay?.apiKey == nil)
    }

    @Test func serviceCachesBlocksProceedsSkipsLocalAndFailsOpen() async throws {
        let evilURL = try #require(URL(string: "https://testsafebrowsing.appspot.com/s/phishing.html"))
        let parsed = try #require(SafeBrowsingURL(evilURL.absoluteString))
        let exactHash = try #require(parsed.fullHashes.first)
        let backend = FakeBackend { _ in
            SafeBrowsingSearchResult(
                matches: [SafeBrowsingMatch(fullHash: exactHash, threats: [.socialEngineering])],
                cacheDuration: .seconds(300)
            )
        }
        let service = SafeBrowsingService(backend: backend, timeout: .seconds(2))

        // Local/private addresses never leave the Mac.
        #expect(!service.covers(try #require(URL(string: "http://localhost:3000/"))))
        #expect(!service.covers(try #require(URL(string: "http://127.0.0.1:8080/x"))))
        #expect(!service.covers(try #require(URL(string: "http://192.168.1.5/admin"))))
        #expect(!service.covers(try #require(URL(string: "https://nas.local/"))))
        #expect(service.covers(evilURL))

        // First lookup hits backend; second hits cache.
        let first = await service.verdict(evilURL, isMainFrame: true)
        #expect(first == .unsafe(.socialEngineering))
        #expect(service.refusedThreat(for: evilURL.absoluteString) == .socialEngineering)
        #expect(await backend.requestCount() == 1)

        let second = await service.verdict(evilURL, isMainFrame: true)
        #expect(second == .unsafe(.socialEngineering))
        #expect(await backend.requestCount() == 1)
        #expect(service.stats.cacheHits >= 1)

        // Proceeding past the warning allows the host for the session.
        service.proceed(to: evilURL)
        #expect(!service.covers(evilURL))
        #expect(await service.verdict(evilURL, isMainFrame: true) == .safe)

        // Disabling Safe Browsing deactivates checks.
        let other = try #require(URL(string: "https://example.com/"))
        #expect(service.covers(other))
        service.isEnabled = false
        #expect(!service.isActive)
        #expect(!service.covers(other))
    }

    @Test(.timeLimit(.minutes(1))) func webKitAdmissionUsesAsyncSafeBrowsing() async throws {
        let url = try #require(URL(string: "https://example.com/unsafe"))
        let parsed = try #require(SafeBrowsingURL(url.absoluteString))
        let exactHash = try #require(parsed.fullHashes.first)
        let backend = FakeBackend { _ in
            SafeBrowsingSearchResult(
                matches: [SafeBrowsingMatch(fullHash: exactHash, threats: [.socialEngineering])],
                cacheDuration: .seconds(300)
            )
        }
        let engine = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory())
        let tab = engine.makeWebKitTab()
        defer {
            engine.spareTab.drop()
            tab.close()
        }
        #expect(!tab.webView.configuration.preferences.isFraudulentWebsiteWarningEnabled)
        engine.configureSafeBrowsing(SafeBrowsingService(backend: backend, timeout: .seconds(2)))

        let allowed = await withCheckedContinuation { (decision: CheckedContinuation<Bool, Never>) in
            var decidedInline = false
            engine.admitMainFrameLoad(url, in: tab) { allowed in
                decidedInline = true
                decision.resume(returning: allowed)
            }
            #expect(!decidedInline)
        }
        #expect(!allowed)
        #expect(tab.state.loadError?.safeBrowsingThreat == .socialEngineering)
        #expect(await backend.requestCount() == 1)
    }

    @Test func webKitKeepsBuiltInWarningOffWhileCustomChecksRemainEnabled() {
        let engine = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory())
        let service = SafeBrowsingService(backend: FakeBackend { _ in
            SafeBrowsingSearchResult(matches: [], cacheDuration: .seconds(60))
        })
        engine.configureSafeBrowsing(service)
        let tab = engine.makeWebKitTab()
        defer { tab.close() }

        #expect(engine.safeBrowsing === service)
        #expect(service.isActive)
        #expect(!tab.webView.configuration.preferences.isFraudulentWebsiteWarningEnabled)

        service.isEnabled = false
        engine.syncSafeBrowsing()
        #expect(!tab.webView.configuration.preferences.isFraudulentWebsiteWarningEnabled)

        service.isEnabled = true
        engine.syncSafeBrowsing()
        #expect(!tab.webView.configuration.preferences.isFraudulentWebsiteWarningEnabled)
    }

    @Test func frameOnlyMatchBlocksSubframesOnlyAndErrorsFailOpen() async throws {
        let url = try #require(URL(string: "https://subframe-threat.example/embed"))
        let exactHash = try #require(SafeBrowsingURL(url.absoluteString)?.fullHashes.first)
        let frameOnlyBackend = FakeBackend { _ in
            SafeBrowsingSearchResult(
                matches: [SafeBrowsingMatch(fullHash: exactHash, threats: [.malware], frameOnly: true)],
                cacheDuration: .seconds(300)
            )
        }
        let service = SafeBrowsingService(backend: frameOnlyBackend)
        #expect(await service.verdict(url, isMainFrame: true) == .safe)
        #expect(await service.verdict(url, isMainFrame: false) == .unsafe(.malware))

        let failingBackend = FakeBackend { _ in throw URLError(.cannotConnectToHost) }
        let failOpenService = SafeBrowsingService(backend: failingBackend)
        #expect(await failOpenService.verdict(url, isMainFrame: true) == .safe)
        #expect(failOpenService.stats.failures == 1)
    }

    @Test func cefGateSyncsHoldingAnswersTokensAndMapsLoadError() async throws {
        let evil = try #require(URL(string: "https://malware.example/drop.html"))
        let exactHash = try #require(SafeBrowsingURL(evil.absoluteString)?.fullHashes.first)
        let backend = FakeBackend { _ in
            SafeBrowsingSearchResult(
                matches: [SafeBrowsingMatch(fullHash: exactHash, threats: [.malware])],
                cacheDuration: .seconds(300)
            )
        }
        let service = SafeBrowsingService(backend: backend)
        var holdings: [Bool] = []
        var answers: [(Int32, Bool)] = []
        let gate = CEFSafeBrowsingGate(
            service: service,
            answer: { answers.append(($0, $1)) },
            setHolding: { holdings.append($0) }
        )

        gate.sync()
        #expect(holdings == [true])

        gate.check(token: 7, mainFrame: true, url: evil.absoluteString)
        // Drain the gate's async lookup task.
        for _ in 0..<40 where answers.isEmpty {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(answers.count == 1)
        #expect(answers[0].0 == 7)
        #expect(answers[0].1 == true)

        // Cached second check answers synchronously.
        gate.check(token: 8, mainFrame: true, url: evil.absoluteString)
        #expect(answers.count == 2)
        #expect(answers[1] == (8, true))

        // Refused ERR_ABORTED (-3) maps to a non-benign Safe Browsing interstitial.
        let error = CEFTab.loadError(code: -3, text: "ERR_ABORTED", url: evil.absoluteString, safeBrowsingThreat: .malware)
        #expect(error.safeBrowsingThreat == .malware)
        #expect(!error.isBenignInterruption)
        #expect(!error.engineShowsPage)
    }

    @Test func v5MixedFrameOnlyAndTopLevelAndInvalidDurationAndZeroTTL() async throws {
        let evil = try #require(URL(string: "https://mixed-threat.example/landing"))
        let hash = try #require(SafeBrowsingURL(evil.absoluteString)?.fullHashes.first)
        let payload: [String: Any] = [
            "fullHashes": [[
                "fullHash": hash.base64EncodedString(),
                "fullHashDetails": [
                    ["threatType": "MALWARE", "attributes": []],
                    ["threatType": "SOCIAL_ENGINEERING", "attributes": ["FRAME_ONLY"]],
                ],
            ]],
            "cacheDuration": "0s",
        ]
        let decoded = try SafeBrowsingHTTPBackend.decodeV5(try JSONSerialization.data(withJSONObject: payload))
        #expect(decoded.cacheDuration == .zero)
        // Top-level malware must NOT be suppressed by sibling FRAME_ONLY detail.
        let service = SafeBrowsingService(backend: FakeBackend { _ in decoded })
        #expect(await service.verdict(evil, isMainFrame: true) == .unsafe(.malware))

        // Non-finite durations ("inf", "nan") must return nil instead of trapping.
        #expect(SafeBrowsingHTTPBackend.duration("infs") == nil)
        #expect(SafeBrowsingHTTPBackend.duration("nans") == nil)
        #expect(SafeBrowsingHTTPBackend.duration("999999999999s") == .seconds(86_400))
    }

    @Test func coalescedConcurrentLookupsBothSeeUnsafeVerdictAndProfileProceedIsScoped() async throws {
        let evil = try #require(URL(string: "https://coalesce-evil.example/p"))
        let hash = try #require(SafeBrowsingURL(evil.absoluteString)?.fullHashes.first)
        let service = SafeBrowsingService(backend: FakeBackend { _ in
            try await Task.sleep(for: .milliseconds(15))
            return SafeBrowsingSearchResult(
                matches: [SafeBrowsingMatch(fullHash: hash, threats: [.socialEngineering])],
                cacheDuration: .seconds(60)
            )
        })
        async let v1 = service.verdict(evil, isMainFrame: true, browserID: 1, profile: .default)
        async let v2 = service.verdict(evil, isMainFrame: true, browserID: 2, profile: .default)
        let (r1, r2) = await (v1, v2)
        #expect(r1 == .unsafe(.socialEngineering))
        #expect(r2 == .unsafe(.socialEngineering))
        #expect(service.stats.requests == 1)

        // Proceed in one profile must not disable protection in another profile (e.g. incognito).
        let incognito = BrowserProfileID(rawValue: UUID())
        service.proceed(to: evil, profile: .default)
        #expect(!service.covers(evil, profile: .default))
        #expect(service.covers(evil, profile: incognito))
    }

    @Test func canonicalizationHandlesIDNIPv6AndObfuscatedLocalAddresses() throws {
        // IPv6 literals are treated as addresses (never split on dots).
        let mapped = try #require(SafeBrowsingURL("http://[::ffff:192.0.2.128]/a"))
        #expect(mapped.hostIsAddress)
        #expect(mapped.expressions.allSatisfy { $0.hasPrefix("[::ffff:192.0.2.128]/") })

        // Obfuscated loopback/private IPv4 & IPv6 literals stay local; public octal IPv4 is public.
        #expect(BrowserHostReach("2130706433").isLocal)
        #expect(BrowserHostReach("0x7f000001").isLocal)
        #expect(BrowserHostReach("127.1").isLocal)
        #expect(BrowserHostReach("0177.0.0.1").isLocal)
        #expect(BrowserHostReach("10.1").isLocal)
        #expect(BrowserHostReach("0xbox").isLocal)
        #expect(BrowserHostReach("[::]").isLocal)
        #expect(BrowserHostReach("[0:0:0:0:0:0:0:1]").isLocal)
        #expect(BrowserHostReach("[::ffff:127.0.0.1]").isLocal)
        #expect(BrowserHostReach("[::ffff:10.0.0.1]").isLocal)
        #expect(BrowserHostReach("010.1.2.3").isPublic) // 8.1.2.3
    }
}
