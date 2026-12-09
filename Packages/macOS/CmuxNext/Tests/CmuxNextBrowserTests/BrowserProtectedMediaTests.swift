@testable import CmuxNextBrowser
import Foundation
import Testing
import WebKit

/// u2320: a Chromium tab whose page asks for Widevine (or PlayReady, FairPlay) and is refused
/// reopens in WebKit at the same address, once; a pinned engine or Clear Key does not.
@Suite struct BrowserProtectedMediaTests {
    @Test(arguments: ["com.widevine.alpha", "com.widevine.alpha.experiment", "com.microsoft.playready.recommendation",
                      "com.apple.fps.1_0", "COM.WIDEVINE.ALPHA"])
    func aProtectedKeySystemNeedsAnotherEngine(keySystem: String) {
        #expect(BrowserProtectedMedia(keySystem: keySystem).needsAnotherEngine)
    }

    @Test(arguments: ["org.w3.clearkey", "com.widevine.alphabet", ""])
    func clearKeyAndUnknownNamesDoNot(keySystem: String) {
        #expect(!BrowserProtectedMedia(keySystem: keySystem).needsAnotherEngine)
    }

    @Test func aRefusedChromiumTabReopensInWebKitOnce() {
        let widevine = BrowserProtectedMedia(keySystem: "com.widevine.alpha")
        #expect(widevine.reopensInWebKit(engineIsChromium: true, enginePinned: false, alreadyReopened: false))
        #expect(!widevine.reopensInWebKit(engineIsChromium: true, enginePinned: false, alreadyReopened: true))
        #expect(!widevine.reopensInWebKit(engineIsChromium: true, enginePinned: true, alreadyReopened: false))
        #expect(!widevine.reopensInWebKit(engineIsChromium: false, enginePinned: false, alreadyReopened: false))
        #expect(!BrowserProtectedMedia(keySystem: "org.w3.clearkey")
            .reopensInWebKit(engineIsChromium: true, enginePinned: false, alreadyReopened: false))
    }

    @Test func theRelayBindingCallGivesTheKeySystem() {
        let call = #"{"method":"Runtime.bindingCalled","params":{"name":"cmuxProtectedMedia","payload":"com.widevine.alpha","executionContextId":7}}"#
        #expect(BrowserProtectedMedia.refused(bindingCall: call) == BrowserProtectedMedia(keySystem: "com.widevine.alpha"))
        let other = #"{"method":"Runtime.bindingCalled","params":{"name":"cmuxMedia","payload":"cmuxProtectedMedia"}}"#
        #expect(BrowserProtectedMedia.refused(bindingCall: other) == nil)
        let empty = #"{"method":"Runtime.bindingCalled","params":{"name":"cmuxProtectedMedia","payload":""}}"#
        #expect(BrowserProtectedMedia.refused(bindingCall: empty) == nil)
    }

    /// Runs the real probe in a page whose key-system request is refused, as Chromium refuses
    /// Widevine, and waits for the probe's event: the refused key system is on `<html>`.
    @MainActor @Test func theProbeReportsARefusedWidevineRequest() async throws {
        let view = try await Self.fixturePage()
        _ = try await view.callAsyncJavaScript("""
            Navigator.prototype.requestMediaKeySystemAccess = function (name) {
              return Promise.reject(new DOMException("Unsupported keySystem", "NotSupportedError"));
            };
            return true;
            """, contentWorld: .page)
        _ = try await view.evaluateJavaScript(BrowserProtectedMedia.probeScript + ";true")
        let reported = try await view.callAsyncJavaScript("""
            const heard = new Promise((resolve) => document.addEventListener("\(BrowserProtectedMedia.event)", resolve, { once: true }));
            navigator.requestMediaKeySystemAccess("com.widevine.alpha", [{}]).catch(() => {});
            await heard;
            return document.documentElement.getAttribute("\(BrowserProtectedMedia.attribute)");
            """, contentWorld: .page)
        #expect(reported as? String == "com.widevine.alpha")
    }

    /// A page that is granted one protected configuration is not reported for a refused one.
    @MainActor @Test func theProbeStaysQuietWhenARequestIsGranted() async throws {
        let view = try await Self.fixturePage()
        _ = try await view.callAsyncJavaScript("""
            Navigator.prototype.requestMediaKeySystemAccess = function (name, configs) {
              return configs.length ? Promise.resolve({ keySystem: name }) : Promise.reject(new Error("no"));
            };
            return true;
            """, contentWorld: .page)
        _ = try await view.evaluateJavaScript(BrowserProtectedMedia.probeScript + ";true")
        let attribute = try await view.callAsyncJavaScript("""
            await navigator.requestMediaKeySystemAccess("com.widevine.alpha", [{}]);
            await navigator.requestMediaKeySystemAccess("com.widevine.alpha", []).catch(() => {});
            await new Promise((resolve) => setTimeout(resolve, 1700));
            return document.documentElement.getAttribute("\(BrowserProtectedMedia.attribute)") ?? "none";
            """, contentWorld: .page)
        #expect(attribute as? String == "none")
    }

    @Test func aReportedLicenceFailureCarriesItsReason() {
        #expect(BrowserProtectedMedia(reported: "com.widevine.alpha|license-http-403")
            == BrowserProtectedMedia(keySystem: "com.widevine.alpha", reason: "license-http-403"))
        #expect(BrowserProtectedMedia(reported: "com.widevine.alpha|license-http-403")?.isLicenceFailure == true)
        #expect(BrowserProtectedMedia(reported: "com.widevine.alpha")?.isLicenceFailure == false)
        #expect(BrowserProtectedMedia(reported: "com.widevine.alpha|<script>")?.reason == "license-unknown")
        #expect(BrowserProtectedMedia(reported: "|update-rejected") == nil)
    }

    /// T5: Spotify's licence server refuses our Chromium's key (no VMP): the page posts the session's
    /// challenge and gets a 4xx. The probe matches the request by its body (the challenge bytes) and
    /// reports the status; no site list is involved.
    @MainActor @Test func theProbeReportsALicenceRequestThatFails() async throws {
        let reported = try await Self.licenceScenario("""
            const session = await Self.session();
            session.emitMessage(challenge);
            await fetch("https://licence.example/widevine", { method: "POST", body: challenge.buffer });
            """, fetchStatus: 403)
        #expect(reported == "com.widevine.alpha|license-http-403")
    }

    /// A licence carried as base64 inside a JSON body (how many players wrap it) is matched too.
    @MainActor @Test func theProbeMatchesABase64Challenge() async throws {
        let reported = try await Self.licenceScenario("""
            const session = await Self.session();
            session.emitMessage(challenge);
            let text = ""; for (const byte of challenge) text += String.fromCharCode(byte);
            await fetch("https://licence.example/rights", { method: "POST", body: JSON.stringify({ challenge: btoa(text) }) });
            """, fetchStatus: 500)
        #expect(reported == "com.widevine.alpha|license-http-500")
    }

    @MainActor @Test func theProbeReportsARejectedLicenceAndBadKeyStatuses() async throws {
        let rejected = try await Self.licenceScenario("""
            const session = await Self.session();
            session.emitMessage(challenge);
            await session.update(new Uint8Array([1])).catch(() => {});
            """, updateRejects: true)
        #expect(rejected == "com.widevine.alpha|update-rejected")
        let restricted = try await Self.licenceScenario("""
            const session = await Self.session();
            session.emitStatuses(["output-restricted"]);
            """)
        #expect(restricted == "com.widevine.alpha|key-status-output-restricted")
    }

    /// A player that waits for a key no licence brings (the licence request hung) is reported after
    /// the bound; the clear lead played until then.
    @MainActor @Test func theProbeReportsAPlayerWaitingForAKeyThatNeverComes() async throws {
        let reported = try await Self.licenceScenario("""
            await Self.session();
            const video = document.createElement("video");
            document.body.appendChild(video);
            video.dispatchEvent(new Event("waitingforkey"));
            """)
        #expect(reported == "com.widevine.alpha|waiting-for-key")
    }

    /// A site whose licence works (a usable key) is never reported, even when a later request of it
    /// fails: Chromium plays it and the tab stays.
    @MainActor @Test func theProbeStaysQuietOnceAKeyIsUsable() async throws {
        let reported = try await Self.licenceScenario("""
            const session = await Self.session();
            session.emitMessage(challenge);
            session.emitStatuses(["usable", "output-restricted"]);
            await fetch("https://licence.example/widevine", { method: "POST", body: challenge });
            await session.update(new Uint8Array([1])).catch(() => {});
            await new Promise((resolve) => setTimeout(resolve, 0));
            return "settled";
            """, fetchStatus: 403, updateRejects: true)
        #expect(reported == "none")
    }

    /// A licence failure waits for the document's other keys: an audio session's 401 that lands before the
    /// video session's key is usable (or a token refresh that retries) is not reported once a key is usable
    /// within the grace.
    @MainActor @Test func aLicenceFailureAnotherSessionsKeyClearsIsNotReported() async throws {
        let reported = try await Self.licenceScenario("""
            const audio = await Self.session();
            const video = await Self.session();
            audio.emitMessage(challenge);
            await fetch("https://licence.example/widevine", { method: "POST", body: challenge.buffer });
            await new Promise((resolve) => setTimeout(resolve, 1000));
            video.emitStatuses(["usable"]);
            await new Promise((resolve) => setTimeout(resolve, \(BrowserProtectedMedia.licenceGraceMilliseconds + 500)));
            return "settled";
            """, fetchStatus: 401)
        #expect(reported == "none")
    }

    /// A player waiting for a key while its licence request is still in flight (a slow licence server)
    /// is not reported when the bound passes: the answer brings a usable key.
    @MainActor @Test func aSlowLicenceServerIsWaitedFor() async throws {
        let reported = try await Self.licenceScenario("""
            const session = await Self.session();
            session.emitMessage(challenge);
            const answer = fetch("https://licence.example/widevine", { method: "POST", body: challenge.buffer });
            const video = document.createElement("video");
            document.body.appendChild(video);
            video.dispatchEvent(new Event("waitingforkey"));
            await answer;
            session.emitStatuses(["usable"]);
            await new Promise((resolve) => setTimeout(resolve, 300));
            return "settled";
            """, fetchDelayMilliseconds: BrowserProtectedMedia.waitingForKeyMilliseconds + 1500)
        #expect(reported == "none")
    }

    /// Runs `body` (an async JS function body; `challenge` and `Self.session()` in scope) in a page
    /// whose EME is a fake granting Widevine and whose `fetch` answers `fetchStatus`, after the probe.
    /// Returns what the probe wrote to `<html>`, or "none" when it reported nothing (by the body's
    /// end when it returns a value, else within 12 s).
    @MainActor private static func licenceScenario(_ body: String, fetchStatus: Int = 200, updateRejects: Bool = false,
                                                     fetchDelayMilliseconds: Int = 0) async throws -> String {
        let view = try await fixturePage()
        _ = try await view.callAsyncJavaScript("""
            class FakeSession extends EventTarget {
              constructor() { super(); this.keyStatuses = new Map(); }
              update() { return \(updateRejects ? "Promise.reject(new DOMException('bad licence', 'InvalidStateError'))" : "Promise.resolve()"); }
              emitMessage(bytes) { const event = new Event("message"); event.messageType = "license-request"; event.message = bytes.buffer.slice(0); this.dispatchEvent(event); }
              emitStatuses(list) { this.keyStatuses = new Map(list.map((status, at) => [new Uint8Array([at]), status])); this.dispatchEvent(new Event("keystatuseschange")); }
            }
            const keys = { createSession() { return new FakeSession(); } };
            const access = { keySystem: "com.widevine.alpha", createMediaKeys() { return Promise.resolve(keys); } };
            Navigator.prototype.requestMediaKeySystemAccess = function () { return Promise.resolve(access); };
            window.fetch = async () => {
              await new Promise((resolve) => setTimeout(resolve, \(fetchDelayMilliseconds)));
              return new Response("", { status: \(fetchStatus) });
            };
            return true;
            """, contentWorld: .page)
        _ = try await view.evaluateJavaScript(BrowserProtectedMedia.probeScript + ";true")
        let reported = try await view.callAsyncJavaScript("""
            const heard = new Promise((resolve) => document.addEventListener("\(BrowserProtectedMedia.event)", () => resolve("heard"), { once: true }));
            const challenge = new Uint8Array(64).map((_, at) => (at * 7 + 3) % 251);
            const Self = {
              session: async () => {
                const access = await navigator.requestMediaKeySystemAccess("com.widevine.alpha", [{}]);
                const keys = await access.createMediaKeys();
                return keys.createSession();
              },
            };
            const run = (async () => { \(body) })();
            const ended = await Promise.race([heard, run.then((value) => value === undefined ? heard : "ended"),
                                             new Promise((resolve) => setTimeout(() => resolve("timeout"), 12000))]);
            return document.documentElement.getAttribute("\(BrowserProtectedMedia.attribute)") ?? "none";
            """, contentWorld: .page)
        return reported as? String ?? "none"
    }

    /// The suite's own document: CmuxNextBrowser carries a built bundle, so a probe never runs in one
    /// (the bundle-input routing guard). The title is read too, since the empty initial document is
    /// already `complete` before the HTML load commits.
    @MainActor private static func fixturePage() async throws -> WKWebView {
        let view = WKWebView(frame: .zero)
        view.loadHTMLString("<!doctype html><title>media</title>", baseURL: nil)
        for _ in 0..<600 {
            if (try? await view.evaluateJavaScript("document.readyState === 'complete' && document.title === 'media'")) as? Bool == true {
                return view
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw BrowserTabError.timedOut("load")
    }
}
