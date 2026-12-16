@testable import CmuxNextDesign
import Testing

/// `appearance.officialAgentIcons` reaches every cmux page through the one web theme: `agentIcons` in the
/// payload while on, and the bootstrap sets or clears `data-agent-icons` on `<html>`, which the pages' agent
/// marks read (webviews shared/officialAgentIcons.ts). Off is the default and sends no key.
@MainActor struct WebThemeOfficialAgentIconsTests {
    @Test func theBootstrapSetsAndClearsTheAttribute() {
        #expect(WebTheme.bootstrapScript.contains("if (payload.agentIcons === 'official') root.setAttribute('data-agent-icons', 'official');"))
        #expect(WebTheme.bootstrapScript.contains("else root.removeAttribute('data-agent-icons');"))
    }

    @Test func offIsTheDefaultAndSendsNoKey() {
        #expect(DesignSettings.shared.officialAgentIcons == false)
        #expect(!WebTheme(.unresolved).payloadJSON.contains("agentIcons"))
    }
}
