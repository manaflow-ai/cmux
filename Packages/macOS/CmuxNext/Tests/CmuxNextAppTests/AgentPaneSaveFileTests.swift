import AppKit
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The side panel's Save (cx-ncc.75, Claude parity): `pane.saveFile` hands a document to the pane's
/// save panel under a plain file name with its kind's extension, as the inspector's `pane.saveLog`
/// hands its log. Another kind, no text, or no save panel is refused; a cancelled panel answers false.
@MainActor
struct AgentPaneSaveFileTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static func ask(_ model: AgentPaneModel, _ method: String, _ params: [String: Any]) async -> [String: Any] {
        await model.respond(to: AgentPaneRequest(body: ["method": method, "params": params]))
    }

    private static func errorCode(_ reply: [String: Any]) -> String? {
        (reply["error"] as? [String: Any])?["code"] as? String
    }

    @Test func savesADocumentUnderItsKindsExtension() async {
        let model = AgentPaneModel(host: NoHost())
        var saved: [AgentPaneSave] = []
        var answer = true
        model.onSaveFile = { save in
            saved.append(save)
            return answer
        }
        let html = await Self.ask(model, "pane.saveFile", ["text": "<h1>Hi</h1>", "suggestedName": "Quarterly report", "kind": "html"])
        #expect(Self.errorCode(html) == nil, "\(html)")
        #expect(html["value"] as? Bool == true)
        #expect(saved.map(\.suggestedName) == ["Quarterly report.html"])
        #expect(saved.map(\.text) == ["<h1>Hi</h1>"])
        #expect(saved.map(\.kind) == [.html])

        // A name with a path and the extension already on it stays one plain file name.
        _ = await Self.ask(model, "pane.saveFile", ["text": "<svg/>", "suggestedName": "../../chart.SVG", "kind": "svg"])
        _ = await Self.ask(model, "pane.saveFile", ["text": "# Plan", "kind": "markdown"])
        _ = await Self.ask(model, "pane.saveFile", ["text": "<p/>", "suggestedName": ". .profile", "kind": "html"])
        #expect(saved.map(\.suggestedName).suffix(3) == ["chart.svg", "document.md", "profile.html"])

        // The Costs page's export: CSV or JSON.
        _ = await Self.ask(model, "pane.saveFile", ["text": "a,b\r\n", "suggestedName": "cmux-costs-7d-by-repo", "kind": "csv"])
        _ = await Self.ask(model, "pane.saveFile", ["text": "{}\n", "suggestedName": "cmux-costs-7d-by-repo", "kind": "json"])
        #expect(saved.map(\.suggestedName).suffix(2) == ["cmux-costs-7d-by-repo.csv", "cmux-costs-7d-by-repo.json"])
        #expect(saved.map(\.kind).suffix(2) == [.csv, .json])

        answer = false
        let cancelled = await Self.ask(model, "pane.saveFile", ["text": "# Plan", "suggestedName": "Plan", "kind": "markdown"])
        #expect(cancelled["value"] as? Bool == false)

        // The inspector's log takes the same path, as JSON Lines.
        answer = true
        _ = await Self.ask(model, "pane.saveLog", ["text": "{}\n", "suggestedName": ""])
        #expect(saved.last?.suggestedName == "acp.jsonl")
        #expect(saved.last?.kind == .log)
    }

    @Test func sharingIsAFreshChoiceForDocumentsOnly() throws {
        let panel = AgentPaneSavePanel()
        for kind in [AgentPaneSave.Kind.html, .svg, .markdown] {
            let option = try #require(panel.shareOption(for: kind))
            #expect(option.state == .off)
            option.state = .on
            #expect(panel.shareOption(for: kind)?.state == .off)
        }
        for kind in [AgentPaneSave.Kind.log, .csv, .json] {
            #expect(panel.shareOption(for: kind) == nil)
        }
    }

    @Test func onlyAConfirmedSuccessfulSaveCanOfferTheChosenFile() throws {
        let panel = AgentPaneSavePanel()
        let document = try #require(AgentPaneSave(text: "# Selected version", suggestedName: "Plan", kind: .markdown))
        let option = try #require(panel.shareOption(for: document.kind))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        var offered: [URL] = []
        let show = { (file: URL) in offered.append(file) }
        let saved = try panel.finish(document, destination: url, share: option, showPicker: show)
        #expect(saved)
        option.state = .on
        let cancelled = try panel.finish(document, destination: nil, share: option, showPicker: show)
        #expect(!cancelled)
        #expect(throws: (any Error).self) {
            _ = try panel.finish(document, destination: url.appendingPathComponent("invalid"), share: option, showPicker: show)
        }
        #expect(offered.isEmpty)
        let shared = try panel.finish(document, destination: url, share: option, showPicker: show)
        #expect(shared)
        #expect(offered == [url])
        #expect(try String(contentsOf: url, encoding: .utf8) == document.text)
    }

    @Test func refusesAnotherKindNoTextOrNoSavePanel() async {
        let model = AgentPaneModel(host: NoHost())
        var saved = 0
        model.onSaveFile = { _ in
            saved += 1
            return true
        }
        #expect(Self.errorCode(await Self.ask(model, "pane.saveFile", ["text": "x", "kind": "log"])) == "unsupported")
        #expect(Self.errorCode(await Self.ask(model, "pane.saveFile", ["text": "x", "kind": "app"])) == "unsupported")
        #expect(Self.errorCode(await Self.ask(model, "pane.saveFile", ["text": "", "kind": "html"])) == "unsupported")
        #expect(saved == 0)

        model.onSaveFile = nil
        #expect(Self.errorCode(await Self.ask(model, "pane.saveFile", ["text": "x", "kind": "html"])) == "unsupported")
    }
}
