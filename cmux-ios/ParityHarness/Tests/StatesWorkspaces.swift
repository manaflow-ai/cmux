import Foundation
import XCTest

extension Manifest {
    static var workspaces: [StateDef] {
        [
            StateDef(
                id: "D1", title: "Workspaces, populated",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-tab", "workspaces"], env: refEnv, steps: { w in
                    try w.wait(w.app.staticTexts["Needs You"], "the Needs You section title")
                })),
                new: .yes(Recipe(args: newArgs() + ["-cmux-tab", "workspaces"], steps: { w in
                    try w.wait(w.any(idPrefix: "workspace.row.").firstMatch, "a workspace row (identifier workspace.row.*)")
                }))
            ),
        ]
    }
    static var workspaceScreen: [StateDef] { [] }
    static var settings: [StateDef] { [] }
}
