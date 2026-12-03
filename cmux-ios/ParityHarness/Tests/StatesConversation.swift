import Foundation
import XCTest

/// C. Conversation. Reference: the mock Chief (`-cmux-mobile-demo chief-open`, eight seeded
/// messages msg_local_1…8). Candidate: the first sample Chief (`-cmux-open chief`).
extension Manifest {
    static let refChiefArgs = refArgs + ["-cmux-mobile-demo", "chief-open"]
    static let newChiefArgs = newArgs() + ["-cmux-open", "chief"]

    static func refChief(_ w: Walker) throws {
        try w.wait(w.any(id: "conversation.message.msg_local_7"), "the message conversation.message.msg_local_7", timeout: 30)
        try w.wait(w.any(id: "conversation.composer.text"), "the composer (conversation.composer.text)")
    }

    static func newChief(_ w: Walker) throws {
        try w.wait(w.any(id: "conversation.composer.text"), "the composer (conversation.composer.text)", timeout: 30)
        try w.wait(w.any(idPrefix: "conversation.message.").firstMatch, "a message (conversation.message.*)", timeout: 20)
    }

    /// The Photos drawer by hand: plus, then the Photos row of the apps menu.
    static func photosDrawer(_ w: Walker) throws {
        try w.tap(w.any(id: "conversation.composer.plus"), "the plus button (conversation.composer.plus)")
        try w.tap(w.any(id: "conversation.apps.photo.on.rectangle"), "the Photos row of the apps menu", timeout: 5)
        try w.wait(w.any(id: "conversation.photoDrawer"), "the Photos drawer (conversation.photoDrawer)", timeout: 8)
    }

