@testable import CmuxNextDaemon
import Foundation
import Testing

/// `Workspace.run_state`: a server that can put a workspace to sleep may say so in its list. The app keeps the word as
/// sent and follows it; a server that sends nothing leaves it nil.
@MainActor @Suite
struct WorkspaceRunStateTests {
    private func snapshot(_ field: String) throws -> WorkspaceSnapshot {
        let json = #"{"id":7,"name":"api","active":false,"screens":[]\#(field)}"#
        return try JSONDecoder().decode(WorkspaceSnapshot.self, from: Data(json.utf8))
    }

    @Test func theModelKeepsWhatTheServerSays() throws {
        for state in ["running", "asleep", "waking", "failed"] {
            #expect(WorkspaceModel(try snapshot(#","run_state":"\#(state)""#)).runState == state)
        }
    }

    @Test func aServerThatSaysNothingLeavesItNil() throws {
        #expect(WorkspaceModel(try snapshot("")).runState == nil)
        #expect(WorkspaceModel(try snapshot(#","run_state":null"#)).runState == nil)
    }

    /// A value from a newer server must not refuse the workspace, and so the whole list.
    @Test func anUnknownValueStillReadsTheWorkspace() throws {
        let model = WorkspaceModel(try snapshot(#","run_state":"hibernating""#))
        #expect(model.name == "api")
        #expect(model.runState == "hibernating")
    }

    @Test func theModelFollowsTheServer() throws {
        let model = WorkspaceModel(try snapshot(#","run_state":"asleep""#))
        model.update(try snapshot(#","run_state":"waking""#))
        #expect(model.runState == "waking")
        model.update(try snapshot(""))
        #expect(model.runState == nil, "a server that stopped saying it left the old word")
    }
}
