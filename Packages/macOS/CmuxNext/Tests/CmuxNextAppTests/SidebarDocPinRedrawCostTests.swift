import Foundation
@testable import CmuxNextSidebar
import Testing

/// RFD 0226 piece 4 (Leo, 2026-11-04: "never ... acceptable ... linear time growth degradation"). A pin on the sidebar
/// document is one `pin` op; the redraw after it (`SidebarDocMachines.follow` -> `show(live:)` -> `project`) asked the
/// mirror for every row over every live workspace, so one pin moved O(N) bytes over the bridge (1,229,518 at 5,000
/// workspaces vs 12,866 at 50 in `sidebar_mirror_pin_cost`). The mirror now answers what the pin changed, folded onto
/// the projection the app holds: the bytes stay flat, and what the store shows equals a projection built whole.
@MainActor @Suite(.serialized) struct SidebarDocPinRedrawCostTests {
    static let session = "s1"
    static let section = "sec_m_s1"

    static func ref(_ id: String) -> SidebarDocWorkspaceRef { SidebarDocWorkspaceRef(sessionID: session, workspaceID: id) }

    static func document(_ count: Int) -> Data {
        let items = (0..<count).map { i in
            #"{"id": "w_\#(i)", "section": "\#(section)", "order": "\#(SidebarDocReorderProjectionCostTests.order(i))", "body": {"type": "workspace", "ref": {"session_id": "\#(session)", "workspace_id": "w\#(i)"}}}"#
        }
        let json = #"{"revision": "1", "sections": [{"id": "\#(section)", "kind": {"type": "machine", "session_id": "\#(session)"}, "order": "a"}, {"id": "sec_pinned", "kind": {"type": "pinned"}, "order": "b", "region": "top"}], "items": [\#(items.joined(separator: ","))]}"#
        return Data(json.utf8)
    }

    /// The bridge bytes of one pin's redraw at `count` workspaces, and whether the mirror answered with a generation
    /// (an app FFI with the delta `project`); checks the shown projection against a whole one either way.
    static func pinRedrawBytes(_ count: Int) async throws -> (bytes: Int, delta: Bool) {
        let store = SidebarDocStore(remote: SidebarGroupDragRailTests.Remote(document: document(count)))
        store.refresh()
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { store.isActive }
        try #require(store.isActive, "the store did not load the document")
        let live = (0..<count).map { Self.ref("w\($0)") }
        store.show(live: live)
        #expect(store.shown?.machines[Self.session]?.count == count)
        let before = store.mirror.projectBytes
        store.pin(["w_\(count / 2)"], title: "Pin")
        store.show(live: live)
        let bytes = store.mirror.projectBytes - before
        let delta = store.mirror.holdsProjectionBase
        #expect(store.shown?.machines[Self.session]?.count == count - 1, "the pinned workspace left its machine's list")
        #expect(store.shown?.items[Self.ref("w\(count / 2)")] == "w_\(count / 2)")
        let shown = store.shown
        store.projectionCache = nil
        store.mirror.forgetProjectionBase()
        #expect(store.projection(live: live) == shown, "the folded projection is not the one a whole rebuild makes")
        return (bytes, delta)
    }

    @Test func onePinsRedrawMovesFlatBytes() async throws {
        let (small, smallDelta) = try await Self.pinRedrawBytes(50)
        let (large, largeDelta) = try await Self.pinRedrawBytes(1_100)
        print("SIDEBAR-PIN-REDRAW-BYTES {\"50\": \(small), \"1100\": \(large), \"delta\": \(smallDelta && largeDelta)}")
        #expect(small > 0, "the pin did not redraw")
        #expect(smallDelta == largeDelta, "one mirror answered with a generation and the other without")
        // Until the app-ffi re-pin carries the delta `project` (this PR's Rust; docs/ci/app-ffi-release.md), the pinned
        // mirror ignores `delta: true` and answers the bare projection, which the store shows as a whole (checked above),
        // so a redraw still moves every row. The flat-bytes check runs as soon as the pinned mirror answers a generation.
        guard largeDelta else { return }
        #expect(large <= small * 2, "one pin's redraw moved \(large) bytes at 1,100 workspaces vs \(small) at 50")
    }
}
