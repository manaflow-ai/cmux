@testable import CmuxNextBrowserAutomation
import Testing

/// A browser session's new tab opens beside its caller, never in the person's focused pane
/// (https://github.com/manaflow-ai/cmux/issues/74419). On a dev build a REPL session whose caller
/// workspace the app no longer showed opened its tab in Home beside the Chief: the store found no
/// pane for the caller, and the app fell back to the focused pane. A caller the session names but
/// the app does not place is now refused; only a session naming no caller may use the focused pane.
struct AutomationTabPlaceCallerTests {
    static let workspace = "1DC94849-55E9-4DB5-8AF5-1D81A5A5E6D7"

    @Test func theCallersPaneIsUsed() throws {
        let place = AutomationTabPlace(workspace: Self.workspace)
        #expect(try place.callerPane(3, usable: { _ in true }) == 3)
    }

    @Test(arguments: [
        AutomationTabPlace(workspace: "1DC94849-55E9-4DB5-8AF5-1D81A5A5E6D7"),
        AutomationTabPlace(terminal: "term_gone"),
        AutomationTabPlace(workspace: "1DC94849-55E9-4DB5-8AF5-1D81A5A5E6D7", terminal: "term_gone"),
    ])
    func aCallerTheAppNoLongerPlacesIsRefusedNotGivenTheFocusedPane(place: AutomationTabPlace) {
        #expect(throws: AutomationTabError.self) { _ = try place.callerPane(Int?.none, usable: { _ in true }) }
    }

    @Test func aCallersPaneThatCannotHoldTheTabIsRefused() {
        // An incognito pane: the tab must not fall through to the focused pane either.
        let place = AutomationTabPlace(workspace: Self.workspace)
        #expect(throws: AutomationTabError.self) { _ = try place.callerPane(3, usable: { _ in false }) }
    }

    @Test func aSessionNamingNoCallerMayUseTheFocusedPane() throws {
        #expect(try AutomationTabPlace().callerPane(Int?.none, usable: { _ in true }) == nil)
    }

    @Test func theRefusalTellsTheAgentWhatToDo() {
        let message = AutomationTabError.callerUnavailable.errorDescription ?? ""
        #expect(message.contains("no tab opened"))
        #expect(message.contains("tabs.use"))
    }
}
