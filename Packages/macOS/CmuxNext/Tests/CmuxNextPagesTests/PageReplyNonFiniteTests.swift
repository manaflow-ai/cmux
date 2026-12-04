import AppKit
import CmuxNextSettings
@testable import CmuxNextPages
import Foundation
import Testing

/// A provider's reply with a number JSON cannot write (NaN, an infinity) settles the page's call with the host's
/// failure envelope (`native.invalid_reply`), as a reply that is not JSON always did. Chromium's bridge writes the
/// reply's JSON text into its resolve script, and that text held `nan` or `inf`: a ReferenceError in the page, whose
/// call then never settled. Small replies are written on the main actor, large ones off it; both are checked.
@MainActor @Suite(.serialized)
struct PageReplyNonFiniteTests {
    private static let descriptor = PageDescriptor(id: "test.reply-nonfinite", resource: "reply-nonfinite", namespaces: ["cmux.nonfinite."])

    /// Answers `cmux.nonfinite.small` and `cmux.nonfinite.large` with `bad` inside a small or a large value.
    private final class Provider: PageProvider {
        let bad: Double
        init(bad: Double) { self.bad = bad }

        func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
            let filler: [JSONValue] = op.hasSuffix(".large") ? (0..<2_000).map { .number(Double($0)) } : []
            return ["rows": .array(filler + [.number(bad)]), "name": "x"]
        }
    }

    /// No document: the reply is read from what the page's receive returns.
    @MainActor private final class NoDocument: PageHostBridge {
        let engine = PageHostEngine.cef
        func install(_ handler: @escaping PageHostHandler) {}
        func evaluate(_ script: String) {}
        func uninstall() {}
    }

    private static func page(_ provider: Provider) -> PageWebView {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("page-reply-nonfinite", isDirectory: true)
        let handler = PageSchemeHandler(page: descriptor, root: root)
        let host = PageWebView.hostConfiguration(handler: handler, documentAttributes: [:], options: .standard)
        let page = PageWebView(descriptor: descriptor, configuration: host.configuration, inputReadiness: host.inputReadiness,
                               routes: [PageRoute(prefix: "cmux.nonfinite.", provider: provider)], route: nil, options: .standard,
                               surface: nil, dynamicResources: nil, pooled: false, load: false, chromium: nil)
        page.scriptTarget.bridge = NoDocument()
        page.loaded = true
        return page
    }

    /// The resolve script Chromium's bridge runs for the page's call `op`.
    private static func resolve(_ op: String, on page: PageWebView) async -> String {
        let call: JSONValue = ["t": "call", "id": 1, "op": .string(op), "params": [:]]
        let message = PageHostMessage(frameURL: descriptor.url(), isMainFrame: true, body: [String: Any](), json: call)
        let reply = await page.receive(message, asText: true)
        return ChromiumPageHostWire.resolveExpression(seq: 7, reply: reply)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func aReplyWithANumberJSONCannotWriteSettlesWithTheInvalidReplyEnvelope(bad: Double) async {
        _ = NSApplication.shared
        let page = Self.page(Provider(bad: bad))
        defer { page.close() }
        for op in ["cmux.nonfinite.small", "cmux.nonfinite.large"] {
            let script = await Self.resolve(op, on: page)
            #expect(script == "globalThis.__cmuxPageHostResolve?.(7, \(ChromiumPageHostWire.invalidReply));",
                    "\(op) with \(bad): the page's call got \(script.prefix(160)), which its script cannot read or settle on")
        }
    }

    @Test func aReplyWithFiniteNumbersIsSentAsJSON() async throws {
        _ = NSApplication.shared
        let page = Self.page(Provider(bad: 1.5))
        defer { page.close() }
        let script = await Self.resolve("cmux.nonfinite.small", on: page)
        #expect(script.contains(#""rows":[1.5]"#) && !script.contains("native.invalid_reply"), "a finite reply: \(script)")
    }
}
