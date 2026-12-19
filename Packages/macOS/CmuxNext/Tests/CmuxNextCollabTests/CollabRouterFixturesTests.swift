import CmuxNextCollab
import Foundation
import Testing

/// Independent unit checks for `CollabWireCodec` strictness (`role` and `member_epoch` strictly required,
/// monotonic epochs across share/revoke/regrant, and WebSocket `error` frame decoding).
///
/// Actual Astra router fixture decoding lives separately in `CollabAstraIntegrationTests`.
@MainActor
struct CollabRouterFixturesTests {
    @Test func roleAndMemberEpochAreStrictlyRequiredInWorkspaceListDecoding() throws {
        let codec = CollabWireCodec()

        let validJSON = Data("""
        {
          "workspaces": [
            {
              "workspace_id": "remote_ws_01",
              "remote_workspace_id": "remote_ws_01",
              "display_name": "Staging",
              "role": "owner",
              "member_epoch": 1,
              "created_at": "2026-12-18T20:00:00.000Z"
            },
            {
              "workspace_id": "remote_ws_02",
              "remote_workspace_id": "remote_ws_02",
              "display_name": "Shared Editor Box",
              "role": "editor",
              "member_epoch": 2,
              "created_at": "2026-12-18T20:01:00.000Z"
            },
            {
              "workspace_id": "remote_ws_03",
              "remote_workspace_id": "remote_ws_03",
              "display_name": "Readonly Canary",
              "role": "viewer",
              "member_epoch": 3,
              "created_at": "2026-12-18T20:02:00.000Z"
            }
          ]
        }
        """.utf8)
        let decoded = try codec.decodeWorkspacesList(validJSON)
        #expect(decoded.map { $0.role } == [.owner, .editor, .viewer])
        #expect(decoded.map { $0.memberEpoch } == [1, 2, 3])

        // Omitted non-owner `role` MUST fail loudly (never silently default to viewer).
        let omittedRoleJSON = Data("""
        {
          "workspaces": [
            {
              "workspace_id": "remote_ws_02",
              "remote_workspace_id": "remote_ws_02",
              "display_name": "Missing Role",
              "member_epoch": 2,
              "created_at": "2026-12-18T20:01:00.000Z"
            }
          ]
        }
        """.utf8)
        #expect(throws: CollabError.self) {
            _ = try codec.decodeWorkspacesList(omittedRoleJSON)
        }

        // Omitted `member_epoch` MUST fail loudly.
        let omittedEpochJSON = Data("""
        {
          "workspaces": [
            {
              "workspace_id": "remote_ws_02",
              "remote_workspace_id": "remote_ws_02",
              "display_name": "Missing Epoch",
              "role": "editor",
              "created_at": "2026-12-18T20:01:00.000Z"
            }
          ]
        }
        """.utf8)
        #expect(throws: CollabError.self) {
            _ = try codec.decodeWorkspacesList(omittedEpochJSON)
        }
    }

    @Test func decodeShareRevokeRegrantAndAppendViaHTTPErrorFrame() throws {
        let codec = CollabWireCodec()

        let initialShare = try codec.decodeShareRow(Data("""
        {
          "workspace_id": "remote_ws_01",
          "user_id": "user_b",
          "role": "editor",
          "member_epoch": 1,
          "created_at": "2026-12-18T20:01:00.000Z",
          "revoked_at": null
        }
        """.utf8))
        #expect(initialShare.role == .editor)
        #expect(initialShare.memberEpoch == 1)
        #expect(initialShare.isActive)

        let revoked = try codec.decodeRevokeResult(Data("""
        {
          "workspace_id": "remote_ws_01",
          "user_id": "user_b",
          "revoked": true,
          "member_epoch": 2
        }
        """.utf8))
        #expect(revoked.revoked)
        #expect(revoked.memberEpoch == 2)

        let regrantViewer = try codec.decodeShareRow(Data("""
        {
          "workspace_id": "remote_ws_01",
          "user_id": "user_b",
          "role": "viewer",
          "member_epoch": 3,
          "created_at": "2026-12-18T20:06:00.000Z",
          "revoked_at": null
        }
        """.utf8))
        #expect(regrantViewer.role == .viewer)
        #expect(regrantViewer.memberEpoch == 3)
        #expect(regrantViewer.isActive)
        #expect(regrantViewer.memberEpoch > revoked.memberEpoch)

        // Omitted member_epoch on share row must also fail loudly.
        #expect(throws: CollabError.self) {
            _ = try codec.decodeShareRow(Data("""
            {
              "workspace_id": "remote_ws_01",
              "user_id": "user_b",
              "role": "editor",
              "created_at": "2026-12-18T20:01:00.000Z",
              "revoked_at": null
            }
            """.utf8))
        }

        // WebSocket error frame for WS append rejection (`contract.md` §4).
        let errFrame = try codec.decodeServerFrame(#"{"v":1,"t":"error","code":"collab.append_via_http","message":"durable events use POST /events"}"#)
        #expect(errFrame == .error(code: "collab.append_via_http", message: "durable events use POST /events"))
    }
}
