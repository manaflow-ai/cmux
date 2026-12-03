import Foundation
import XCTest

/// E. The workspace screen. Reference: the mock workspace "cmux" (three tabs: Claude, zsh,
/// Swift docs), opened from the list or by a demo.
extension Manifest {
    static let tabCard = NSPredicate(format: "label ENDSWITH %@", ", tab")

    static func refOpenCmux(_ w: Walker) throws {
        try refList(w)
        try w.tap(w.app.buttons["workspace.row.ws-cmux"], "the row workspace.row.ws-cmux")
        try w.wait(w.app.buttons["Tabs"].firstMatch, "the Tabs button of the workspace page", timeout: 15)
    }

    static func refOpenGrid(_ w: Walker) throws {
        try refOpenCmux(w)
        try w.tap(w.app.buttons["Tabs"].firstMatch, "the Tabs button")
        try w.wait(w.app.buttons.matching(tabCard).firstMatch, "a tab card (a button whose label ends with \", tab\")", timeout: 8)
    }

    static func newOpenWorkspace(_ w: Walker) throws {
        try w.wait(w.any(idPrefix: "workspace.ws-").firstMatch, "the workspace page (workspace.ws-*)", timeout: 20)
    }

    static func newOpenGrid(_ w: Walker) throws {
        try newOpenWorkspace(w)
        try w.wait(w.app.buttons.matching(tabCard).firstMatch, "a tab card (a button whose label ends with \", tab\")", timeout: 10)
    }

    static let newWorkspaceArgs = newArgs() + ["-cmux-open", "workspace"]
    static let newGridArgs = newArgs() + ["-cmux-open", "workspace", "-cmux-grid", "YES"]

    static var workspaceScreen: [StateDef] {
        [
            StateDef(
                id: "E1", title: "Workspace: terminal tab",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-demo", "ws-terminal-idle"], env: refEnv, settle: 6.0, steps: { w in
                    try w.wait(w.app.buttons["Tabs"].firstMatch, "the Tabs button of the workspace page", timeout: 30)
                })),
                new: .yes(Recipe(args: newWorkspaceArgs, settle: 6.0, steps: newOpenWorkspace))
            ),
            StateDef(
                id: "E2", title: "Workspace: tab grid, 3 tabs",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, settle: 1.5, steps: refOpenGrid)),
                new: .yes(Recipe(args: newGridArgs, settle: 1.5, steps: newOpenGrid))
            ),
            StateDef(
                id: "E3", title: "Workspace: tab grid, many tabs",
                ref: .no("no mock workspace has more than three tabs (CmuxMobileModel/MockData.swift:28-124) and no launch flag or demo adds tabs to one; a demo case that seeds a workspace with many tabs would be needed."),
                new: .no("PENDING in the harness: candidate recipe for a many-tab workspace not written yet.")
            ),
            StateDef(
                id: "E4", title: "Workspace: tab menu (long press on a tab card)",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, settle: 1.2, steps: { w in
                    try refOpenGrid(w)
                    try w.longPress(w.app.buttons.matching(tabCard).firstMatch, "the first tab card")
                    try w.wait(w.any(labelContains: "Close Tab"), "the menu item \"Close Tab\"", timeout: 5)
                })),
                new: .yes(Recipe(args: newGridArgs, settle: 1.2, steps: { w in
                    try newOpenGrid(w)
                    try w.longPress(w.app.buttons.matching(tabCard).firstMatch, "the first tab card")
                    try w.wait(w.any(labelContains: "Close Tab"), "the menu item \"Close Tab\"", timeout: 5)
                }))
            ),
            StateDef(
                id: "E5", title: "Workspace: tab group page",
                ref: .no("the reference has no tab groups: the tabs library says so (Packages/iOS/CmuxTabsKit/Sources/CmuxTabsKit/UI/TabOverview.swift:461-462, \"the kit has no tab groups\"). The manifest's author must say which reference screen E5 means."),
                new: .no("the reference has no such state (see the reference side); nothing to walk until E5 is defined.")
            ),
            StateDef(
                id: "E6", title: "Workspace: close question (grid More, Close All Tabs)",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, settle: 1.0, steps: { w in
                    try refOpenGrid(w)
                    try w.tap(w.app.buttons["tabs.overview.more"], "the grid's More button (tabs.overview.more)")
                    try w.tap(w.any(labelContains: "Close All"), "the menu item \"Close All…\"", timeout: 5)
                    try w.wait(w.any(id: "tabs.closeAll.confirm"), "the confirmation button tabs.closeAll.confirm", timeout: 5)
                })),
                new: .yes(Recipe(args: newGridArgs, settle: 1.0, steps: { w in
                    try newOpenGrid(w)
                    try w.tap(w.app.buttons["tabs.overview.more"], "the grid's More button (tabs.overview.more)")
                    try w.tap(w.any(labelContains: "Close All"), "the menu item \"Close All…\"", timeout: 5)
                    try w.wait(w.any(id: "tabs.closeAll.confirm"), "the confirmation button tabs.closeAll.confirm", timeout: 5)
                }))
            ),
            StateDef(
                id: "E7", title: "Workspace: rename (Page Menu, Rename Tab…)",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, settle: 1.2, steps: { w in
                    try refOpenCmux(w)
                    try w.tap(w.app.buttons["Page Menu"].firstMatch, "the Page Menu button")
                    try w.tap(w.any(labelContains: "Rename Tab"), "the menu item \"Rename Tab…\"", timeout: 5)
                    try w.wait(w.app.alerts.firstMatch, "the rename alert", timeout: 5)
                })),
                new: .yes(Recipe(args: newWorkspaceArgs, settle: 1.2, steps: { w in
                    try newOpenWorkspace(w)
                    try w.tap(w.app.buttons["Page Menu"].firstMatch, "the Page Menu button", timeout: 10)
                    try w.tap(w.any(labelContains: "Rename Tab"), "the menu item \"Rename Tab…\"", timeout: 5)
                    try w.wait(w.app.alerts.firstMatch, "the rename alert", timeout: 5)
                }))
            ),
            StateDef(
                id: "E8", title: "Workspace: browser tab",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-demo", "ws-browser-idle"], env: refEnv, settle: 6.0, steps: { w in
                    try w.wait(w.app.buttons["Tabs"].firstMatch, "the Tabs button of the workspace page", timeout: 30)
                })),
                new: .no("PENDING in the harness: candidate recipe for a browser tab not written yet.")
            ),
            StateDef(
                id: "E9", title: "Workspace: agent chat tab",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-demo", "kbd-tab"], env: refEnv, settle: 5.0, steps: { w in
                    try w.wait(w.app.buttons["Tabs"].firstMatch, "the Tabs button of the workspace page", timeout: 30)
                })),
                new: .no("PENDING in the harness: candidate recipe for an agent chat tab not written yet.")
            ),
            StateDef(
                id: "E10", title: "Workspace: toast (a refused tab)",
                ref: .yes(Recipe(args: refListArgs + ["-cmux-mobile-toast-demo"], env: refEnv, settle: 1.5, steps: { w in
                    try refOpenCmux(w)
                })),
                new: .no("PENDING in the harness: candidate recipe for a toast not written yet.")
            ),
        ]
    }
}
