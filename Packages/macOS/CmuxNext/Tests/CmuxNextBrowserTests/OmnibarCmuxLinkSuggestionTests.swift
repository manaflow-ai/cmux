@testable import CmuxNextBrowser
import Foundation
import Testing

@MainActor
struct OmnibarCmuxLinkSuggestionTests {
    private let link = "cmux-nightly://tab/tab_0123456789abcdef0123456789abcdef"

    private func suggestion(_ engine: OmniboxSuggestionEngine) async throws -> BrowserSuggestion {
        let gate = OmniboxGenerationGate()
        gate.begin(1)
        let request = OmniboxRequest(text: "  \(link)  ", generation: 1, gate: gate)
        var deliveries: [OmniboxDelivery] = []
        for await delivery in engine.deliveries(for: request) { deliveries.append(delivery) }
        #expect(deliveries.count == 1)
        guard case .local(let rows)? = deliveries.first else {
            throw MissingLocalRow()
        }
        #expect(rows.count == 1)
        return try #require(rows.first)
    }

    private struct MissingLocalRow: Error {}

    @Test func appLinkPreviewsItsDestinationButKeepsItsAddress() async throws {
        let engine = OmniboxSuggestionEngine()
        engine.cmuxLinkPreview = { url in
            #expect(url.absoluteString == self.link)
            return ("Preview", "Design")
        }
        let row = try await suggestion(engine)
        #expect(row.kind == .navigate)
        #expect(row.url.absoluteString == link)
        #expect(row.isWhatYouTyped)
        #expect(!row.inlineCompletable)
        #expect(row.title == "Preview")
        #expect(SuggestionRowView.shownDetail(row).contains("Design"))
    }

    @Test func privateQueriesNeverAskTheAppForNormalTabNames() async throws {
        let engine = OmniboxSuggestionEngine()
        engine.remote.isPrivate = true
        engine.cmuxLinkPreview = { _ in
            Issue.record("Asked for a title in a private window")
            return nil
        }
        let row = try await suggestion(engine)
        #expect(row.kind == .navigate)
        #expect(row.url.absoluteString == link)
    }
}
