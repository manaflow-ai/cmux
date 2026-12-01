import Foundation
import Testing
@testable import CmuxNextAgentPane

/// While the engine starts the pane shows nothing (Leo, 2026-10-29: "STOP SHOWING FUCKING
/// BULLSHIT ON LOAD"); only a failure the page's retries cannot outlast is said at once.
struct AgentPaneHostErrorTransientTests {
    @Test func anEngineStartingIsTransient() {
        let transient: [AgentPaneHostError] = [.timedOut, .engineStarting]
        for error in transient { #expect(error.isTransient, "\(error)") }
    }
}
