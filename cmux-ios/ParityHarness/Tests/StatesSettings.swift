import Foundation
import XCTest

/// F. Settings.
extension Manifest {
    static let refSettingsArgs = refArgs + ["-cmux-mobile-tab", "settings"]
    static let newSettingsArgs = newArgs() + ["-cmux-tab", "settings"]

    static func refSettings(_ w: Walker) throws {
        try w.wait(w.any(id: "settings.devices"), "the row settings.devices", timeout: 30)
    }

    static func newSettings(_ w: Walker) throws {
        try w.wait(w.any(id: "settings.account"), "the row settings.account", timeout: 20)
    }

    static var settings: [StateDef] {
        [
            StateDef(
                id: "F1", title: "Settings: root, top",
                ref: .yes(Recipe(args: refSettingsArgs, env: refEnv, steps: refSettings)),
                new: .yes(Recipe(args: newSettingsArgs, steps: newSettings))
            ),
            StateDef(
                id: "F2", title: "Settings: root, bottom (scrolled to the end)",
                ref: .yes(Recipe(args: refSettingsArgs, env: refEnv, steps: { w in
                    try refSettings(w)
                    w.scrollToEnd(tries: 12)
                    try w.wait(w.any(id: "settings.logout"), "the row settings.logout", timeout: 5)
                })),
                new: .yes(Recipe(args: newSettingsArgs, steps: { w in
                    try newSettings(w)
                    w.scrollToEnd(tries: 12)
                    try w.wait(w.any(id: "settings.logout"), "the row settings.logout", timeout: 5)
                }))
            ),
            StateDef(
                id: "F3", title: "Settings: account",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-settings-page", "account"], env: refEnv, settle: 1.2, steps: { w in
                    try w.wait(w.app.navigationBars["Account"], "the navigation bar \"Account\"", timeout: 30)
                })),
                new: .yes(Recipe(args: newSettingsArgs + ["-cmux-settings", "account"], settle: 1.2, steps: { w in
                    try w.wait(w.app.navigationBars["Account"], "the navigation bar \"Account\"", timeout: 20)
                }))
            ),
            StateDef(
                id: "F4", title: "Settings: teams (reference: the active team's page)",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-settings-page", "team"], env: refEnv, settle: 1.2, steps: { w in
                    try w.wait(w.app.navigationBars.firstMatch, "the pushed page's navigation bar", timeout: 30)
                    w.pause(1.0)
                })),
                new: .yes(Recipe(args: newSettingsArgs + ["-cmux-settings", "teams"], settle: 1.2, steps: { w in
                    try w.wait(w.app.navigationBars["Teams"], "the navigation bar \"Teams\"", timeout: 20)
                }))
            ),
            StateDef(
                id: "F5", title: "Settings: devices",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-settings-page", "devices"], env: refEnv, settle: 1.2, steps: { w in
                    try w.wait(w.app.navigationBars["Devices"], "the navigation bar \"Devices\"", timeout: 30)
                })),
                new: .yes(Recipe(args: newArgs() + ["-cmux-open", "macs"], settle: 1.2, steps: { w in
                    try w.wait(w.app.navigationBars["Devices"], "the navigation bar \"Devices\"", timeout: 20)
                }))
            ),
            StateDef(
                id: "F6", title: "Settings: acknowledgements",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-settings-page", "acknowledgements"], env: refEnv, settle: 1.2, steps: { w in
                    try w.wait(w.app.navigationBars["Acknowledgements"], "the navigation bar \"Acknowledgements\"", timeout: 30)
                })),
                new: .yes(Recipe(args: newSettingsArgs, settle: 1.2, steps: { w in
                    try newSettings(w)
                    let row = w.any(id: "settings.acknowledgements")
                    try w.bringUp(row, "the row settings.acknowledgements", tries: 12)
                    try w.tap(row, "the row settings.acknowledgements")
                    try w.wait(w.app.navigationBars["Acknowledgements"], "the navigation bar \"Acknowledgements\"", timeout: 8)
                }))
            ),
            StateDef(
                id: "F7", title: "Settings: sign-out question",
                ref: .yes(Recipe(args: refSettingsArgs, env: refEnv, settle: 1.2, steps: { w in
                    try refSettings(w)
                    w.scrollToEnd(tries: 12)
                    try w.tap(w.any(id: "settings.logout"), "the row settings.logout", timeout: 5)
                    try w.wait(w.app.buttons["Cancel"], "the Cancel button of the question", timeout: 5)
                })),
                new: .yes(Recipe(args: newSettingsArgs, settle: 1.2, steps: { w in
                    try newSettings(w)
                    w.scrollToEnd(tries: 12)
                    try w.tap(w.any(id: "settings.logout"), "the row settings.logout", timeout: 5)
                    try w.wait(w.app.buttons["Cancel"], "the Cancel button of the question", timeout: 5)
                }))
            ),
            StateDef(
                id: "F8", title: "Settings: appearance tiles (scrolled until the tiles are in view)",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-demo", "settings-middle"], env: refEnv, settle: 2.5, steps: { w in
                    try w.wait(w.app.buttons["System"].firstMatch, "the appearance tile \"System\"", timeout: 30)
                })),
                new: .yes(Recipe(args: newSettingsArgs, settle: 1.0, steps: { w in
                    try newSettings(w)
                    try w.bringUp(w.any(id: "settings.appearance.system"), "the tile settings.appearance.system", tries: 6)
                }))
            ),
        ]
    }
}
