import XCTest

/// The screens the redundant-UI audit's lane I40 changed, light and dark (`retry-said-once-*`
/// demos, `DemoDriver+SaidOnce.swift`). See `UIStateCapture.swift`. Run at the base and at the
/// head for a PR's before and after frames.
/// - `list`: the Workspaces list: the navigation subtitle, the working rows' line 2, the tab badge.
/// - `asleep-empty`: every Mac offline and no row: one "Your Macs are offline", the empty state's.
/// - `asleep-rows`: every Mac offline with rows: the badge counts no offline row.
/// - `teammate`, `teammate-filter`: a teammate's Mac: no "Not connected" line, no Filter entry.
/// - `loading`, `loading-offline`: the first load's placeholder rows, with no caption over them.
/// - `home-kept`: Home's kept rows while the Mac's list comes: no "Updating…" capsule over them.
/// - `clip-*`: What's New's clip demo, as it moves: the list, the offline Mac's row waiting (the
///   badge stays), then an online Mac's (it rises into Needs You and the badge counts it).
final class SaidOnceCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    private static func demo(_ name: String) -> [String] { ["-cmux-mobile-demo", "retry-said-once-\(name)"] }

    @MainActor
    func testSaidOnceScreens() {
        let g = "I40 said once"
        capture([
            Scene(group: g, id: "list", args: Self.demo("list"), settle: 3.5) { app in
                C.wait(app.buttons["workspace.row.ws-cmux"], "ws-cmux row")
            },
            Scene(group: g, id: "asleep-empty", args: Self.demo("asleep-empty"), settle: 3.5) { app in
                C.wait(C.any(app, "workspaces.empty.asleep"), "the asleep empty state")
            },
            Scene(group: g, id: "asleep-rows", args: Self.demo("asleep-rows"), settle: 3.5) { app in
                // The first Mac's line: the MacBook Pro's is below the fold on a short screen (16e).
                C.wait(C.any(app, "workspaces.fold.mac-studio"), "the Mac Studio line")
            },
            Scene(group: g, id: "teammate", args: Self.demo("teammate"), settle: 3.5) { app in
                C.wait(app.buttons["workspace.row.ws-cmux"], "ws-cmux row")
            },
            Scene(group: g, id: "teammate-filter", args: Self.demo("teammate"), settle: 3.5) { app in
                C.steps([{ C.wait(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") },
                         { C.tap(C.any(app, "workspaces.filter"), "filter menu") }])
            },
            Scene(group: g, id: "loading", args: ["-cmux-mobile-demo", "retry-first-launch"], settle: 3),
            Scene(group: g, id: "loading-offline", args: ["-cmux-mobile-demo", "retry-first-launch-offline"], settle: 3),
            Scene(group: g, id: "home-kept", args: Self.demo("home-kept"), settle: 4),
            // The demo moves at about 4 s and 7 s after launch.
            Scene(group: g, id: "clip", args: Self.demo("clip"), settle: 0.5,
                  frames: [("clip-start", 2.5), ("clip-offline-waits", 5.5), ("clip-online-waits", 8.5)]),
        ])
    }
}
