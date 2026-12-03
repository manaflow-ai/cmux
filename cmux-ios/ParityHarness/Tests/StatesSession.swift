import Foundation
import XCTest

extension Manifest {
    static let refSignedOutEnv = ["CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_CLEAR_AUTH": "1"]
    static let address = "someone@example.com"

    /// The code step with its "Resend in 0:NN" countdown over, so the same words are on both sides.
    static func codeStep(_ w: Walker) throws {
        try w.wait(w.app.staticTexts["Check your email"], "the title \"Check your email\"", timeout: 30)
        try w.wait(w.app.buttons["Resend code"], "the button \"Resend code\" (the 30 s countdown over)", timeout: 45)
    }

    static var session: [StateDef] {
        [
            StateDef(
                id: "A1", title: "Session: launch frame",
                ref: .yes(Recipe(args: ["-cmux-mobile-no-restore", "-cmux-mobile-intro-freeze", "-0.1"], env: refSignedOutEnv, settle: 1.0, steps: { w in
                    try w.wait(w.any(id: "welcome.wordmark"), "the wordmark element (welcome.wordmark)")
                })),
                new: .yes(Recipe(args: newArgs("signedOut") + ["-cmux-mobile-intro-freeze", "-0.1"], settle: 1.0, steps: { w in
                    try w.wait(w.any(id: "welcome.wordmark"), "the wordmark element (welcome.wordmark)")
                }))
            ),
            StateDef(
                id: "A2", title: "Session: welcome settled",
                ref: .yes(Recipe(args: ["-cmux-mobile-no-restore"], env: refSignedOutEnv, settle: 4.0, steps: { w in
                    try w.wait(w.app.buttons["Continue with email"], "the button \"Continue with email\"")
                })),
                new: .yes(Recipe(args: newArgs("signedOut"), settle: 4.0, steps: { w in
                    try w.wait(w.app.buttons["Continue with email"], "the button \"Continue with email\"")
                }))
            ),
            StateDef(
                id: "A3", title: "Session: email sheet, address",
                ref: .yes(Recipe(args: ["-cmux-mobile-no-restore"], env: refSignedOutEnv, settle: 1.2, steps: { w in
                    try w.tap(w.app.buttons["Continue with email"], "the button \"Continue with email\"")
                    try w.wait(w.app.staticTexts["What's your email?"], "the title \"What's your email?\"")
                    guard w.app.keyboards.firstMatch.waitForExistence(timeout: 8) else { throw StepError("the keyboard is not up on the email step") }
                })),
                new: .yes(Recipe(args: newArgs("signedOut"), settle: 1.2, steps: { w in
                    try w.tap(w.app.buttons["Continue with email"], "the button \"Continue with email\"")
                    try w.wait(w.app.staticTexts["What's your email?"], "the title \"What's your email?\"")
                    guard w.app.keyboards.firstMatch.waitForExistence(timeout: 8) else { throw StepError("the keyboard is not up on the email step") }
                }))
            ),
            StateDef(
                id: "A4", title: "Session: email code, empty",
                ref: .yes(Recipe(args: ["-cmux-mobile-email", address, "-cmux-mobile-no-restore"], env: refSignedOutEnv, steps: { w in
                    try codeStep(w)
                })),
                new: .yes(Recipe(args: newArgs("signedOut") + ["-cmux-email", "YES", "-cmux-email-code", address], steps: { w in
                    try codeStep(w)
                }))
            ),
            StateDef(
                id: "A5", title: "Session: code, wrong (after the shake)",
                ref: .yes(Recipe(args: ["-cmux-mobile-email", address, "-cmux-mobile-no-restore"], env: refSignedOutEnv, settle: 1.0, steps: { w in
                    try codeStep(w)
                    try w.keyboard(on: w.app.textFields["Code"].firstMatch, "the code field (label Code)")
                    w.type("000000")
                    try w.wait(w.any(labelContains: "Try again"), "the wrong-code line (a label containing \"Try again\")")
                })),
                new: .yes(Recipe(args: newArgs("signedOut") + ["-cmux-email", "YES", "-cmux-email-code", address], settle: 1.0, steps: { w in
                    try codeStep(w)
                    try w.keyboard(on: w.any(id: "email.code"), "the code field (email.code)")
                    w.type("000000")
                    try w.wait(w.any(id: "email.failure"), "the wrong-code line (email.failure)")
                }))
            ),
            StateDef(
                id: "A6", title: "Session: sign-in failed (reference: a line on Welcome, not an alert)",
                ref: .yes(Recipe(args: ["-cmux-mobile-no-restore", "-cmux-mobile-welcome-error"], env: refSignedOutEnv, settle: 4.0, steps: { w in
                    try w.wait(w.any(id: "welcome.error"), "the failure line (welcome.error)")
                })),
                new: .no("no launch argument makes the sample session's sign-in fail: FixtureSession.signInFailure is never set (see NEEDS.md, N3). The view exists (welcome.error).")
            ),
        ]
    }
}
