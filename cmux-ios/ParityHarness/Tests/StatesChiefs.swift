import Foundation
import XCTest

/// B. Chiefs. The reference's screen is Home. Its sample content for a populated Home is the
/// `home-showcase` demo (eight fictional conversations, two pinned); the candidate has no scenario
/// with that content yet (NEEDS.md, N1), so it is walked on `-cmux-fixture populated`.
extension Manifest {
    static let refHomeArgs = refArgs + ["-cmux-mobile-demo", "home-showcase"]

    /// Reference: Home with the showcase rows on screen.
    static func refHome(_ w: Walker) throws {
        try w.wait(w.any(id: "home.pin.showcase-1"), "the pinned tile home.pin.showcase-1", timeout: 30)
        try w.wait(w.any(id: "home.row.showcase-4"), "the row home.row.showcase-4")
    }

    /// Candidate: Chiefs with the sample rows on screen.
    static func newChiefs(_ w: Walker) throws {
        try w.wait(w.any(id: "home.row.chief-5"), "the row home.row.chief-5", timeout: 20)
    }

    static var chiefs: [StateDef] {
        [
            StateDef(
                id: "B1", title: "Chiefs: populated",
                ref: .yes(Recipe(args: refHomeArgs, env: refEnv, steps: refHome)),
                new: .yes(Recipe(args: newArgs(), steps: newChiefs))
            ),
            StateDef(
                id: "B2", title: "Chiefs: none",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-tab", "home"],
                                 env: refEnv.merging(["CMUX_MOBILE_LIST_SCREEN": "home", "CMUX_MOBILE_LIST_COUNT": "0", "CMUX_MOBILE_LIST_PASSES": "0"]) { a, _ in a },
                                 steps: { w in
                    try w.wait(w.any(id: "home.empty"), "the empty note (home.empty)", timeout: 30)
                })),
                new: .yes(Recipe(args: newArgs("empty"), steps: { w in
                    try w.wait(w.any(id: "home.empty"), "the empty note (home.empty)", timeout: 20)
                }))
            ),
            StateDef(
                id: "B3", title: "Chiefs: loading",
                ref: .no("the reference's mock mode has no hook that holds Home in its loading note (home.note.loading needs rows == nil with a Mac tracked live; every Home demo seeds rows). A new demo case would be needed."),
                new: .yes(Recipe(args: newArgs("slow"), settle: 0.3, quick: true, steps: { w in
                    try w.wait(w.any(id: "chiefs.list.loading"), "the loading state (chiefs.list.loading)", timeout: 10)
                }))
            ),
            StateDef(
                id: "B4", title: "Chiefs: failed",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-no-restore", "-cmux-mobile-demo", "retry-home-unreachable-empty"], env: refEnv, settle: 3.0, steps: { w in
                    try w.wait(w.any(id: "home.note.problem"), "the problem note (home.note.problem)", timeout: 30)
                    try w.wait(w.app.buttons["Retry"], "the Retry button")
                })),
                new: .yes(Recipe(args: newArgs("failing"), settle: 1.0, steps: { w in
                    try w.wait(w.any(id: "chiefs.list.failed"), "the failed state (chiefs.list.failed; it shows 10 s after launch)", timeout: 30)
                }))
            ),
            StateDef(
                id: "B5", title: "Chiefs: search, results (query \"Release\")",
                ref: .yes(Recipe(args: refHomeArgs, env: refEnv, settle: 1.5, steps: { w in
                    try refHome(w)
                    try w.openSearch()
                    w.type("Release")
                    try w.waitGone(w.any(id: "home.row.showcase-4"), "the row \"Design review\", which does not match")
                })),
                new: .yes(Recipe(args: newArgs(), settle: 1.5, steps: { w in
                    try newChiefs(w)
                    try w.openSearch()
                    w.type("Release")
                    try w.wait(w.any(id: "home.row.chief-1"), "the row home.row.chief-1 (\"Release Chief\" as a search result)")
                }))
            ),
            StateDef(
                id: "B6", title: "Chiefs: search, none (query \"zzqqxx\")",
                ref: .yes(Recipe(args: refHomeArgs, env: refEnv, settle: 1.5, steps: { w in
                    try refHome(w)
                    try w.openSearch()
                    w.type("zzqqxx")
                    try w.wait(w.any(id: "home.empty"), "the note \"No Results\" (home.empty)")
                })),
                new: .yes(Recipe(args: newArgs(), settle: 1.5, steps: { w in
                    try newChiefs(w)
                    try w.openSearch()
                    w.type("zzqqxx")
                    try w.wait(w.any(id: "home.empty"), "the note \"No Results\" (home.empty)")
                }))
            ),
            StateDef(
                id: "B7", title: "Chiefs: row swipe actions",
                ref: .yes(Recipe(args: refHomeArgs, env: refEnv, steps: { w in
                    try refHome(w)
                    try w.swipeRowOpen(w.any(id: "home.row.showcase-4"), "the row home.row.showcase-4")
                    try w.wait(w.app.buttons["Pin"], "the swipe action \"Pin\"", timeout: 5)
                })),
                new: .yes(Recipe(args: newArgs(), steps: { w in
                    try newChiefs(w)
                    try w.swipeRowOpen(w.any(id: "home.row.chief-5"), "the row home.row.chief-5")
                    try w.wait(w.app.buttons["Pin"], "the swipe action \"Pin\"", timeout: 5)
                }))
            ),
            StateDef(
                id: "B8", title: "Chiefs: row menu (long press)",
                ref: .yes(Recipe(args: refHomeArgs, env: refEnv, settle: 1.2, steps: { w in
                    try refHome(w)
                    try w.longPress(w.any(id: "home.row.showcase-4"), "the row home.row.showcase-4")
                    try w.wait(w.any(id: "home.row.delete"), "the menu item home.row.delete", timeout: 5)
                })),
                new: .yes(Recipe(args: newArgs(), settle: 1.2, steps: { w in
                    try newChiefs(w)
                    try w.longPress(w.any(id: "home.row.chief-5"), "the row home.row.chief-5")
                    try w.wait(w.any(id: "home.row.delete"), "the menu item home.row.delete", timeout: 5)
                }))
            ),
            StateDef(
                id: "B9", title: "Chiefs: pinned tiles (reference: the same screen as B1, two tiles)",
                ref: .yes(Recipe(args: refHomeArgs, env: refEnv, steps: { w in
                    try refHome(w)
                    try w.wait(w.any(id: "home.pin.showcase-2"), "the pinned tile home.pin.showcase-2")
                })),
                new: .yes(Recipe(args: newArgs(), steps: { w in
                    try newChiefs(w)
                    try w.wait(w.any(id: "home.pin.chief-0"), "the pinned tile home.pin.chief-0")
                }))
            ),
            StateDef(
                id: "B10", title: "Chiefs: creating row",
                ref: .no("not reachable in the reference's mock mode: home.chief.creating shows only while ChiefSources.creatingChief is set, which needs a real Cloud configuration (no demo, flag or UI test sets it)."),
                new: .no("the sample Chief repository creates at once (no delay), so home.chief.creating is on screen for about one frame (see NEEDS.md, N4).")
            ),
            StateDef(
                id: "B11", title: "Chiefs: team drawer open",
                ref: .yes(Recipe(args: refHomeArgs + ["-cmux-mobile-sidebar-open"], env: refEnv, settle: 1.5, steps: { w in
                    try w.wait(w.app.buttons["Close teams"], "the scrim button \"Close teams\"", timeout: 30)
                    try w.wait(w.any(id: "home.pin.showcase-1"), "the showcase rows behind the drawer", timeout: 30)
                })),
                new: .yes(Recipe(args: newArgs() + ["-cmux-drawer", "YES"], settle: 1.5, steps: { w in
                    try w.wait(w.app.buttons["Close teams"], "the scrim button \"Close teams\"", timeout: 20)
                }))
            ),
            StateDef(
                id: "B12", title: "Chiefs: Mac picker",
                ref: .yes(Recipe(args: refHomeArgs, env: refEnv, settle: 1.0, steps: { w in
                    try refHome(w)
                    try w.tap(w.any(id: "home.mac"), "the Mac menu button (home.mac)")
                    try w.wait(w.any(id: "home.mac.mac-studio"), "the menu item home.mac.mac-studio", timeout: 5)
                })),
                new: .yes(Recipe(args: newArgs(), settle: 1.0, steps: { w in
                    try newChiefs(w)
                    try w.tap(w.any(id: "home.mac"), "the Mac menu button (home.mac)", timeout: 5)
                    try w.wait(w.any(idPrefix: "home.mac.").firstMatch, "a menu item home.mac.*", timeout: 5)
                }))
            ),
        ]
    }
}
