@testable import CmuxNextAgentLanes
@testable import CmuxNextAgentPane
import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

    /// The sidebar's tree nests a workspace showing a VM child chat under the one showing its
    /// parent, from the parents the VM's daemon listed; a chat of this Mac still follows its lane.
    @Test func aRemoteChildsWorkspaceNestsUnderItsParents() {
        let parent = WorkspaceID("ws-parent"), child = WorkspaceID("ws-child"), other = WorkspaceID("ws-other")
        let vm = "registry:vm-store"
        let chats: [(WorkspaceID, [AgentSessionRef])] = [
            (parent, [AgentSessionRef(host: vm, session: "vm-chat")]),
            (child, [AgentSessionRef(host: vm, session: "vm-child")]),
            (other, [AgentSessionRef(host: vm, session: "vm-other")]),
        ]
        let pass = SidebarSessionTreeFeed.pass(chats, lanes: [:], remoteParentsByHost: [vm: ["vm-child": "vm-chat"]],
                                               localHost: "install:mac", pullRequests: [:])
        #expect(pass.state.parents == [child: parent])
        let none = SidebarSessionTreeFeed.pass(chats, lanes: [:], localHost: "install:mac", pullRequests: [:])
        #expect(none.state.parents.isEmpty)
    }

    @MainActor private final class Opened { var ids: [String] = [] }

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }
}
