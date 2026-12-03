import Foundation
import XCTest

/// D. Workspaces. Reference: the mock store's Manaflow team (`-cmux-mobile-tab workspaces`).
extension Manifest {
    static let refListArgs = refArgs + ["-cmux-mobile-tab", "workspaces"]
    static let newListArgs = newArgs() + ["-cmux-tab", "workspaces"]

    static func refList(_ w: Walker) throws {
        try w.wait(w.any(id: "workspace.row.ws-cmux"), "the row workspace.row.ws-cmux", timeout: 30)
    }

    static func newList(_ w: Walker) throws {
        try w.wait(w.any(idPrefix: "workspace.row.").firstMatch, "a workspace row (workspace.row.*)", timeout: 20)
    }

    /// The candidate's first workspace row (its identifier differs with the sample data).
    static func newFirstRow(_ w: Walker) -> XCUIElement {
        w.app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.row.")).firstMatch
    }

    static var workspaces: [StateDef] {
        [
            StateDef(
                id: "D1", title: "Workspaces: populated",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, steps: refList)),
                new: .yes(Recipe(args: newListArgs, steps: newList))
            ),
            StateDef(
                id: "D2", title: "Workspaces: no Mac",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-demo", "connect-mac-no-account"], env: refEnv, settle: 1.5, steps: { w in
                    try w.wait(w.any(id: "workspaces.connect-mac"), "the page workspaces.connect-mac", timeout: 30)
                })),
                new: .yes(Recipe(args: newArgs() + ["-cmux-fixture-macs", "0", "-cmux-tab", "workspaces"], settle: 1.5, steps: { w in
                    try w.wait(w.app.staticTexts["Connect your Mac"], "the title \"Connect your Mac\"", timeout: 20)
                }))
            ),
            StateDef(
                id: "D3", title: "Workspaces: a Mac, no workspaces",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-no-restore", "-cmux-mobile-demo", "retry-empty-mac-redial"], env: refEnv, settle: 1.5, steps: { w in
                    try w.wait(w.any(id: "workspaces.empty.all"), "the page workspaces.empty.all", timeout: 30)
                })),
                new: .yes(Recipe(args: newArgs() + ["-cmux-fixture-macs", "1", "-cmux-fixture-workspaces", "NO", "-cmux-tab", "workspaces"], settle: 1.5, steps: { w in
                    try w.wait(w.any(labelContains: "No workspaces"), "a label containing \"No workspaces\"", timeout: 20)
                }))
            ),
            StateDef(
                id: "D4", title: "Workspaces: loading",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-no-restore", "-cmux-mobile-demo", "retry-first-launch"], env: refEnv, settle: 0.5, quick: true, steps: { w in
                    try w.wait(w.any(id: "workspaces.loading"), "the page workspaces.loading", timeout: 30)
                })),
                new: .yes(Recipe(args: newArgs("slow") + ["-cmux-tab", "workspaces"], settle: 0.5, quick: true, steps: { w in
                    try w.wait(w.any(labelContains: "Loading workspaces"), "a label containing \"Loading workspaces\"", timeout: 10)
                }))
            ),
            StateDef(
                id: "D5", title: "Workspaces: failed",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-no-restore", "-cmux-mobile-demo", "retry-workspaces"], env: refEnv, settle: 1.5, steps: { w in
                    try w.wait(w.any(id: "workspaces.retry"), "the page workspaces.retry", timeout: 30)
                })),
                new: .yes(Recipe(args: newArgs("failing") + ["-cmux-tab", "workspaces"], settle: 1.5, steps: { w in
                    try w.wait(w.any(labelContains: "Couldn't load"), "a label containing \"Couldn't load\"", timeout: 40)
                }))
            ),
            StateDef(
                id: "D6", title: "Workspaces: filter menu",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, settle: 1.0, steps: { w in
                    try refList(w)
                    try w.tap(w.any(id: "workspaces.filter"), "the Filter button (workspaces.filter)")
                    try w.wait(w.any(id: "workspaces.filter.all"), "the menu item workspaces.filter.all", timeout: 5)
                })),
                new: .yes(Recipe(args: newListArgs, settle: 1.0, steps: { w in
                    try newList(w)
                    try w.tap(w.any(id: "workspaces.filter"), "the Filter button (workspaces.filter)")
                    try w.wait(w.any(id: "workspaces.filter.all"), "the menu item workspaces.filter.all", timeout: 5)
                }))
            ),
            StateDef(
                id: "D7", title: "Workspaces: new-workspace menu (long press on New Workspace)",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, settle: 1.0, steps: { w in
                    try refList(w)
                    try w.longPress(w.any(id: "workspaces.new"), "the New Workspace button (workspaces.new)")
                    try w.wait(w.any(id: "workspaces.newTerminal"), "the menu item workspaces.newTerminal", timeout: 5)
                })),
                new: .yes(Recipe(args: newListArgs, settle: 1.0, steps: { w in
                    try newList(w)
                    try w.longPress(w.any(id: "workspaces.new"), "the New Workspace button (workspaces.new)")
                    try w.wait(w.any(id: "workspaces.newTerminal"), "the menu item workspaces.newTerminal", timeout: 5)
                }))
            ),
            StateDef(
                id: "D8", title: "Workspaces: row menu (long press on the first row)",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, settle: 1.2, steps: { w in
                    try refList(w)
                    try w.longPress(w.app.buttons["workspace.row.ws-cmux"], "the row workspace.row.ws-cmux")
                    try w.wait(w.app.buttons["Rename"], "the menu item \"Rename\"", timeout: 5)
                })),
                new: .yes(Recipe(args: newListArgs, settle: 1.2, steps: { w in
                    try newList(w)
                    try w.longPress(newFirstRow(w), "the first workspace row")
                    try w.wait(w.app.buttons["Rename"], "the menu item \"Rename\"", timeout: 5)
                }))
            ),
            StateDef(
                id: "D9", title: "Workspaces: row swipe actions (first row)",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, steps: { w in
                    try refList(w)
                    try w.swipeRowOpen(w.app.buttons["workspace.row.ws-cmux"], "the row workspace.row.ws-cmux")
                    try w.wait(w.app.buttons["Close"], "the swipe action \"Close\"", timeout: 5)
                })),
                new: .yes(Recipe(args: newListArgs, steps: { w in
                    try newList(w)
                    try w.swipeRowOpen(newFirstRow(w), "the first workspace row")
                    try w.wait(w.app.buttons["Close"], "the swipe action \"Close\"", timeout: 5)
                }))
            ),
            StateDef(
                id: "D10", title: "Workspaces: search (query \"cmux\")",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, settle: 1.5, steps: { w in
                    try refList(w)
                    try w.openSearch()
                    w.type("cmux")
                    try w.waitGone(w.any(id: "workspace.row.ws-blog"), "the row \"blog\", which does not match")
                })),
                new: .yes(Recipe(args: newListArgs, settle: 1.5, steps: { w in
                    try newList(w)
                    try w.openSearch()
                    w.type("cmux")
                    w.pause(1.0)
                }))
            ),
            StateDef(
                id: "D11", title: "Workspaces: the section of a Mac that is not connected (scrolled to the end, opened)",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, settle: 1.0, steps: { w in
                    try refList(w)
                    try w.tap(w.any(id: "workspaces.fold.mbp"), "the fold workspaces.fold.mbp")
                    try w.wait(w.any(id: "workspace.row.ws-zed"), "the row workspace.row.ws-zed", timeout: 5)
                    w.scrollToEnd()
                })),
                new: .yes(Recipe(args: newListArgs, settle: 1.0, steps: { w in
                    try newList(w)
                    let fold = w.any(idPrefix: "workspaces.fold.").firstMatch
                    try w.bringUp(fold, "a Mac fold (workspaces.fold.*)", tries: 30)
                    try w.tap(fold, "the first Mac fold")
                    w.scrollToEnd()
                }))
            ),
            StateDef(
                id: "D12", title: "Workspaces: icon picker",
                ref: .yes(Recipe(args: refListArgs, env: refEnv, settle: 1.2, steps: { w in
                    try refList(w)
                    try w.longPress(w.app.buttons["workspace.row.ws-cmux"], "the row workspace.row.ws-cmux")
                    let appearance = w.app.buttons["Appearance"].firstMatch
                    for _ in 0..<3 where !(appearance.exists && appearance.isHittable) { w.scrollUp(points: 250); w.pause(0.4) }
                    try w.tap(appearance, "the menu item \"Appearance\"", timeout: 5)
                    try w.tap(w.any(labelContains: "Set Icon"), "the menu item \"Set Icon…\"", timeout: 5)
                    try w.wait(w.any(id: "iconPicker"), "the sheet iconPicker", timeout: 8)
                })),
                new: .yes(Recipe(args: newListArgs, settle: 1.2, steps: { w in
                    try newList(w)
                    try w.longPress(newFirstRow(w), "the first workspace row")
                    let appearance = w.app.buttons["Appearance"].firstMatch
                    for _ in 0..<3 where !(appearance.exists && appearance.isHittable) { w.scrollUp(points: 250); w.pause(0.4) }
                    try w.tap(appearance, "the menu item \"Appearance\"", timeout: 5)
                    try w.tap(w.any(labelContains: "Set Icon"), "the menu item \"Set Icon…\"", timeout: 5)
                    try w.wait(w.any(id: "iconPicker"), "the sheet iconPicker", timeout: 8)
                }))
            ),
        ]
    }
}
