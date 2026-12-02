import Foundation
import Testing
@testable import CmuxNextDaemon

struct GeneratedTreeSnapshotWireTests {
    @Test func workspaceGroupReadsOldSharedAndCurrentPersonalReplies() throws {
        let shared = Data(#"{"groups":[{"id":"shared","parent":"ignored","depth":2}]}"#.utf8)
        let tree = try JSONDecoder().decode(DaemonTree.self, from: shared)
        #expect(tree.groups == [WorkspaceGroupSnapshot(id: "shared", name: "")])

        let personal = Data("""
        {"groups":[{"id":"g","name":"Work","color":"blue","collapsed":true,"index":1,
                    "profile":"room","top_index":3,"icon":"star","pinned":true}]}
        """.utf8)
        let state = try JSONDecoder().decode(PersonalState.self, from: personal)
        #expect(state.groups == [WorkspaceGroupSnapshot(
            id: "g", name: "Work", color: "blue", collapsed: true, index: 1,
            profile: "room", topIndex: 3, icon: "star", pinned: true
        )])
    }

    @Test func savedGroupReadsOptionalFieldsAndPreservesMemberKinds() throws {
        let data = Data("""
        {"id":"g","name":"Build","color":"blue","updated_at_ms":42,"icon":"star","openGroup":"ignored",
         "members":[{"kind":"terminal","terminal_id":"t","cwd":"/src","title":"shell"},
                    {"kind":"browser","url":"https://example.com","engine":"webkit","profile_id":"p"},
                    {"kind":"future"}, {"kind":null}]}
        """.utf8)
        let group = try JSONDecoder().decode(SavedTabGroupSnapshot.self, from: data)
        #expect(group == SavedTabGroupSnapshot(
            id: "g", name: "Build", color: "blue", updatedAtMs: 42, tabs: [
                SavedTab(kind: .pty, title: "shell", cwd: "/src", terminalID: "t"),
                SavedTab(kind: .browser, url: "https://example.com", engine: "webkit", profileID: "p"),
                SavedTab(kind: .other("future")),
                SavedTab(kind: .pty),
            ], icon: "star"
        ))
        let older = try JSONDecoder().decode(SavedTabGroupSnapshot.self, from: Data(#"{"id":"old"}"#.utf8))
        #expect(older == SavedTabGroupSnapshot(id: "old"))
    }

    @Test func invalidKnownFieldTypesStillFailToDecode() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(SavedTab.self, from: Data(#"{"kind":5}"#.utf8))
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(WorkspaceGroupSnapshot.self, from: Data(#"{"id":"g","pinned":1}"#.utf8))
        }
    }
}
