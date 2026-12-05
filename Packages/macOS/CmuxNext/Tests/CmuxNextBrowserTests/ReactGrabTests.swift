import CryptoKit
import Foundation
@testable import CmuxNextBrowser
import Testing

/// Annotate Page's picker (`toggleBrowserDesignMode`): react-grab runs in the page world (Chromium and
/// WebKit alike) in design mode's blue, with its toolbar off and a cmux plugin that hands each pick to
/// the design mode runtime. A page that has the library starts it without loading it again. The
/// library is fetched once per app run and refused when its SHA-256 differs from the pin.
@MainActor @Suite struct ReactGrabTests {
    /// Hands out a fixed library and counts the calls.
    actor FixedSource: ReactGrabScriptSource {
        var calls = 0
        let library: String
        init(_ library: String) { self.library = library }
        func script() async throws -> String {
            calls += 1
            return library
        }
    }

    /// A stand-in for react-grab 0.1.29 with its colours where the real file has them.
    static let pinkLibrary = #"Sb="210, 57, 192",Ab="0.84 0.19 0.78";logo='<path fill="#ff40e0"/><path fill="#ff40e0"/>';"#

    static func tab(_ engine: BrowserEngineKind, answer: BrowserJSValue) -> MockBrowserTab {
        let tab = MockBrowserEngine(kind: engine).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        tab.evaluationResult = answer
        return tab
    }

    static func evaluated(_ tab: MockBrowserTab) -> [String] {
        tab.commands.compactMap { if case .evaluate(let script) = $0 { script } else { nil } }
    }

    @Test func theLibraryComesInDesignModesBlue() async throws {
        let library = try await ReactGrab(scripts: FixedSource(Self.pinkLibrary)).library()
        #expect(library == #"Sb="10, 132, 255",Ab="0.231 0.51 0.967";logo='<path fill="#0a84ff"/><path fill="#0a84ff"/>';"#)
    }

    @Test(arguments: [
        #"Sb="210, 57, 192";logo="#ff40e0#ff40e0""#,
        #"Sb="210, 57, 192",Ab="0.84 0.19 0.78";logo="#ff40e0""#,
        #"Sb="210, 57, 192",Ab="0.84 0.19 0.78",Sb2="210, 57, 192";logo="#ff40e0#ff40e0""#,
    ])
    func aLibraryWhoseColoursMovedIsRefused(_ library: String) async {
        await #expect(throws: ReactGrabError.integrityMismatch) { try await ReactGrab(scripts: FixedSource(library)).library() }
    }

    @Test(arguments: [BrowserEngineKind.cef, .webkit])
    func aPageWithoutTheLibraryLoadsItWithThePlugin(_ engine: BrowserEngineKind) async throws {
        // The probe finds no library; the library then announces itself after it runs.
        let tab = Self.tab(engine, answer: .string("waiting"))
        #expect(await ReactGrab(scripts: FixedSource("")).start(tab, library: "window.__LIB__ = 1;"))
        let scripts = Self.evaluated(tab)
        #expect(scripts.count == 2, "a probe, then the library with the plugin")
        #expect(scripts.first?.contains("if (!false) return false;") == true, "the probe never waits")
        let injected = try #require(scripts.last)
        #expect(injected.hasPrefix("window.__LIB__ = 1;"))
        #expect(injected.contains("react-grab:init"))
        #expect(injected.contains("registerPlugin"))
        #expect(injected.contains("toolbar: { enabled: false }"), "react-grab's own toolbar stays off")
        #expect(injected.contains("cmux-annotate-pick"), "a pick goes to the design mode runtime")
        #expect(injected.contains("return true;"), "the pick is not copied")
    }

    @Test(arguments: [BrowserEngineKind.cef, .webkit])
    func aPageWithTheLibraryStartsItWithoutLoadingAgain(_ engine: BrowserEngineKind) async throws {
        let tab = Self.tab(engine, answer: .bool(true))
        #expect(await ReactGrab(scripts: FixedSource("")).start(tab, library: "window.__LIB__ = 1;"))
        #expect(Self.evaluated(tab).count == 1)
        #expect(Self.evaluated(tab).first?.contains("window.__LIB__") == false)
    }

    @Test func aPageThatRefusesTheLibraryKeepsDesignModesOwnPicker() async {
        let tab = Self.tab(.cef, answer: .bool(false))
        #expect(await ReactGrab(scripts: FixedSource("")).start(tab, library: "window.__LIB__ = 1;") == false)
    }

    @Test func stopTurnsReactGrabOffAndTakesThePluginAway() async throws {
        let tab = Self.tab(.webkit, answer: .bool(true))
        await ReactGrab(scripts: FixedSource("")).stop(tab)
        let script = try #require(Self.evaluated(tab).first)
        #expect(script.contains("api.deactivate()"))
        #expect(script.contains("api.unregisterPlugin('cmux-annotate')"))
        #expect(script.contains("api.setEnabled(false)"))
    }

    @Test func theLoaderFetchesThePinnedVersionOnceAndChecksItsHash() async throws {
        let body = Data("window.__REACT_GRAB__ = {};".utf8)
        let hex = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let fetched = FetchLog()
        let loader = ReactGrabScriptLoader(version: "9.9.9", sha256: hex) { url in
            await fetched.record(url)
            return body
        }
        #expect(try await loader.script() == "window.__REACT_GRAB__ = {};")
        #expect(try await loader.script() == "window.__REACT_GRAB__ = {};")
        #expect(await fetched.urls == [URL(string: "https://unpkg.com/react-grab@9.9.9/dist/index.global.js")!])
    }

    @Test func theLoaderRefusesALibraryWhoseHashDiffersFromThePin() async {
        let loader = ReactGrabScriptLoader(version: "9.9.9", sha256: String(repeating: "0", count: 64)) { _ in
            Data("tampered".utf8)
        }
        await #expect(throws: ReactGrabError.integrityMismatch) { try await loader.script() }
    }

    @Test func theDefaultPinIsTheShippedReactGrabRelease() {
        let loader = ReactGrabScriptLoader { _ in Data() }
        #expect(loader.url == URL(string: "https://unpkg.com/react-grab@0.1.29/dist/index.global.js")!)
    }

    actor FetchLog {
        var urls: [URL] = []
        func record(_ url: URL) { urls.append(url) }
    }
}
