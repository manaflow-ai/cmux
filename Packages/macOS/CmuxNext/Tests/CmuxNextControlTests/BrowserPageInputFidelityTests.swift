import AppKit
@testable import CmuxNextControl
import CmuxNextSettings
import Foundation
import Testing
import WebKit
import CmuxNextTestSupport

/// What an agent drives a person's linked page with: `text=` / `role=` selectors, refs that name their element
/// again after a snapshot, a keyed `type` that only lands in an editable focused field, and a capture mask
/// that holds in shadow roots, survives a password toggled to text, and counts its callers.
@MainActor @Suite(.closesItsWindows, .serialized, .timeLimit(.minutes(2))) struct BrowserPageInputFidelityTests {
    static let html = """
    <!doctype html><html><body>
      <div id="combo" role="combobox" aria-label="Channel" tabindex="0">pick</div>
      <input id="name" aria-label="Name">
      <button id="save">Save</button><button id="saveas">Save as</button>
      <input id="pw" type="password"><input id="cc" autocomplete="section-a cc-number">
      <input id="np" autocomplete="new-password"><input id="plain" aria-label="Plain">
      <div id="host"></div>
      <script>document.getElementById('host').attachShadow({ mode: 'open' }).innerHTML = '<input id="spw" type="password">';</script>
    </body></html>
    """

    @MainActor final class Page: NSObject, WKNavigationDelegate {
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        private var loaded: CheckedContinuation<Void, Never>?

        func load() async {
            _ = NSApplication.shared
            window.contentView = webView
            webView.navigationDelegate = self
            await withCheckedContinuation { done in
                loaded = done
                webView.loadHTMLString(BrowserPageInputFidelityTests.html, baseURL: URL(string: "https://fidelity.cmux.test/"))
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            MainActor.assumeIsolated { loaded?.resume(); loaded = nil }
        }

        func read(_ expression: String) async throws -> JSONValue {
            let text = try await webView.evaluateJavaScript("JSON.stringify(\(expression))") as? String
            guard let data = text?.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return .null }
            return JSONValue(foundation: object) ?? .null
        }
    }

    private func loaded() async -> Page {
        let page = Page()
        await page.load()
        return page
    }

    private static let hiddenFields = """
    [document.getElementById('pw'), document.getElementById('cc'), document.getElementById('np'),
     document.getElementById('host').shadowRoot.getElementById('spw')].map((e) => getComputedStyle(e).visibility)
    """

    @Test func theMaskHidesPasswordCardAndShadowFieldsAndUnmasksOnTheLastCall() async throws {
        let page = await loaded()
        defer { page.window.closeAfterTest() }
        #expect(try await page.read("(\(BrowserPageScripts.captureMask))")["value"] == .bool(true))
        #expect(try await page.read("(\(BrowserPageScripts.captureMask))")["value"] == .bool(true))
        let hidden = try await page.read(Self.hiddenFields)
        #expect(hidden == .array(Array(repeating: .string("hidden"), count: 4)))
        #expect(try await page.read("getComputedStyle(document.getElementById('plain')).visibility") == .string("visible"))
        _ = try await page.read("(\(BrowserPageScripts.captureUnmask))")
        #expect(try await page.read("getComputedStyle(document.getElementById('pw')).visibility") == .string("hidden"))
        _ = try await page.read("(\(BrowserPageScripts.captureUnmask))")
        #expect(try await page.read(Self.hiddenFields) == .array(Array(repeating: .string("visible"), count: 4)))
    }

    @Test func aPasswordToggledToTextStaysHiddenWhileMasked() async throws {
        let page = await loaded()
        defer { page.window.closeAfterTest() }
        _ = try await page.read("(\(BrowserPageScripts.captureMask))")
        _ = try await page.read("(document.getElementById('pw').type = 'text', 1)")
        #expect(try await page.read("getComputedStyle(document.getElementById('pw')).visibility") == .string("hidden"))
        _ = try await page.read("(\(BrowserPageScripts.captureUnmask))")
    }

    @Test func aFieldAddedWhileMaskedIsHiddenAndAStoredKeyFieldIsMarked() async throws {
        let page = await loaded()
        defer { page.window.closeAfterTest() }
        _ = try await page.read(BrowserPageScripts.markSecret("#plain"))
        _ = try await page.read("(\(BrowserPageScripts.captureMask))")
        _ = try await page.read("(document.body.insertAdjacentHTML('beforeend', '<input id=late type=password>'), 1)")
        #expect(try await page.read("getComputedStyle(document.getElementById('late')).visibility") == .string("hidden"))
        #expect(try await page.read("getComputedStyle(document.getElementById('plain')).visibility") == .string("hidden"))
        _ = try await page.read("(\(BrowserPageScripts.captureUnmask))")
    }

    @Test func textAndRoleSelectorsFindTheElementAndAnEmptyRefNameFindsNothing() async throws {
        let page = await loaded()
        defer { page.window.closeAfterTest() }
        #expect(try await page.read(BrowserPageScripts.text("text=\"Save\"", nil))["value"] == .string("Save"))
        #expect(try await page.read(BrowserPageScripts.text("role=button[name=\"Save as\"]", nil))["value"] == .string("Save as"))
        #expect(try await page.read(BrowserPageScripts.text("role=button[name=\"Sav\" exact]", nil))["error"] != nil)
        let gone = try await page.read("(window.__cmuxRefInfo = { e99: { role: 'button', name: '' } }, \(BrowserPageScripts.text("@e99", nil)))")
        #expect(gone["error"] != nil)
    }

    @Test func aRefSurvivesASnapshotAndAClonedRefIsNew() async throws {
        let page = await loaded()
        defer { page.window.closeAfterTest() }
        let snapshot = "(\(BrowserPageScripts.snapshot(selector: nil, maxDepth: 12, interactiveOnly: false)))"
        _ = try await page.read(snapshot)
        let first = try await page.read("document.getElementById('save').getAttribute('data-cmux-ref')")
        _ = try await page.read("(document.body.appendChild(document.getElementById('save').cloneNode(true)), 1)")
        _ = try await page.read(snapshot)
        let again = try await page.read("document.getElementById('save').getAttribute('data-cmux-ref')")
        #expect(first == again)
        #expect(try await page.read("new Set(Array.from(document.querySelectorAll('[data-cmux-ref]')).map((e) => e.getAttribute('data-cmux-ref'))).size === document.querySelectorAll('[data-cmux-ref]').length") == .bool(true))
    }

    @Test func aKeyedTypeNeedsAnEditableFocusedField() async throws {
        let page = await loaded()
        defer { page.window.closeAfterTest() }
        let combo = try await page.read(BrowserPageScripts.focusForTyping("role=combobox[name=\"Channel\"]"))
        #expect(combo["code"] == .string("not_editable"))
        let field = try await page.read(BrowserPageScripts.focusForTyping("#name"))
        #expect(field["value"] == .bool(true))
        #expect(try await page.read("document.activeElement.id") == .string("name"))
        let typed = try await page.read(BrowserPageScripts.typeEvents("ab"))
        #expect(typed["error"] == nil)
        #expect(try await page.read("document.getElementById('name').value") == .string("ab"))
    }
}