    static var conversation: [StateDef] {
        [
            StateDef(
                id: "C1", title: "Conversation: opened",
                ref: .yes(Recipe(args: refChiefArgs, env: refEnv, settle: 1.5, steps: refChief)),
                new: .yes(Recipe(args: newChiefArgs, settle: 1.5, steps: newChief))
            ),
            StateDef(
                id: "C2", title: "Conversation: keyboard up",
                ref: .yes(Recipe(args: refChiefArgs, env: refEnv, settle: 1.5, steps: { w in
                    try refChief(w)
                    try w.keyboard(on: w.any(id: "conversation.composer.text"), "the composer")
                })),
                new: .yes(Recipe(args: newChiefArgs, settle: 1.5, steps: { w in
                    try newChief(w)
                    try w.keyboard(on: w.any(id: "conversation.composer.text"), "the composer")
                }))
            ),
            StateDef(
                id: "C3", title: "Conversation: live reply (a turn in progress)",
                ref: .yes(Recipe(args: refChiefArgs + ["-cmux-mobile-chief-live"], env: refEnv, settle: 1.5, steps: { w in
                    try w.wait(w.any(id: "chief.live.bubble"), "the live bubble (chief.live.bubble)", timeout: 30)
                })),
                new: .yes(Recipe(args: newArgs(), settle: 1.5, steps: { w in
                    try w.tap(w.any(id: "home.pin.chief-1"), "the tile home.pin.chief-1 (a Chief seeded mid-turn)", timeout: 20)
                    try w.wait(w.any(id: "chief.live.bubble"), "the live bubble (chief.live.bubble)", timeout: 20)
                }))
            ),
            StateDef(
                id: "C4", title: "Conversation: tapback picker (long press on a message)",
                ref: .yes(Recipe(args: refChiefArgs, env: refEnv, settle: 1.5, steps: { w in
                    try refChief(w)
                    let bubble = try w.first(of: [w.any(id: "conversation.bubble.msg_local_6"), w.any(id: "conversation.message.msg_local_6")], "the message msg_local_6")
                    try w.longPress(bubble, "the message msg_local_6", seconds: 1.2)
                    try w.wait(w.any(id: "conversation.tapback.heart"), "the tapback conversation.tapback.heart", timeout: 5)
                })),
                new: .yes(Recipe(args: newChiefArgs, settle: 1.5, steps: { w in
                    try newChief(w)
                    let bubble = try w.first(of: [w.any(id: "conversation.bubble.m2997"), w.any(id: "conversation.message.m2997")], "the message m2997")
                    try w.longPress(bubble, "the message m2997", seconds: 1.2)
                    try w.wait(w.any(id: "conversation.tapback.heart"), "the tapback conversation.tapback.heart", timeout: 5)
                }))
            ),
            StateDef(
                id: "C5", title: "Conversation: loading (first history page not here yet)",
                ref: .yes(Recipe(args: refChiefArgs + ["-cmux-mobile-chief-slow-history"], env: refEnv, settle: 0.6, quick: true, steps: { w in
                    try w.wait(w.any(id: "conversation.initialLoading"), "the first-load spinner (conversation.initialLoading)", timeout: 20)
                })),
                new: .yes(Recipe(args: newArgs("slow") + ["-cmux-open", "chief"], settle: 0.6, quick: true, steps: { w in
                    try w.wait(w.any(id: "conversation.initialLoading"), "the first-load spinner (conversation.initialLoading)", timeout: 20)
                }))
            ),
            StateDef(
                id: "C6", title: "Conversation: offline / stale",
                ref: .yes(Recipe(args: refChiefArgs + ["-cmux-mobile-chief-stale-demo"], env: refEnv, settle: 5.0, steps: { w in
                    try w.wait(w.any(id: "conversation.composer.text"), "the composer (conversation.composer.text)", timeout: 30)
                })),
                new: .no("no sample Chief is away from its Mac: the fixture marks only chief-6 as away and only when it lives on a Mac, and chief-6 is a Cloud Chief (see NEEDS.md, N5). The view exists (chief.askCloudChief).")
            ),
            StateDef(
                id: "C7", title: "Conversation: photo attached (reference: a photo sent by the chief-parity script)",
                ref: .yes(Recipe(args: refArgs + ["-cmux-mobile-demo", "chief-parity"], env: refEnv, settle: 1.0, quick: true, steps: { w in
                    try w.wait(w.any(id: "conversation.message.msg_local_11"), "the photo message conversation.message.msg_local_11 (sent about 13 s into the script)", timeout: 40)
                })),
                new: .no("nothing attaches a photo on sample data: no launch argument, and the Photos drawer cannot be used (see C8 and NEEDS.md, N6).")
            ),
            StateDef(
                id: "C8", title: "Conversation: photos drawer",
                ref: .yes(Recipe(args: refChiefArgs, env: refEnv, settle: 1.5, host: [["privacy", "grant", "photos", "{bundle}"]], steps: { w in
                    try refChief(w)
                    try photosDrawer(w)
                })),
                new: .yes(Recipe(args: newChiefArgs, settle: 1.5, host: [["privacy", "grant", "photos", "{bundle}"]], steps: { w in
                    try newChief(w)
                    try photosDrawer(w)
                }))
            ),
            StateDef(
                id: "C9", title: "Conversation: info page",
                ref: .yes(Recipe(args: refChiefArgs, env: refEnv, settle: 1.2, steps: { w in
                    try refChief(w)
                    try w.tap(w.any(id: "conversation.header.name"), "the header name (conversation.header.name)")
                    try w.wait(w.any(id: "chief.settings"), "the info page (chief.settings)", timeout: 8)
                })),
                new: .yes(Recipe(args: newChiefArgs, settle: 1.2, steps: { w in
                    try newChief(w)
                    try w.tap(w.any(id: "conversation.header.name"), "the header name (conversation.header.name)")
                    try w.wait(w.any(id: "chief.settings"), "the info page (chief.settings)", timeout: 8)
                }))
            ),
            StateDef(
                id: "C10", title: "Conversation: page menu",
                ref: .yes(Recipe(args: refChiefArgs, env: refEnv, settle: 1.0, steps: { w in
                    try refChief(w)
                    try w.tap(w.any(id: "conversation.header.trailing"), "the More button (conversation.header.trailing)")
                    try w.wait(w.app.buttons["Zoom In"], "the menu item \"Zoom In\"", timeout: 5)
                })),
                new: .yes(Recipe(args: newChiefArgs, settle: 1.0, steps: { w in
                    try newChief(w)
                    try w.tap(w.any(id: "conversation.header.trailing"), "the More button (conversation.header.trailing)")
                    try w.wait(w.app.buttons["Zoom In"], "the menu item \"Zoom In\"", timeout: 5)
                }))
            ),
        ]
    }
}
