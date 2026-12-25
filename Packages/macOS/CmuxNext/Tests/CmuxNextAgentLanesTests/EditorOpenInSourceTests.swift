import CmuxNextAgentLanes
import CmuxNextSettings
import Testing

@MainActor
struct EditorOpenInSourceTests {
    /// The palette's Open In page: on a chat its folder's own actions, else the focused terminal's folder.
    @Test func thePalettesOpenInRunsTheFolderActionOfWhatIsFocused() {
        #expect(EditorOpenInSource.route("zed", chat: true).0 == "agentPane.openCwdInApp")
        #expect(EditorOpenInSource.route("zed", chat: true).1 == ["app": .string("zed")])
        #expect(EditorOpenInSource.route("finder", chat: true).0 == "agentPane.revealCwdInFinder")
        #expect(EditorOpenInSource.route("terminal", chat: true).0 == "agentPane.openCwdInTerminal")
        #expect(EditorOpenInSource.route("finder", chat: false).0 == "palette.terminalOpenDirectory")
        #expect(EditorOpenInSource.route("zed", chat: false).1 == ["app": .string("zed")])
    }
}
