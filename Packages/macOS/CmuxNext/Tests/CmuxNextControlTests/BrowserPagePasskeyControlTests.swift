import AppKit
@testable import CmuxNextControl
import CmuxNextSettings
import Foundation
import Testing
import WebKit

/// `cmux browser <tab> passkey` with no selector finds the page's passkey control itself
/// (Leo, 2026-11-30: the passkey verb should work with no selector). Runs
/// `BrowserPageScripts.passkeyControl` on real WebKit pages; each control records its click in `window.hit`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct BrowserPagePasskeyControlTests {
    /// Serves `.evaluate` from the page, as the app's engine does.
    @MainActor final class PageEngine: BrowserPageEngine {
        let page: BrowserPageSnapshotTests.Page
        init(page: BrowserPageSnapshotTests.Page) { self.page = page }

        func run(_ operation: BrowserPageOperation, tabID: String, url: String?) async throws -> JSONValue {
            guard case let .evaluate(script) = operation else { return .null }
            return ["value": try await page.read(script)]
        }
    }

    /// Replaces the page's body with `body`, runs the script and answers it with the id the page clicked.
    private func run(_ body: String) async throws -> (result: JSONValue, hit: String?) {
        let page = BrowserPageSnapshotTests.Page()
        await page.load()
        defer { page.window.isReleasedWhenClosed = false; page.window.close() }
        try await install(body, on: page)
        let result = try await page.read(BrowserPageScripts.passkeyControl())
        return (result, try await page.read("window.hit || null").stringValue)
    }

    private func install(_ body: String, on page: BrowserPageSnapshotTests.Page) async throws {
        _ = try await page.read("(() => { document.body.innerHTML = \(BrowserPageScripts.literal(body)); window.hit = null; "
            + "for (const e of document.querySelectorAll('[id]')) { e.addEventListener('click', (ev) => { ev.preventDefault(); window.hit = window.hit || e.id; }); "
            + "e.addEventListener('focus', () => { window.hit = window.hit || e.id; }); } return true; })()")
    }

    @Test func clicksTheSignInWithPasskeyButtonOverOtherPasskeyMentions() async throws {
        let (result, hit) = try await run("""
            <a id="learn" href="#">Learn more about passkeys</a>
            <button id="create">Create a passkey</button>
            <input id="email" type="email" autocomplete="username webauthn">
            <button id="signin">Sign in with a passkey</button>
            <button id="hidden" style="display:none">Use a passkey</button>
            """)
        #expect(hit == "signin")
        #expect(result["value"] == .bool(true))
        #expect(result["control"] == "button")
        #expect(result["label"] == "Sign in with a passkey")
    }

    @Test func findsASecurityKeyControlByItsLabelOrId() async throws {
        #expect(try await run(#"<button id="next">Next</button><div id="sk" role="button" aria-label="Use your security key">🔑</div>"#).hit == "sk")
        #expect(try await run(#"<button id="next">Next</button><button id="passkey-login-btn"><svg></svg></button>"#).hit == "passkey-login-btn")
    }

    @Test func fallsBackToThePasskeyAutofillField() async throws {
        let (result, hit) = try await run(#"<button id="next">Next</button><input id="user" name="user" autocomplete="username webauthn">"#)
        #expect(hit == "user")
        #expect(result["control"] == "autofill")
    }

    @Test func leavesAPageWithNoPasskeyControlAlone() async throws {
        let (result, hit) = try await run(##"<button id="next">Next</button><a id="help" href="#">Help with passkeys</a><input id="pw" type="password">"##)
        #expect(hit == nil)
        #expect(result["value"] == .bool(false))
        #expect(result["control"] == "none")
    }

    /// The verb end to end: no selector, the tab already in front, so the request triggers at once and clicks.
    @Test func passkeyVerbWithNoSelectorClicksThePagesControl() async throws {
        let page = BrowserPageSnapshotTests.Page()
        await page.load()
        defer { page.window.isReleasedWhenClosed = false; page.window.close() }
        try await install(#"<button id="pw">Continue</button><button id="pk">Use a passkey</button>"#, on: page)
        let host = BrowserPasskeyRequestsTests.Host()
        host.front.withLock { _ = $0.insert("tab_0123abcd") }
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(), configuration: .loadTolerant)
        BrowserPageService(engine: PageEngine(page: page), passkeys: BrowserPasskeyRequests(host: host)).install(on: router)
        var snapshot = ControlSnapshot.sample()
        snapshot.topology.workspaces[0].screens[0].panes[0].tabs.append(
            ControlTabInfo(id: "tab_0123abcd", surface: "12", kind: "browser", title: "Sign in", url: "https://example.com/login")
        )
        router.snapshots.publish { $0 = snapshot }
        let answer = try await router.handle(ControlRequest(method: "browser.page.passkey", params: [
            "tab": "tab_0123abcd", "agent": "Chief",
        ])).get()
        #expect(answer["status"] == "triggered")
        #expect(try await page.read("window.hit").stringValue == "pk")
    }
}
