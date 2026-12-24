import AppKit
import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Cmd-N's row reached the screen only as it faded in: the list drew it in the press's turn, but its opacity rode a
/// 0 to 1 spring on the render server, and under load the film first saw it about half visible, 4 to 8 refreshes later
/// (TRY-CMDN-2: shown opacity 0.00 at the first commit, 0.57 to 0.79 three to five refreshes on). The row a person just
/// asked for is at full opacity in the commit of the press; only rows nobody here asked for (an agent's, the CLI's)
/// still fade in.
@MainActor @Suite(.serialized, .closesItsWindows)
struct CmdNOwnRowShowsWholeTests {
    private static func sections(_ ids: [Int]) -> [CmuxNextSidebar.SidebarSection] {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: ids.map {
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64($0)), key: nil,
                              resourceID: ResourceID(rawValue: "ws-\($0)"), name: "w\($0)")
        }))
        return SidebarMapping.shared.sections(store.sidebarSections, machine: SidebarMachine(id: .local, name: "This Mac", kind: .local))
    }

    private static func key(_ id: Int) throws -> SidebarRowKey {
        .workspace(try #require(sections([id]).first?.workspaces.first?.id))
    }

    /// Workspaces `ids` in a window on screen, the first selected, new rows on `motion` with new-workspace motion on.
    private static func sidebar(_ ids: [Int], motion: SidebarInsertMotion) throws -> (SidebarModel, SidebarListView, restore: () -> Void) {
        let start = sections(ids)
        let model = SidebarModel(sections: start, activeWorkspaceID: try #require(start.first?.workspaces.first?.id))
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 240, height: 480)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 240, height: 480), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(sidebar)
        window.orderFrontRegardless()
        if window.screen == nil { window.close() }
        try #require(window.screen != nil)
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        TunableStore.shared.set(SidebarInsertMotion.tunable.key, .choice(motion.rawValue))
        let kinds = DesignSettings.shared.enabledAnimations
        DesignSettings.shared.enabledAnimations.insert(.newWorkspace)
        return (model, sidebar.list, {
            DesignSettings.shared.enabledAnimations = kinds
            TunableStore.shared.set(SidebarInsertMotion.tunable.key, nil)
            window.close()
        })
    }

    /// The person's Cmd-N at the top, selected, with motion on: in the apply's own turn the new row's view and layer are
    /// opaque and its layer carries no opacity animation, under the shipped snap motion and under the grow motions.
    @Test(.enabled("needs an awake display and animations on") { await GUIAnimationTestSupport.animatesHere() },
          arguments: [SidebarInsertMotion.snap, .nudge, .spring])
    func thePersonsNewRowIsOpaqueInThePressCommit(_ motion: SidebarInsertMotion) throws {
        let ids = Array(1...10)
        let (model, list, restore) = try Self.sidebar(ids, motion: motion)
        defer { restore() }
        let next = Self.sections([100] + ids)
        model.noteUserIntent() // the person's own Cmd-N
        model.sections = next
        if let id = next.first?.workspaces.first?.id { model.activeWorkspaceID = id }
        list.reload(animated: true, fromModel: true) // as the model change shows it (`showModelChange`)
        let view = try #require(list.rowViews[try Self.key(100)], "the new row has no view")
        let layer = try #require(view.layer)
        #expect(view.alphaValue == 1, "\(motion): the new row is not opaque")
        #expect(layer.opacity == 1, "\(motion): the new row's layer is not opaque")
        #expect(layer.animation(forKey: "opacity") == nil, "\(motion): the person's new row still fades in (animation keys: \(layer.animationKeys() ?? []))")
    }

    /// A new row nobody here asked for (an agent's, the CLI's; it does not take the selection) still fades in on the
    /// render server, also when it lands in the same reload as a request of the person's.
    @Test(.enabled("needs an awake display and animations on") { await GUIAnimationTestSupport.animatesHere() },
          arguments: [false, true])
    func aRowNobodyHereAskedForStillFadesIn(_ duringARequest: Bool) throws {
        let ids = Array(1...10)
        let (model, list, restore) = try Self.sidebar(ids, motion: .snap)
        defer { restore() }
        let next = Self.sections([100] + ids)
        if duringARequest { model.noteUserIntent() }
        model.sections = next // the selection stays on w1
        list.reload(animated: true, fromModel: true)
        let view = try #require(list.rowViews[try Self.key(100)], "the new row has no view")
        let fade = view.layer?.animation(forKey: "opacity") as? CABasicAnimation
        #expect(fade != nil, "a row nobody here asked for no longer fades in")
        #expect((fade?.fromValue as? NSNumber)?.floatValue == 0)
    }
}
