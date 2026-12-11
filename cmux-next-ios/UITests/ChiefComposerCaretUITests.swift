import UIKit
import XCTest

/// Aziz, 2026-12-06, iPhone 17 Pro Max, iOS 26.4.2, dark, larger text: "there are a few occasions in
/// which the cursor for the text I'm writing in iMessage UI gets focused above the single line I'm
/// looking at outside visible bounds ... theres also a few occasions where the composer is a tad bit
/// underlapping the keyboard". His recording: a one-line draft in a field two lines tall, the caret's
/// bottom blinking at the field's top edge after a tap at the start, and after the keyboard went
/// down and came back the field sitting one line low, its bottom under the keyboard.
///
/// Each test drives Chief's composer with the real keyboard (mock sign-in, the mock Chief) and,
/// after every step, reads the app's probe (`-cmux-mobile-kbd-pin-trace`, `caretReading` in
/// KeyboardPinTrace): UIKit's caret against the text's visible region, the field's glass against the
/// keyboard's top, and the field's height against its laid-out lines. A step fails when the caret is
/// outside the visible region, the field overlaps the keyboard by more than 0.5 pt or does not sit
/// at its docked gap above it, or the field is taller or shorter than its lines. Every reading is
/// printed (`T58 STEP`) and attached.
final class ChiefComposerCaretUITests: XCTestCase {
    /// The field's bottom edge above a docked keyboard (ConversationKeyboardPinGeometry.dockedFieldGap).
    static let dockedGap: CGFloat = 16
    /// Aziz's draft: at xLarge text on a 440 pt iPhone it fills the line to within a few points.
    static let azizDraft = "the states of several menus get reset"

    /// The simulator's keyboard settings after setUp put them back to the stock set: what tearDown's
    /// reading must equal.
    private var keyboardsAtSetUp: [String] = []

    /// A simulator runs every later suite (and other agents' runs) after this one, so its keyboard
    /// settings go back to the stock set before each test and after it: QuickType on and only the
    /// stock keyboards. Not a `defer` in the test: an XCUITest error ends a test without running its
    /// defers, and setUp also undoes what an earlier run that ended early left behind.
    override func setUp() {
        continueAfterFailure = true
        let (now, stock, steps) = MainActor.assumeIsolated { () -> ([String], Bool, String) in
            let keyboards = SystemKeyboardSettings()
            let now = keyboards.resetToStock()
            let steps = keyboards.log.joined(separator: "; ")
            print("T58 NOTE setUp keyboards: \(steps)")
            return (now, SystemKeyboardSettings.isStock(now), steps)
        }
        keyboardsAtSetUp = now
        // A leftover the reset could not take out (another run's keyboard) fails here, before any test
        // runs on it, rather than being read as the "before" that tearDown compares with.
        XCTAssertTrue(stock, "setUp put the simulator's keyboards back to stock (QuickType on, English and Emoji): read \(now); \(steps)")
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
        let after = MainActor.assumeIsolated { () -> [String] in
            let keyboards = SystemKeyboardSettings()
            let after = keyboards.resetToStock()
            print("T58 NOTE tearDown keyboards: \(keyboards.log.joined(separator: "; "))")
            return after
        }
        XCTAssertFalse((after + keyboardsAtSetUp).contains { $0.hasPrefix("no ") },
                       "Settings read at setUp \(keyboardsAtSetUp) and tearDown \(after)")
        XCTAssertEqual(after, keyboardsAtSetUp, "the simulator's keyboard settings after the test are the ones before it")
        super.tearDown()
    }

    /// His steps, in his recording's order, at his text size, with his own draft. (This simulator's
    /// font wraps it a word earlier than his phone did, so its first line is not full here.)
    @MainActor func testAzizSequenceDark() { azizSequence(appearance: .dark, look: "dark", brim: false) }

    /// The same steps on a draft that fills the first line to its end at the keyboard's width, as his
    /// did: the composer is 16 pt narrower without the keyboard (28 pt side insets, not 20), so there
    /// the draft wraps to a second line, and with the keyboard back it fits on one again.
    @MainActor func testBrimLineSequenceDark() { azizSequence(appearance: .dark, look: "dark-brim", brim: true) }

    /// The full-line draft in light.
    @MainActor func testBrimLineSequenceLight() { azizSequence(appearance: .light, look: "light-brim", brim: true) }

    /// His recording's draft had an empty line under its text from the first frame (the field one
    /// line taller than the words, the caret ending the words' line): a full line, then a newline,
    /// the caret back before it. His steps from there, at his text size, dark.
    @MainActor
    func testTrailingNewlineSequenceDark() {
        let run = Run(test: self, look: "dark-newline", appearance: .dark, size: "UICTContentSizeCategoryXL")
        run.focus()
        run.fillLine("the states of several menus get ", then: "reset the menus once again", "draft fills the line")
        run.type("\n", "newline after the full line")
        run.tapLineEnd(1, "caret back before the newline")
        run.type("xjcjxcjx", "wrapped to two lines and the empty one")
        run.delete(8, "deleted back to one line and the empty one")
        run.type("\n", "return at the line end")
        run.delete(1, "return deleted")
        run.tapStart("tap at the start")
        run.tapStart("tap on the caret at the start (edit menu)")
        run.type("\n", "return at the start")
        run.settle(1.2, "a second after the return")
        run.type("ff", "typed after the return")
        run.delete(3, "deleted back to the start")
        run.tapStart("tap at the start again")
        run.tapStart("tap on the caret again (edit menu)")
        run.dismissKeyboard("keyboard down")
        run.focus("keyboard up from a tap on the field")
        run.tapStart("tap at the start after the keyboard came back")
        run.tapStart("tap on the caret after the keyboard came back (edit menu)")
        run.dismissKeyboard("keyboard down again")
        run.tapStart("keyboard up from a tap at the start")
        run.tapStart("tap on the caret (edit menu) with the keyboard back")
        run.clear()
        run.finish()
    }

    /// His recording from 7 s to 15 s, frame by frame: a full line and a trailing newline, a tap at
    /// the start, Return there (three lines), a tap on the empty first line, "ff" typed and deleted,
    /// a tap at the second line's start and Delete (two lines again, the caret at the start), then
    /// nothing. 2.3 s later his caret, untouched, came back from a blink 34 pt higher, only its
    /// bottom showing at the field's top edge; it happened again at 28.7 s the same way. Each wait
    /// here samples the caret every 0.1 s. Then the coordinator's variants: a tap on the caret (the
    /// edit menu), the keyboard back from dismissed, three lines with a trailing newline, and a
    /// scrolled draft.
    @MainActor
    func testCaretHoldsStillAtTheStartDark() {
        let run = Run(test: self, look: "dark-hold", appearance: .dark, size: "UICTContentSizeCategoryXL")
        run.focus()
        run.fillLine("the states of several menus get ", then: "reset the menus once again", "draft fills the line")
        run.type("\n", "trailing newline")
        run.tapLineStart(1, "tap at the start")
        run.type("\n", "return at the start (three lines)")
        run.tapLineStart(1, "tap on the empty first line")
        run.type("ff", "ff on the first line")
        run.delete(4, "ff deleted, two more at the start")
        run.tapLineStart(2, "tap at the second line's start")
        run.delete(1, "the leading newline deleted")
        run.delete(2, "two more at the start")
        run.watch(8, "untouched at the start")
        run.tapLineStart(1, "tap on the caret (edit menu)")
        run.watch(4, "edit menu up")
        run.dismissKeyboard("keyboard down")
        run.tapLineStart(1, "keyboard up from a tap at the start")
        run.watch(5, "keyboard back, untouched")
        run.tapLineStart(1, "tap on the caret with the keyboard back (edit menu)")
        run.watch(4, "edit menu with the keyboard back")
        run.clear()
        run.type("the states of several menus\nget reset\n", "three lines, a trailing newline")
        run.tapLineStart(1, "tap at the start of three lines")
        run.watch(5, "three lines, untouched")
        run.tapLineStart(1, "tap on the caret in three lines (edit menu)")
        run.watch(4, "three lines, edit menu up")
        run.clear()
        run.type((1...22).map { "line \($0)" }.joined(separator: "\n") + "\n", "a scrolled draft, a trailing newline")
        run.tapLineStart(1, "tap at the first visible line of a scrolled draft")
        run.watch(4, "scrolled, untouched")
        run.tapLineStart(1, "tap on the caret in a scrolled draft (edit menu)")
        run.watch(4, "scrolled, edit menu up")
        run.clear()
        run.finish()
    }

    /// Both of his caret jumps came 0.8 to 0.95 s before an edit menu, with no key and no other change
    /// on screen: a finger held on the caret. Holding the caret lifts it above the finger to be
    /// dragged, and a stationary hold ends in the edit menu. His caret stayed up there, blinking,
    /// until the keyboard went down. Holds of 0.6, 1.2 and 2 s on the caret at the start of a full
    /// line with a trailing newline, after the keyboard came back too, light and dark, then a hold
    /// that drags the caret a little; each followed by a sampled wait.
    @MainActor
    func testCaretComesBackAfterAHoldOnItDark() { holdSequence(appearance: .dark, look: "dark-press") }

    @MainActor
    func testCaretComesBackAfterAHoldOnItLight() { holdSequence(appearance: .light, look: "light-press") }

    @MainActor
    private func holdSequence(appearance: XCUIDevice.Appearance, look: String) {
        let run = Run(test: self, look: look, appearance: appearance, size: "UICTContentSizeCategoryXL")
        run.focus()
        run.fillLine("the states of several menus get ", then: "reset the menus once again", "draft fills the line")
        run.type("\n", "trailing newline")
        run.tapLineStart(1, "tap at the start")
        for seconds in [0.6, 1.2, 2.0] {
            run.holdOnCaret(seconds, "hold on the caret \(seconds) s")
            run.watch(4, "after a \(seconds) s hold")
        }
        run.dismissKeyboard("keyboard down")
        run.tapLineStart(1, "keyboard up from a tap at the start")
        run.holdOnCaret(1.2, "hold on the caret with the keyboard back")
        run.watch(4, "after the hold with the keyboard back")
        run.holdOnCaret(1.0, "hold on the caret and drag it right", dragBy: 60)
        run.watch(3, "after a drag")
        run.holdOnCaret(1.0, "hold on the caret and drag it back", dragBy: -80)
        run.watch(3, "after the drag back")
        run.holdOnCaret(1.2, "hold on the caret, a thumb's jiggle", dragBy: 3)
        run.watch(4, "after the jiggle")
        // Between his two jumps he moved the caret with the space bar (the keyboard as a trackpad).
        run.spaceBarTrackpad(by: 60, "space bar trackpad, right")
        run.watch(3, "after the trackpad")
        run.spaceBarTrackpad(by: -120, "space bar trackpad, back to the start")
        run.watch(3, "after the trackpad back")
        run.holdOnCaret(1.2, "hold on the caret after the trackpad")
        run.watch(4, "after the hold that followed the trackpad")
        run.clear()
        run.finish()
    }

    /// His keyboard, frame by frame at both jumps (14.63 s and 28.58 s): no QuickType bar (318 pt tall,
    /// its top 29 pt lower than a simulator's default) and a globe key (a second language keyboard).
    /// The rest of what was on screen: two lines, the first ending at the field's edge, then the
    /// trailing newline's empty line; the caret at the start; the field not scrolled; the keyboard
    /// up and still for seconds; no send, paste, rotation or emoji keyboard just before. This test
    /// turns QuickType off and adds a second keyboard in Settings (tearDown puts both back and checks
    /// them against setUp's reading), then puts the draft in that state
    /// and around it each condition that could differ: the keyboard still moving, after a send,
    /// after a paste, after a rotation, after the emoji keyboard, scrolled to the top and partway,
    /// a finger above the caret's line or sliding up from it, and his second jump's lead-up.
    /// Each ends with short holds on the caret (0.3 to 0.9 s: his edit menu came 0.8 to 0.95 s
    /// after the jump) and a sampled wait; the app's per-frame trace also gives the caret during
    /// each hold (`T58 HOLD`). Run on the iPhone 17 Pro Max, the iPhone 16 Plus and the iPhone Duo.
    @MainActor
    func testCaretUnderHisKeyboardDark() {
        let keyboards = SystemKeyboardSettings()
        keyboards.setPredictive(false)
        XCTAssertTrue(keyboards.addKeyboard(searching: "Arabic"),
                      "his second keyboard (a globe key) is on: \(keyboards.log.joined(separator: "; "))")
        let run = Run(test: self, look: "dark-his-kb", appearance: .dark, size: "UICTContentSizeCategoryXL")
        print("T58 NOTE dark-his-kb | settings: \(keyboards.log.joined(separator: "; "))")
        run.focus()
        run.hisDraft("his draft: a full line, a trailing newline, the caret at the start")
        run.watch(3, "his state, untouched")
        for seconds in [0.3, 0.5, 0.8, 0.95] {
            run.holdOnCaret(seconds, "hold on the caret \(seconds) s")
            run.watch(3, "after a \(seconds) s hold")
        }
        run.tapLineStart(1, "a tap on the caret (edit menu)")
        run.watch(3, "after a tap on the caret")

        // Where his finger may have landed: the video shows no touches, and his caret went to the
        // field's top edge. A hold above the caret's line (the field's top inset), on the field's
        // top edge, just above the field, and a hold on the caret that slides up to the edge and
        // past it.
        for place in FingerPlace.allCases {
            run.holdAt(place, 0.8, "a hold \(place.rawValue)")
            run.watch(3, "after a hold \(place.rawValue)")
            if !run.keyboard.exists { run.field.tap() }
            // A tap inside a selected word keeps it selected: first a tap away from it.
            run.tapLineEnd(1, "a tap at the line's end, away from any selection")
            run.tapLineStart(1, "the caret back at the start")
        }
        // His draft again, as it was at each jump (nothing selected, nothing typed over).
        run.clear()
        run.hisDraft("his draft again")

        // His first jump came 2.6 s after a Return typed at the start (8.6 s), two letters typed
        // and deleted, then a backspace that took the Return back (12.0 s): the field went from
        // three lines to two with the caret at the start.
        run.type("\n", "before his first jump: a Return at the start")
        run.type("ff", "before his first jump: two letters on the new line")
        run.delete(2, "before his first jump: the letters deleted")
        run.delete(1, "before his first jump: the Return taken back (three lines to two)")
        run.watch(2.6, "before his first jump: still")
        run.tapLineStart(1, "his first jump: a tap on the caret")
        run.watch(3, "after his first jump's tap")
        run.holdOnCaret(0.8, "his first jump: a hold on the caret")
        run.watch(3, "after his first jump's hold")

        // His second jump came after the keyboard went down (the draft wrapped at the narrower
        // field), a tap back in after the first word, a word selected by a double tap, the space
        // bar as a trackpad back to the start and 2.4 s still.
        run.dismissKeyboard("before his second jump: keyboard down")
        run.tapAfterFirstWord("before his second jump: a tap after the first word brings the keyboard back")
        run.doubleTapLastWord("before his second jump: a double tap on the line's last word")
        run.tapAfterFirstWord("before his second jump: a tap after the first word")
        run.spaceBarTrackpad(by: -120, "before his second jump: the space bar back to the start")
        run.watch(2.4, "before his second jump: still")
        run.tapLineStart(1, "his second jump: a tap on the caret")
        run.watch(3, "after his second jump's tap")
        run.holdOnCaret(0.8, "his second jump: a hold on the caret")
        run.watch(3, "after his second jump's hold")

        run.dismissKeyboard("keyboard down")
        run.holdWhileTheKeyboardComesUp("a tap at the start, then a hold while the keyboard is still moving")
        run.watch(3, "after a hold while the keyboard moved")

        let send = run.app.buttons["conversation.composer.send"]
        if send.exists && send.isHittable {
            send.tap()
            run.check("sent")
        } else {
            print("T58 NOTE dark-his-kb | no send button to tap")
        }
        run.clear()
        run.hisDraft("after a send: his draft again")
        run.holdOnCaret(0.8, "after a send: hold on the caret")
        run.watch(3, "after a send, after the hold")

        run.copyAll("his draft copied")
        run.clear()
        run.paste("pasted", fallback: "the states of several menus get reset the menus once again\n")
        run.tapLineStart(1, "after a paste: a tap at the start")
        run.holdOnCaret(0.8, "after a paste: hold on the caret")
        run.watch(3, "after a paste, after the hold")

        XCUIDevice.shared.orientation = .landscapeLeft
        run.check("landscape")
        XCUIDevice.shared.orientation = .portrait
        run.check("portrait again")
        if !run.keyboard.exists { run.field.tap() }
        run.tapLineStart(1, "after a rotation: a tap at the start")
        run.holdOnCaret(0.8, "after a rotation: hold on the caret")
        run.watch(3, "after a rotation, after the hold")

        run.emojiKeyboard("emoji keyboard")
        run.letterKeyboard("letters again")
        run.tapLineStart(1, "after the emoji keyboard: a tap at the start")
        run.holdOnCaret(0.8, "after the emoji keyboard: hold on the caret")
        run.watch(3, "after the emoji keyboard, after the hold")

        run.clear()
        run.type((1...22).map { "line \($0)" }.joined(separator: "\n") + "\n", "a scrolled draft, a trailing newline")
        run.scrollField(toTop: true, "scrolled to the top")
        run.tapLineStart(1, "scrolled to the top: a tap at the first line's start")
        run.holdOnCaret(0.8, "scrolled to the top: hold on the caret")
        run.watch(3, "scrolled to the top, after the hold")
        run.scrollField(toTop: false, "scrolled partway")
        run.tapLineStart(2, "scrolled partway: a tap at a line's start")
        run.holdOnCaret(0.8, "scrolled partway: hold on the caret")
        run.watch(3, "scrolled partway, after the hold")
        run.clear()
        run.finish()
    }

    @MainActor
    private func azizSequence(appearance: XCUIDevice.Appearance, look: String, brim: Bool) {
        let run = Run(test: self, look: look, appearance: appearance, size: "UICTContentSizeCategoryXL")
        run.focus()
        if brim {
            run.fillLine("the states of several menus get ", then: "reset the menus once again", "draft fills the line")
        } else {
            run.type(Self.azizDraft, "draft typed")
        }
        run.type("xjcjxcjx", "wrapped to two lines")
        run.delete(8, "deleted back to one line")
        run.type("\n", "return at the end")
        run.delete(1, "return deleted")
        run.type(" d", "space and d")
        run.delete(1, "d deleted, trailing space")
        run.delete(1, "trailing space deleted")
        run.tapStart("tap at the start")
        run.type("\n", "return at the start")
        run.settle(1.2, "a second after the return")
        run.type("ff", "typed after the return")
        run.delete(3, "deleted back")
        run.tapStart("tap at the start again")
        run.dismissKeyboard("keyboard down")
        run.focus("keyboard up from a tap on the field")
        run.tapStart("tap at the start after the keyboard came back")
        run.dismissKeyboard("keyboard down again")
        run.tapStart("keyboard up from a tap at the start")
        run.type("ff", "typed after the keyboard came back")
        run.delete(2, "deleted that")
        run.tapEnd("tap at the end")
        run.dismissKeyboard("keyboard down a third time")
        run.tapEnd("keyboard up from a tap at the end")
        run.clear()
        run.finish()
    }

    /// The other edits that change the field's lines or the keyboard: select all and delete, paste of
    /// several lines and delete, autocorrect at a line's end, a newline and Backspace, the emoji
    /// keyboard and back, and the field at its tallest.
    @MainActor
    func testEditPathsKeepCaretAndField() {
        let run = Run(test: self, look: "dark", appearance: .dark, size: "UICTContentSizeCategoryXL")
        run.focus()
        run.type(Self.azizDraft + " and more words wrap here", "two lines")
        run.selectAllAndDelete("select all, delete")
        let threeLines = "first pasted line\nsecond pasted line\nthird pasted line"
        UIPasteboard.general.string = threeLines
        run.paste("pasted three lines", fallback: threeLines)
        run.delete(60, "deleted the paste")
        run.type("the states of several menus get resett ", "autocorrect at the line end")
        run.type("\n", "newline")
        run.delete(1, "backspace over the newline")
        run.emojiKeyboard("emoji keyboard")
        run.letterKeyboard("letters again")
        run.type((1...18).map { "line \($0)" }.joined(separator: "\n"), "tallest field")
        run.delete(30, "back from the tallest")
        run.tapStart("tap at the start of a tall draft")
        run.clear()
        run.type("short", "short line")
        run.clear()
        run.finish()
    }

    /// Fifty rounds of random typing, wrapping, deleting, returns, taps, keyboard toggles, drafts of
    /// one to six lines, the field at its tallest and the emoji keyboard, light and dark and three
    /// text sizes in turn, each step checked as above (`T58_SEED`, `T58_ROUNDS` change them).
    @MainActor
    func testRandomTypingLoop() {
        var rng = SeededGenerator(seed: UInt64(ProcessInfo.processInfo.environment["T58_SEED"] ?? "") ?? 58)
        let looks: [(String, XCUIDevice.Appearance, String)] = [
            ("dark-xl", .dark, "UICTContentSizeCategoryXL"),
            ("light-large", .light, "UICTContentSizeCategoryL"),
            ("dark-xxl", .dark, "UICTContentSizeCategoryXXL"),
        ]
        let words = ["the", "states", "of", "several", "menus", "get", "reset", "xjcjx", "keyboard", "composer",
                     "caret", "a", "wrapping", "line", "visible", "bounds", "iMessage", "Chief"]
        let rounds = Int(ProcessInfo.processInfo.environment["T58_ROUNDS"] ?? "") ?? 50
        var index = 0
        for (look, appearance, size) in looks {
            let share = rounds / looks.count + (index < rounds % looks.count ? 1 : 0)
            index += 1
            let run = Run(test: self, look: look, appearance: appearance, size: size)
            run.focus()
            for round in 0..<share {
                let tag = "\(look) round \(round)"
                switch Int.random(in: 0..<13, using: &rng) {
                case 0...3:
                    let count = Int.random(in: 1...9, using: &rng)
                    let text = (0..<count).map { _ in words.randomElement(using: &rng)! }.joined(separator: " ")
                    run.type(text + (Bool.random(using: &rng) ? " " : ""), "\(tag): typed \(count) words")
                case 4, 5:
                    run.delete(Int.random(in: 1...24, using: &rng), "\(tag): deleted")
                case 6:
                    run.type("\n", "\(tag): return")
                case 7:
                    run.tapStart("\(tag): tap at the start")
                case 8:
                    run.dismissKeyboard("\(tag): keyboard down")
                    run.focus("\(tag): keyboard up")
                case 9:
                    run.tapEnd("\(tag): tap at the end")
                case 10:
                    // One to six short lines.
                    let count = Int.random(in: 1...6, using: &rng)
                    run.clear()
                    run.type((1...count).map { "line \($0) " + words.randomElement(using: &rng)! }.joined(separator: "\n"),
                             "\(tag): \(count) lines")
                case 11:
                    run.emojiKeyboard("\(tag): emoji keyboard")
                    run.letterKeyboard("\(tag): letters again")
                default:
                    // The field at its tallest (it scrolls inside), then back.
                    run.type("\n" + (1...20).map { "row \($0)" }.joined(separator: "\n"), "\(tag): tallest field")
                    run.delete(Int.random(in: 40...140, using: &rng), "\(tag): back from the tallest")
                }
            }
            run.clear()
            run.finish()
        }
    }
}

/// One launch of the mock Chief and the steps on its composer.
@MainActor
private final class Run {
    let test: XCTestCase
    let look: String
    let app: XCUIApplication
    let field: XCUIElement
    let probe: XCUIElement
    var steps: [String] = []
    var failures = 0
    /// This run switched to the emoji keyboard and not back.
    var onEmoji = false
    /// UIKit's keyboard placeholder can lag the switch from the emoji keyboard back to letters. On
    /// iOS 27.2 at XXL text it read a 407 pt keyboard (top 549 pt) while the screen and the keyboard
    /// notification had the letters' 347 pt one (top 609 pt): the 50-round loop, 2026-12-06. Until it
    /// agrees with the notified keyboard again, the field is judged against the notified one, and the
    /// screenshot must show the keyboard and the field where the notified keyboard and the probe put them.
    var placeholderMayLag = false
    /// The current lag's screenshot is attached (one per lag).
    var lagShotAttached = false

    init(test: XCTestCase, look: String, appearance: XCUIDevice.Appearance, size: String) {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = appearance
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open",
                                "-cmux-mobile-kbd-pin-trace", "-UIPreferredContentSizeCategoryName", size]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        self.test = test
        self.look = look
        self.app = app
        field = app.textViews["conversation.composer.text"]
        probe = app.staticTexts["debug.kbd-pin"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): Chief's composer\n\(app.debugDescription)")
        XCTAssertTrue(probe.waitForExistence(timeout: 10), "\(look): the keyboard pin probe")
        Thread.sleep(forTimeInterval: 2)
        // The window, the composer and the probe as launched: on the iPhone Duo's outer display
        // (466 pt wide) the composer was laid out above the window's top edge.
        // The readings so far, kept when an XCUITest error ends the test before finish().
        test.addTeardownBlock { @MainActor [weak self] in
            guard let self, !self.finished else { return }
            let readings = XCTAttachment(string: self.steps.joined(separator: "\n"))
            readings.name = "\(self.look)-readings-at-teardown.txt"
            readings.lifetime = .keepAlways
            self.test.add(readings)
        }
        let launched = "T58 NOTE \(look) | launched: window \(app.windows.firstMatch.frame) composer \(field.frame) "
            + "hittable \(field.isHittable) probe \(probe.value as? String ?? "-")"
        print(launched)
        // Kept even when a later XCUITest error ends the test before finish().
        let note = XCTAttachment(string: launched)
        note.name = "\(look)-launched.txt"
        note.lifetime = .keepAlways
        test.add(note)
    }

    var keyboard: XCUIElement { app.keyboards.firstMatch }

    func focus(_ name: String = "keyboard up") {
        if !keyboard.exists {
            field.tap()
            _ = keyboard.waitForExistence(timeout: 10)
        }
        // A draft kept from an earlier launch goes first.
        if steps.isEmpty, let value = field.value as? String, !value.isEmpty, value != "Message" {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count + 2))
        }
        check(name)
    }

    func type(_ text: String, _ name: String) {
        field.typeText(text)
        check(name)
    }

    func delete(_ count: Int, _ name: String) {
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count))
        check(name)
    }

    /// Types `start`, then `more` a character at a time until the first line wraps, and takes back the
    /// character that wrapped it: a draft whose first line ends within a character of the field's
    /// edge at the keyboard's width.
    func fillLine(_ start: String, then more: String, _ name: String) {
        field.typeText(start)
        if (stable(timeout: 3).lines ?? 1) > 1 {
            XCTFail("\(look): '\(start)' already wraps; no full line to make")
        } else {
            for character in more {
                field.typeText(String(character))
                if (stable(timeout: 2).lines ?? 1) > 1 {
                    field.typeText(XCUIKeyboardKey.delete.rawValue)
                    break
                }
            }
            // Then narrower letters, to end the line within a few points of the field's edge.
            for narrow in ["i", "l", "."] {
                field.typeText(narrow)
                if (stable(timeout: 2).lines ?? 1) > 1 { field.typeText(XCUIKeyboardKey.delete.rawValue) }
            }
        }
        check(name)
    }

    /// A tap at the end of line `line` (1 is the first) of the visible text.
    func tapLineEnd(_ line: Int, _ name: String) {
        let reading = stable()
        let pitch = (reading.lineHeight ?? 22) + (reading.leading ?? 0)
        let top = reading.visible?.0 ?? field.frame.minY
        let y = top + 10 + (CGFloat(line) - 0.5) * pitch
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: field.frame.maxX - 6, dy: y)).tap()
        check(name, menuWait: 1.0)
    }

    func settle(_ seconds: TimeInterval, _ name: String) {
        Thread.sleep(forTimeInterval: seconds)
        check(name)
    }

    /// A tap at the left end of line `line` (1 is the first) of the visible text.
    func tapLineStart(_ line: Int, _ name: String) {
        let reading = stable(timeout: 3)
        let pitch = (reading.lineHeight ?? 22) + (reading.leading ?? 0)
        let top = reading.visible?.0 ?? field.frame.minY
        let y = top + 10 + (CGFloat(line) - 0.5) * pitch
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: field.frame.minX + 3, dy: y)).tap()
        check(name, menuWait: 1.0)
    }

    /// His draft's state at both jumps: a line that ends at the field's edge, a trailing newline,
    /// the caret at the start.
    func hisDraft(_ name: String) {
        fillLine("the states of several menus get ", then: "reset the menus once again", name + ": the full line")
        type("\n", name + ": the trailing newline")
        tapLineStart(1, name)
    }

    /// The keyboard down, a tap at the start of the field, then at once a 0.8 s hold where the
    /// caret was: the hold lands while the keyboard (and the field on it) still moves.
    func holdWhileTheKeyboardComesUp(_ name: String) {
        let reading = stable(timeout: 3)
        let pitch = (reading.lineHeight ?? 22) + (reading.leading ?? 0)
        let top = reading.visible?.0 ?? field.frame.minY
        let point = CGVector(dx: field.frame.minX + 3, dy: top + 10 + 0.5 * pitch)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let t0 = traceTime()
        origin.withOffset(point).tap()
        origin.withOffset(point).press(forDuration: 0.8)
        let t1 = traceTime()
        check(name, menuWait: 1.0)
        reportHold(name, from: t0, to: t1)
    }

    /// Select All and Copy from the edit menu (the draft stays).
    func copyAll(_ name: String) {
        field.press(forDuration: 1.0)
        let all = app.menuItems["Select All"]
        if all.waitForExistence(timeout: 3) {
            all.tap()
            let copy = app.menuItems["Copy"]
            if copy.waitForExistence(timeout: 3) { copy.tap() } else { print("T58 NOTE \(look) | no Copy item") }
        } else {
            print("T58 NOTE \(look) | no Select All item")
        }
        check(name)
    }

    /// A swipe inside the field: down to its top, or up a few lines.
    func scrollField(toTop: Bool, _ name: String) {
        let frame = field.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let a = origin.withOffset(CGVector(dx: frame.midX - 40, dy: frame.minY + frame.height * 0.3))
        let b = origin.withOffset(CGVector(dx: frame.midX - 40, dy: frame.minY + frame.height * 0.7))
        if toTop {
            for _ in 0..<3 { a.press(forDuration: 0.05, thenDragTo: b, withVelocity: .fast, thenHoldForDuration: 0.1) }
        } else {
            b.press(forDuration: 0.05, thenDragTo: a, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        check(name, scrolledAway: true)
    }

    /// The probe's trace clock (`t=`), to find a stretch of the per-frame trace.
    func traceTime() -> Double { Double(read().values["t"] ?? "") ?? 0 }

    /// The per-frame trace's lines from `t0` to `t1` (the file's last few MB).
    func traceLines(from t0: Double, to t1: Double) -> [Reading] {
        let value = probe.value as? String ?? ""
        guard let file = value.split(separator: " ").first(where: { $0.hasPrefix("file=") })?.dropFirst(5),
              let handle = FileHandle(forReadingAtPath: String(file).replacingOccurrences(of: "%20", with: " ")) else { return [] }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: end > 4_000_000 ? end - 4_000_000 : 0)
        let text = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
        return text.split(separator: "\n").map { Reading(String($0)) }.filter { line in
            guard let t = Double(line.values["t"] ?? "") else { return false }
            return t >= t0 && t <= t1
        }
    }

    /// The caret as drawn and UIKit's caret rect on every frame of a hold and the second after it:
    /// whether the cursor lifted while the finger was down and whether it came back down.
    func reportHold(_ name: String, from t0: Double, to t1: Double) {
        let frames = traceLines(from: t0, to: t1 + 1.0)
        let during = frames.filter { (Double($0.values["t"] ?? "") ?? 0) <= t1 }
        let after = frames.filter { (Double($0.values["t"] ?? "") ?? 0) > t1 + 0.6 }
        func span(_ rows: [Reading], _ pick: (Reading) -> CGFloat?) -> String {
            let v = rows.compactMap(pick)
            return v.isEmpty ? "-" : String(format: "%.2f-%.2f", v.min()!, v.max()!)
        }
        let line = "T58 HOLD \(look) | \(name) | frames=\(during.count) drawnTops=\(span(during) { $0.drawnCaret?.top }) "
            + "rectTops=\(span(during) { $0.caretRect?.top }) visTop=\(span(during) { $0.visible?.0 }) "
            + "| after: drawnTops=\(span(after) { $0.drawnCaret?.top }) rectTops=\(span(after) { $0.caretRect?.top })"
        print(line)
        steps.append(line)
    }

    /// A finger held on the caret for `seconds` (where the probe draws it), then lifted; moved
    /// `dragBy` points along the line before lifting when given.
    func holdOnCaret(_ seconds: TimeInterval, _ name: String, dragBy: CGFloat = 0) {
        let reading = stable(timeout: 3)
        let t0 = traceTime()
        let caret = reading.numbers("cr") ?? reading.numbers("crm")
        let x = caret.flatMap { $0.count >= 3 ? $0[2] : nil } ?? field.frame.minX + 3
        let y = caret.map { ($0[0] + $0[1]) / 2 } ?? field.frame.midY
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let from = origin.withOffset(CGVector(dx: x + 1, dy: y))
        if dragBy == 0 {
            from.press(forDuration: seconds)
        } else {
            from.press(forDuration: seconds, thenDragTo: origin.withOffset(CGVector(dx: x + 1 + dragBy, dy: y)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        let t1 = traceTime()
        check(name, menuWait: 1.0)
        reportHold(name, from: t0, to: t1)
    }

    /// A 0.8 s hold at the caret's x somewhere above the caret's line, or on the caret sliding up.
    func holdAt(_ place: FingerPlace, _ seconds: TimeInterval, _ name: String) {
        let reading = stable(timeout: 3)
        let caret = reading.numbers("cr") ?? reading.numbers("crm")
        let x = (caret.flatMap { $0.count >= 3 ? $0[2] : nil } ?? field.frame.minX + 3) + 1
        let caretMid = caret.map { ($0[0] + $0[1]) / 2 } ?? field.frame.midY
        let textTop = reading.visible?.0 ?? field.frame.minY
        let edge = reading.numbers("cv")?.first ?? field.frame.minY - 4
        let origin = app.coordinate(withNormalizedOffset: .zero)
        func at(_ y: CGFloat) -> XCUICoordinate { origin.withOffset(CGVector(dx: x, dy: y)) }
        let t0 = traceTime()
        switch place {
        case .topInset: at(textTop + 3).press(forDuration: seconds)
        case .topEdge: at(edge + 1).press(forDuration: seconds)
        case .aboveField: at(edge - 6).press(forDuration: seconds)
        case .slideToEdge:
            at(caretMid).press(forDuration: seconds, thenDragTo: at(edge + 1), withVelocity: .slow, thenHoldForDuration: 0.3)
        case .slidePastField:
            at(caretMid).press(forDuration: seconds, thenDragTo: at(edge - 24), withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        let t1 = traceTime()
        check(name, menuWait: 1.0)
        reportHold(name, from: t0, to: t1)
    }

    /// A double tap near the right end of the first line: its last word selected.
    func doubleTapLastWord(_ name: String) {
        let reading = stable(timeout: 3)
        let pitch = (reading.lineHeight ?? 22) + (reading.leading ?? 0)
        let top = reading.visible?.0 ?? field.frame.minY
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: field.frame.maxX - 70, dy: top + 10 + 0.5 * pitch)).doubleTap()
        check(name, menuWait: 1.0)
    }

    /// A tap after the first line's first word ("the").
    func tapAfterFirstWord(_ name: String) {
        let reading = stable(timeout: 3)
        let pitch = (reading.lineHeight ?? 22) + (reading.leading ?? 0)
        let top = reading.visible?.0 ?? field.frame.minY
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: field.frame.minX + 34, dy: top + 10 + 0.5 * pitch)).tap()
        check(name, menuWait: 1.0)
    }

    /// The space bar held until the keyboard turns into a trackpad, then dragged `dx` points: the
    /// floating cursor moves the caret along the text.
    func spaceBarTrackpad(by dx: CGFloat, _ name: String) {
        let space = keyboard.keys["space"].exists ? keyboard.keys["space"] : keyboard.keys.matching(NSPredicate(format: "label ==[c] 'space'")).firstMatch
        guard space.exists else {
            print("T58 NOTE \(look) | no space key; keys: \(keyboard.keys.allElementsBoundByIndex.prefix(40).map(\.label))")
            check(name)
            return
        }
        let from = space.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 1.0, thenDragTo: from.withOffset(CGVector(dx: dx, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.4)
        check(name, menuWait: 0.8)
    }

    /// No input for `seconds`, the caret sampled every 0.1 s: his caret moved on its own, between
    /// two blinks, seconds after the last touch. Fails on the first sample whose caret is a point
    /// or more outside the visible text, then checks the step as usual.
    func watch(_ seconds: TimeInterval, _ name: String) {
        let deadline = Date().addingTimeInterval(seconds)
        var samples = 0
        var tops: [CGFloat] = []
        var bad: (Reading, TimeInterval)?
        let start = Date()
        while Date() < deadline {
            let r = read()
            samples += 1
            if let top = r.drawnCaret?.top { tops.append(top) }
            if bad == nil, r.focused, let visible = r.visible,
               [r.drawnCaret, r.caretRect].contains(where: { caret in
                   guard let caret else { return false }
                   return caret.top < visible.0 - 1 || caret.bottom > visible.1 + 1
               }) {
                bad = (r, Date().timeIntervalSince(start))
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.name = "\(look)-watch-\(name)"
                shot.lifetime = .keepAlways
                test.add(shot)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let span = tops.isEmpty ? "-" : String(format: "%.2f-%.2f", tops.min()!, tops.max()!)
        let line = "T58 WATCH \(look) | \(name) | \(bad == nil ? "ok" : "FAIL") | samples=\(samples) caretTops=\(span)"
            + (bad.map { String(format: " firstBadAt=%.1fs | %@", $0.1, $0.0.summary) } ?? "")
        print(line)
        steps.append(line)
        if let bad {
            failures += 1
            XCTFail("\(look) \(name): the caret left the visible text \(String(format: "%.1f", bad.1)) s into the wait\n\(bad.0.summary)")
        }
        check(name)
    }

    /// A tap at the left end of the first line, as Aziz's thumb put the caret before "the".
    func tapStart(_ name: String) {
        let reading = read()
        let line = reading.lineHeight ?? 22
        let top = reading.visible?.0 ?? field.frame.minY
        let point = CGPoint(x: field.frame.minX + 3, y: top + 10 + line / 2)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
        check(name, menuWait: 1.0)
    }

    /// A tap after the last line's end.
    func tapEnd(_ name: String) {
        tapAtEnd()
        check(name, menuWait: 1.0)
    }

    private func tapAtEnd() {
        let reading = read()
        let bottom = reading.visible?.1 ?? field.frame.maxY
        let frame = field.frame
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.maxX - 4, dy: bottom - 14)).tap()
    }

    /// A hold that lands on the transcript's last bubble, not on the composer, opens that bubble's
    /// menu (Reply, Copy, Translate): the menu takes the keyboard down and hides the composer from
    /// XCUITest. Not the composer's caret: noted, closed with a tap outside it, the keyboard back.
    /// Returns whether a menu was open.
    func closeBubbleMenu(_ name: String) -> Bool {
        let copy = app.buttons["conversation.menu.doc.on.doc"]
        guard copy.exists else { return false }
        print("T58 NOTE \(look) | \(name): the gesture opened a transcript bubble's menu, not the composer's; closed")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
        _ = copy.waitForNonExistence(timeout: 3)
        if !keyboard.exists, field.waitForExistence(timeout: 3) {
            field.tap()
            _ = keyboard.waitForExistence(timeout: 5)
        }
        return true
    }

    /// A drag down the transcript, as a person puts the keyboard away.
    func dismissKeyboard(_ name: String) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0)
        _ = keyboard.waitForNonExistence(timeout: 3)
        // The keyboard comes back with letters.
        onEmoji = false
        check(name)
    }

    func selectAllAndDelete(_ name: String) {
        field.press(forDuration: 1.0)
        let all = app.menuItems["Select All"]
        if all.waitForExistence(timeout: 3) {
            all.tap()
            field.typeText(XCUIKeyboardKey.delete.rawValue)
        } else {
            clear()
        }
        check(name)
    }

    /// The edit menu's Paste; with no Paste item (a second tap first), `fallback` typed in its place.
    /// Never reads the pasteboard from the test runner: text the app copied makes iOS 26.5 ask
    /// "CmuxMobileAppUITests-Runner would like to paste from cmux", and the runner, blocked on its
    /// own read, cannot answer it (a 26.5 run hung there).
    func paste(_ name: String, fallback: String) {
        field.tap()
        let item = app.menuItems["Paste"]
        if !item.waitForExistence(timeout: 4) {
            field.tap()
            _ = item.waitForExistence(timeout: 3)
        }
        if item.exists {
            item.tap()
        } else {
            print("T58 NOTE \(look) | no Paste item: typed in its place")
            field.typeText(fallback)
        }
        check(name)
    }

    /// The key that switches letters and emoji: labelled "Emoji" on both keyboards (on the emoji
    /// keyboard it shows "ABC").
    var emojiToggle: XCUIElement? {
        [keyboard.buttons["Emoji"], keyboard.keys["Emoji"], app.buttons["Emoji"],
         keyboard.buttons["Next keyboard"], app.buttons["Next keyboard"]].first { $0.exists && $0.isHittable }
    }

    /// The emoji keyboard, and one emoji typed from it.
    func emojiKeyboard(_ name: String) {
        if !onEmoji {
            if let key = emojiToggle {
                key.tap()
                onEmoji = true
            } else {
                print("T58 NOTE \(look) | no emoji key; keyboard buttons: \(keyboard.buttons.allElementsBoundByIndex.map(\.label))")
            }
        }
        check(name)
        let before = (field.value as? String)?.count ?? 0
        // A cell of the emoji grid when XCUITest reaches one (never a key with no frame).
        let cells = keyboard.cells
        if onEmoji, cells.count > 0 {
            let cell = cells.element(boundBy: min(3, cells.count - 1))
            if cell.isHittable { cell.tap() }
        }
        // The emoji keyboard's grid is not always reachable from XCUITest; the same character typed then.
        if (field.value as? String)?.count ?? 0 == before { field.typeText("😀") }
        check(name + ", one emoji")
    }

    func letterKeyboard(_ name: String) {
        if onEmoji {
            // "ABC", then the key labelled "Emoji" (it shows "ABC" on the emoji keyboard), and the globe
            // ("Next keyboard") last: with his second keyboard on, the globe goes on to Arabic, not back
            // to the letters.
            let abc = NSPredicate(format: "label IN {'ABC', 'abc'}")
            let globe = NSPredicate(format: "label IN {'Next keyboard', 'Next Keyboard'}")
            let candidates = [keyboard.buttons.matching(abc).firstMatch, keyboard.keys.matching(abc).firstMatch,
                              app.buttons.matching(abc).firstMatch,
                              keyboard.buttons["Emoji"], keyboard.keys["Emoji"], app.buttons["Emoji"],
                              keyboard.buttons.matching(globe).firstMatch, app.buttons.matching(globe).firstMatch]
            if let key = candidates.first(where: { $0.exists && $0.isHittable }) {
                key.tap()
                onEmoji = false
                placeholderMayLag = true
                lagShotAttached = false
            } else {
                print("T58 NOTE \(look) | no letters key; keyboard buttons: \(keyboard.buttons.allElementsBoundByIndex.map(\.label))")
            }
        }
        check(name)
    }

    /// The draft gone: the caret to its end, then Delete over all of it.
    /// In runs of at most 40 Deletes: one long run of a few hundred lost the Delete key on iOS 26.5
    /// (XCUITest's "failed to scroll to visible" on a key with no frame).
    func clear() {
        for _ in 0..<12 {
            if !keyboard.exists { field.tap(); _ = keyboard.waitForExistence(timeout: 5) }
            let count = (field.value as? String).map { $0 == "Message" ? 0 : $0.count } ?? 0
            guard count > 0 else { return }
            tapAtEnd()
            Thread.sleep(forTimeInterval: 0.6)
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: min(count + 2, 40)))
        }
    }

    /// finish() attached the readings.
    var finished = false

    func finish() {
        finished = true
        let attachment = XCTAttachment(string: steps.joined(separator: "\n"))
        attachment.name = "\(look)-readings.txt"
        attachment.lifetime = .keepAlways
        test.add(attachment)
        app.terminate()
    }

    // MARK: Reading and judging

    func read() -> Reading { Reading(probe.value as? String ?? "") }

    /// The probe once the caret, the field and the keyboard hold still for three reads in a row.
    func stable(timeout: TimeInterval = 6) -> Reading {
        let deadline = Date().addingTimeInterval(timeout)
        var last = read()
        var still = 0
        while Date() < deadline, still < 3 {
            Thread.sleep(forTimeInterval: 0.15)
            let now = read()
            still = now.geometry == last.geometry ? still + 1 : 0
            last = now
        }
        return last
    }

    /// While the placeholder lags: the screenshot's own keyboard top and field bottom, which must be
    /// the notified keyboard's top, the probe's field bottom and 16 pt apart. A composer that
    /// followed the stale placeholder, or a keyboard that is not where the notification put it,
    /// fails here.
    func screenAgrees(notifiedTop: CGFloat, reading r: Reading, lag: inout String) -> [String] {
        let shot = app.screenshot()
        if !lagShotAttached {
            lagShotAttached = true
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = "\(look)-\(steps.count + 1)-keyboard placeholder lag"
            attachment.lifetime = .keepAlways
            test.add(attachment)
        }
        guard let glass = r.glass, let edges = ScreenPixels(shot, pointWidth: app.frame.width)?.edges(keyboardTop: notifiedTop) else {
            return ["the screenshot could not be read for the keyboard's and the field's edges"]
        }
        lag += String(format: " scr=%.2f,%.2f", edges.keyboardTop, edges.fieldBottom)
        var problems: [String] = []
        if abs(edges.keyboardTop - notifiedTop) > 2 {
            problems.append(String(format: "on screen the keyboard's top is %.2f, not the notified %.2f", edges.keyboardTop, notifiedTop))
        }
        if abs(edges.fieldBottom - glass.1) > 2 {
            problems.append(String(format: "on screen the field's bottom is %.2f, not the probe's %.2f", edges.fieldBottom, glass.1))
        }
        let gap = edges.keyboardTop - edges.fieldBottom
        if abs(gap - ChiefComposerCaretUITests.dockedGap) > 2 {
            problems.append(String(format: "on screen the field's bottom is %.2f pt above the keyboard's top, not %.0f", gap, ChiefComposerCaretUITests.dockedGap))
        }
        return problems
    }

    /// `scrolledAway`: the finger just scrolled the field, so the caret may sit on a line scrolled
    /// out of view (UITextView keeps the selection where it was and clips the caret). There the
    /// caret must still be drawn where UIKit lays it out, but it may be outside the visible text.
    func check(_ name: String, menuWait: TimeInterval = 0.25, scrolledAway: Bool = false) {
        Thread.sleep(forTimeInterval: menuWait)
        let bubbleMenu = closeBubbleMenu(name)
        let r = stable()
        var problems: [String] = []
        var keyboardTop = r.keyboardTop
        var lag = bubbleMenu ? " bubbleMenuClosed" : ""
        if placeholderMayLag, let placeholder = r.keyboardTop, let notified = r.dockTop {
            if abs(placeholder - notified) > 1 {
                keyboardTop = notified
                lag = String(format: " kbLag=%.2f", placeholder)
                problems += screenAgrees(notifiedTop: notified, reading: r, lag: &lag)
            } else {
                placeholderMayLag = false
            }
        }
        if let visible = r.visible, r.focused {
            for (label, caret) in [("drawn caret", r.drawnCaret), ("caret rect", r.caretRect)] where !scrolledAway {
                guard let caret else { continue }
                // A caret clipped by a point or more is visibly wrong; sub-point rounding (a
                // scrolled field's 0.67 pt offset) is not.
                if caret.top < visible.0 - 1 || caret.bottom > visible.1 + 1 {
                    problems.append(String(format: "%@ %.2f-%.2f outside the visible text %.2f-%.2f (%.2f above, %.2f below)",
                                           label, caret.top, caret.bottom, visible.0, visible.1,
                                           max(0, visible.0 - caret.top), max(0, caret.bottom - visible.1)))
                }
            }
            if scrolledAway, let caret = r.drawnCaret, caret.top < visible.0 - 1 || caret.bottom > visible.1 + 1 {
                lag += " caretScrolledAway"
            }
            if let drawn = r.drawnCaret, let rect = r.caretRect, abs(drawn.top - rect.top) > 1.5 {
                problems.append(String(format: "drawn caret at %.2f, %.2f pt from UIKit's caret rect at %.2f", drawn.top, drawn.top - rect.top, rect.top))
            }
        }
        if let top = keyboardTop, r.docked, let glass = r.glass {
            let overlap = glass.1 - top
            if overlap > 0.5 {
                problems.append(String(format: "field bottom %.2f under the keyboard top %.2f by %.2f pt", glass.1, top, overlap))
            } else if abs(top - glass.1 - ChiefComposerCaretUITests.dockedGap) > 1 {
                problems.append(String(format: "field bottom %.2f is %.2f pt above the keyboard top %.2f, not %.0f",
                                       glass.1, top - glass.1, top, ChiefComposerCaretUITests.dockedGap))
            }
        }
        // The field's value only when XCUITest finds the field: on iOS 26.5 a query in this step once found no
        // text view at all ("No matches found"), which ended the test with no reading of why.
        let found = field.exists
        if !found { problems.append("XCUITest finds no composer text view") }
        let value = found ? field.value as? String : nil
        if let expected = r.expectedFieldHeight, let glass = r.glass, !r.scrolls, !r.emojiOnly(value) {
            let height = glass.1 - glass.0
            if abs(height - expected) > 1 {
                problems.append(String(format: "field %.2f pt tall for %d laid-out lines (%.2f expected)", height, r.lines ?? -1, expected))
            }
        }
        let verdict = problems.isEmpty ? "ok" : "FAIL " + problems.joined(separator: "; ")
        let line = "T58 STEP \(look) | \(name) | \(verdict) | \(r.summary)\(lag) at=\(String(format: "%.3f", Date().timeIntervalSince1970))"
        print(line)
        steps.append(line)
        if !problems.isEmpty {
            failures += 1
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "\(look)-\(steps.count)-\(name)"
            shot.lifetime = .keepAlways
            test.add(shot)
            // The readings so far: a later XCUITest error can end the test before finish().
            let readings = XCTAttachment(string: steps.joined(separator: "\n"))
            readings.name = "\(look)-readings-to-\(steps.count).txt"
            readings.lifetime = .keepAlways
            test.add(readings)
            XCTFail("\(look) \(name): \(problems.joined(separator: "; "))\n\(r.summary)")
        }
    }
}

/// Where a hold lands in `Run.holdAt`, relative to the caret on the first line.
private enum FingerPlace: String, CaseIterable {
    case topInset = "on the field's top inset, above the caret's line"
    case topEdge = "on the field's top edge"
    case aboveField = "just above the field"
    case slideToEdge = "on the caret, sliding up to the field's top edge"
    case slidePastField = "on the caret, sliding up past the field"
}

/// One frame of the probe.
private struct Reading {
    var values: [String: String] = [:]

    init(_ line: String) {
        for pair in line.split(separator: " ") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2, values[String(kv[0])] == nil { values[String(kv[0])] = String(kv[1]) }
        }
    }

    func numbers(_ key: String) -> [CGFloat]? {
        guard let raw = values[key], raw != "-" else { return nil }
        let parts = raw.split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) }
        return parts.isEmpty ? nil : parts
    }

    var keyboardTop: CGFloat? { numbers("kb")?.first }
    /// The composer's dock (`MobileKeyboardDock`): the notified keyboard's top.
    var dockTop: CGFloat? { numbers("dg")?.first }
    var docked: Bool {
        let width = values["win"]?.split(separator: "x").first.flatMap { Double($0) } ?? 0
        return Double(numbers("kbw")?.first ?? 0) >= width - 1
    }
    var focused: Bool { values["fr"] == "1" }
    /// UIKit's cursor view as drawn.
    var drawnCaret: (top: CGFloat, bottom: CGFloat)? {
        numbers("cr").flatMap { $0.count >= 2 ? ($0[0], $0[1]) : nil }
    }
    /// The caret rect UIKit gives for the selection's end.
    var caretRect: (top: CGFloat, bottom: CGFloat)? {
        numbers("crm").flatMap { $0.count >= 2 ? ($0[0], $0[1]) : nil }
    }
    var visible: (CGFloat, CGFloat)? { numbers("vis").flatMap { $0.count >= 2 ? ($0[0], $0[1]) : nil } }
    var glass: (CGFloat, CGFloat)? { numbers("gl").flatMap { $0.count >= 2 ? ($0[0], $0[1]) : nil } }
    var scrolls: Bool { values["tvs"] == "1" }
    var lines: Int? { values["ln"].flatMap { Int($0) } }
    var lineHeight: CGFloat? { numbers("lp")?.first }
    var leading: CGFloat? { numbers("lp").flatMap { $0.count >= 2 ? $0[1] : nil } }
    /// The field's height for its laid-out lines (ConversationComposerView: 10 pt above and below
    /// the text; later lines step by the line height plus the font's leading).
    var expectedFieldHeight: CGFloat? {
        guard let lines, let lp = numbers("lp"), lp.count >= 2 else { return nil }
        return lp[0] + 20 + CGFloat(max(1, lines) - 1) * (lp[0] + lp[1])
    }

    func emojiOnly(_ text: String?) -> Bool {
        guard let text, !text.isEmpty, text != "Message" else { return false }
        return text.unicodeScalars.allSatisfy { $0.properties.isEmojiPresentation || $0.properties.isEmoji && $0.value > 0x238C || $0.value == 0xFE0F || $0.value == 0x200D }
    }

    /// What must hold still before a step is judged (the cursor's blink left out).
    var geometry: [String] {
        let cursor = numbers("cr").map { Array($0.prefix(3)).map { String(format: "%.1f", $0) }.joined(separator: ",") } ?? "-"
        return [cursor] + ["crm", "vis", "gl", "kb", "sel", "tl", "ln", "tvo"].map { values[$0] ?? "-" }
    }

    var summary: String {
        ["kb", "kbw", "kbh", "fy", "fb", "fr", "cr", "crn", "crk", "crp", "crm", "vis", "gl", "cv", "cc", "ct", "tvo", "tvc", "tvh",
         "tvs", "sel", "tl", "ln", "lp", "dg", "kg"]
            .map { "\($0)=\(values[$0] ?? "-")" }.joined(separator: " ")
    }
}

/// The simulator's keyboard settings, changed in the Settings app (General > Keyboard), as on
/// Aziz's phone: no QuickType bar and a second language keyboard (a globe key). Best effort: what
/// happened is in `log`, printed by the test. The suite's setUp and tearDown put both back
/// (`resetToStock()`), so no later suite on the simulator inherits them.
@MainActor
private final class SystemKeyboardSettings {
    let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    var log: [String] = []

    private func openKeyboardPage() -> Bool {
        settings.terminate()
        settings.launchArguments += ZeroArm.arguments
        settings.launch()
        for (label, next) in [("General", "Keyboard"), ("Keyboard", "Keyboards")] {
            let row = settings.staticTexts[label].firstMatch
            var tries = 0
            while !(row.exists && row.isHittable), tries < 4 { settings.swipeUp(); tries += 1 }
            guard row.exists else { log.append("no \(label) row"); return false }
            row.tap()
            guard settings.staticTexts[next].firstMatch.waitForExistence(timeout: 5) else {
                log.append("no \(next) row after \(label)")
                settings.terminate()
                return false
            }
        }
        return true
    }

    /// The Predictive (QuickType) switch on the open Keyboard page set to `on`, its value read back
    /// once it has changed. Returns "Predictive on" or "off", or "Predictive -" when there is none.
    private func predictiveOnPage(_ on: Bool) -> String {
        let match = NSPredicate(format: "label CONTAINS[c] 'Predictive' AND NOT (label CONTAINS[c] 'Inline')")
        let toggle = settings.switches.matching(match).firstMatch
        var tries = 0
        while !(toggle.exists && toggle.isHittable), tries < 5 { settings.swipeUp(); tries += 1 }
        guard toggle.exists else {
            log.append("no Predictive switch; switches: \(settings.switches.allElementsBoundByIndex.map(\.label))")
            return "Predictive -"
        }
        let isOn = (toggle.value as? String) == "1"
        if isOn != on {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", on ? "1" : "0"), object: toggle)
            _ = XCTWaiter.wait(for: [changed], timeout: 3)
        }
        let after = (toggle.value as? String) == "1" ? "on" : "off"
        log.append("\(toggle.label) \(isOn ? "on" : "off") -> \(after)")
        return "Predictive \(after)"
    }

    /// From the open Keyboard page to its Keyboards list (scrolled back up to the row first). The row
    /// is found inside a cell: the page's own title is also "Keyboards", and a tap on the title does
    /// nothing (until 2026-12-09 every run tapped it, so no keyboard was ever added or read).
    private func showKeyboardsList() -> Bool {
        let inCell = settings.cells.staticTexts["Keyboards"].firstMatch
        var tries = 0
        while !(inCell.exists && inCell.isHittable), tries < 5 { settings.swipeDown(); tries += 1 }
        // Scrolled up first, then the fallback: a cell whose own label starts with the row's name.
        let row = inCell.exists ? inCell : settings.cells.matching(NSPredicate(format: "label BEGINSWITH 'Keyboards'")).firstMatch
        guard row.exists else { log.append("no Keyboards row"); return false }
        row.tap()
        guard addNewKeyboardRow(waiting: 5) != nil else { log.append("no Add New Keyboard row"); return false }
        return true
    }

    /// The Keyboards list's "Add New Keyboard" row, once it shows (nil when it does not within
    /// `timeout`). A cell: on iOS 27.2 its identifier is "AddNewKeyboard" and its title a Button,
    /// not a StaticText. Only the list has it as a cell; the add page has it as its title.
    private func addNewKeyboardRow(waiting timeout: TimeInterval) -> XCUIElement? {
        let add = NSPredicate(format: "identifier == 'AddNewKeyboard' OR label BEGINSWITH 'Add New Keyboard'")
        let own = settings.cells.matching(add).firstMatch
        if own.waitForExistence(timeout: timeout) { return own }
        let holding = settings.cells.containing(add).firstMatch
        return holding.exists ? holding : nil
    }

    /// Sets the Predictive (QuickType) switch. Returns it as it is after: "Predictive on" or "off",
    /// or "Predictive -" when Settings showed no switch.
    @discardableResult
    func setPredictive(_ on: Bool) -> String {
        guard openKeyboardPage() else { return "Predictive -" }
        let after = predictiveOnPage(on)
        settings.terminate()
        return after
    }

    /// Adds the first keyboard whose name starts with `language`, as a keyboard of its own (his phone's
    /// globe key). Returns whether the Keyboards list shows it after, beside English.
    @discardableResult
    func addKeyboard(searching language: String) -> Bool {
        guard openKeyboardPage() else { return false }
        guard showKeyboardsList(), let add = addNewKeyboardRow(waiting: 2) else { settings.terminate(); return false }
        let present = keyboardRows()
        if Self.hasOwn(language, in: present) {
            log.append("\(language) keyboard already there: \(present)"); settings.terminate(); return true
        }
        add.tap()
        let search = settings.searchFields.firstMatch
        if search.waitForExistence(timeout: 3) {
            search.tap()
            search.typeText(language)
        }
        let cell = settings.cells.containing(NSPredicate(format: "label BEGINSWITH %@", language)).firstMatch
        guard cell.waitForExistence(timeout: 5) else { log.append("no \(language) keyboard to add"); settings.terminate(); return false }
        cell.tap()
        // The language's own page comes next. iOS 27.2 offers "Add to English (US) Keyboard", checked,
        // which makes one bilingual "Arabic & English" keyboard (no globe key, still "Keyboards 2"), or
        // "Add New Keyboard", a keyboard of its own as on his phone. Other languages ask for a layout
        // here instead; the first is taken.
        let done = settings.buttons["Done"]
        if done.waitForExistence(timeout: 3) {
            // The page's own row, by its label or its text; the hittable one, should the list's row of
            // the same name show under the sheet.
            let ownChoice = NSPredicate(format: "label BEGINSWITH 'Add New Keyboard'")
            let choices = settings.cells.matching(ownChoice).allElementsBoundByIndex
                + settings.cells.containing(ownChoice).allElementsBoundByIndex
            if let own = choices.last(where: { $0.isHittable }) {
                own.tap()
            } else if settings.cells.count > 0 {
                settings.cells.element(boundBy: 0).tap()
            }
            // On iOS 27.2, "Add New Keyboard" then shows a Layout section ("Arabic – Standard", ...)
            // and Done stays disabled until a layout is picked: take the first.
            let layout = settings.cells.matching(NSPredicate(format: "label BEGINSWITH %@", "\(language) ")).firstMatch
            if layout.waitForExistence(timeout: 2), layout.isHittable {
                layout.tap()
                log.append("layout \(layout.label)")
            }
            // A choice that adds at once goes back to the list itself.
            if done.exists {
                let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: done)
                if XCTWaiter.wait(for: [enabled], timeout: 3) != .completed { log.append("Done stayed disabled") }
                if done.exists { done.tap() }
            }
        }
        // Back on the Keyboards list: the add sheet gone (its search page and the language's page, which
        // list the language too), then the list's title and its "Add New Keyboard" row.
        let sheetGone = settings.navigationBars[language].waitForNonExistence(timeout: 5)
            && settings.navigationBars["Add New Keyboard"].waitForNonExistence(timeout: 5)
            && settings.searchFields.firstMatch.waitForNonExistence(timeout: 5)
        let backOnList = sheetGone && addNewKeyboardRow(waiting: 5) != nil && settings.navigationBars["Keyboards"].exists
        let rows = backOnList ? keyboardRows() : []
        let added = Self.hasOwn(language, in: rows)
        log.append("added \(language): \(added), keyboards \(rows)")
        settings.terminate()
        return added
    }

    /// The keyboards a stock simulator lists. Any other one was added, by this suite or by a run
    /// that ended before it could take it out, and `resetToStock()` removes it.
    static let stockKeyboards = ["English", "Emoji"]

    /// Whether a `resetToStock()` reading is the stock set: QuickType on, English and Emoji only (no
    /// bilingual "X & English" keyboard in English's place).
    static func isStock(_ reading: [String]) -> Bool {
        guard reading.first == "Predictive on" else { return false }
        let rows = reading.dropFirst()
        return rows.count == stockKeyboards.count && !rows.contains { $0.contains("&") }
            && stockKeyboards.allSatisfy { stock in rows.contains { $0.hasPrefix(stock) } }
    }

    /// Whether the list's rows hold `language` as a keyboard of its own beside English (his phone's
    /// globe key), not one bilingual keyboard holding both.
    private static func hasOwn(_ language: String, in rows: [String]) -> Bool {
        rows.contains { $0.hasPrefix(language) && !$0.contains("&") }
            && rows.contains { $0.hasPrefix("English") && !$0.contains("&") }
    }

    /// The rows of General > Keyboard > Keyboards, in order, without "Add New Keyboard…". The list
    /// page must be open.
    private func keyboardRows() -> [String] {
        settings.cells.allElementsBoundByIndex.compactMap { cell -> String? in
            let text = cell.staticTexts.firstMatch
            let label = cell.label.isEmpty ? (text.exists ? text.label : "") : cell.label
            return label.isEmpty || label.hasPrefix("Add New Keyboard") || cell.identifier == "AddNewKeyboard" ? nil : label
        }
    }

    /// Removes one keyboard row from the open list: a swipe to its Delete button, or else Edit and the
    /// row's delete control.
    private func remove(_ name: String) {
        let named = NSPredicate(format: "label BEGINSWITH %@", name)
        func row() -> XCUIElement {
            let own = settings.cells.matching(named).firstMatch
            return own.exists ? own : settings.cells.containing(named).firstMatch
        }
        let cell = row()
        guard cell.exists else { log.append("no \(name) row to remove"); return }
        let delete = settings.buttons["Delete"]
        cell.swipeLeft()
        if delete.waitForExistence(timeout: 3) {
            delete.tap()
        } else {
            // No Delete from the swipe. A bilingual keyboard's row opens a page of its own (its two
            // languages) instead: back to the list first, then Edit there.
            if addNewKeyboardRow(waiting: 2) == nil {
                let back = settings.navigationBars.buttons["BackButton"]
                if back.exists { back.tap() }
                log.append("\(name) opened a page of its own; back on the list: \(addNewKeyboardRow(waiting: 3) != nil)")
            }
            let edit = settings.navigationBars.buttons["Edit"]
            if !row().exists {
                log.append("\(name): the swipe deleted it")
            } else if edit.waitForExistence(timeout: 3) {
                edit.tap()
                let short = name.components(separatedBy: ",").first ?? name
                let control = settings.buttons.matching(NSPredicate(
                    format: "(label BEGINSWITH 'Delete' OR label BEGINSWITH 'Remove') AND label CONTAINS %@", short)).firstMatch
                if control.waitForExistence(timeout: 3) { control.tap() }
                if delete.waitForExistence(timeout: 3) { delete.tap() }
                let done = settings.navigationBars.buttons["Done"]
                if done.waitForExistence(timeout: 3) { done.tap() }
            } else {
                log.append("no Delete or Edit for \(name)")
            }
        }
        let gone = row().waitForNonExistence(timeout: 8)
        log.append("removed \(name): \(gone)")
    }

    /// QuickType on and only the stock keyboards, in one visit to Settings. Returns the settings as
    /// they are after: the Predictive switch, then the keyboards in order, for the before-and-after
    /// check.
    @discardableResult
    func resetToStock() -> [String] {
        guard openKeyboardPage() else { return ["no Keyboard page"] }
        let quickType = predictiveOnPage(true)
        guard showKeyboardsList() else { settings.terminate(); return [quickType, "no Keyboards list"] }
        let found = keyboardRows()
        for name in found where !Self.stockKeyboards.contains(where: { name.hasPrefix($0) }) {
            remove(name)
        }
        let rows = keyboardRows()
        log.append("keyboards \(found) -> \(rows)")
        settings.terminate()
        return [quickType] + rows
    }
}

/// A screenshot's pixels, for the keyboard's and the field's edges as drawn.
private struct ScreenPixels {
    let width: Int
    let height: Int
    /// Pixels per point.
    let scale: CGFloat
    private let bytes: [UInt8]

    init?(_ screenshot: XCUIScreenshot, pointWidth: CGFloat) {
        guard let image = screenshot.image.cgImage, pointWidth > 0 else { return nil }
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.width = width
        self.height = height
        self.scale = CGFloat(width) / pointWidth
        self.bytes = bytes
    }

    /// Red, green and blue averaged at pixel column `x`, row `y` from the top.
    func level(_ x: Int, _ y: Int) -> Int {
        let i = (y * width + x) * 4
        return (Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2])) / 3
    }

    /// From row `y` up while each row is within 4 levels of the row under it and 24 of row `y`'s:
    /// the top row of the colour (or gentle gradient) row `y` is in.
    func runTop(x: Int, from y: Int) -> Int {
        let first = level(x, y)
        var y = y
        while y > 0 {
            let above = level(x, y - 1)
            if abs(above - level(x, y)) > 4 || abs(above - first) > 24 { break }
            y -= 1
        }
        return y
    }

    /// The keyboard's top edge and the field's bottom edge as drawn, in points. At 40, 50 and 60 %
    /// of the width (clear of the "+", the send button and the suggestion bar's dividers): the
    /// keyboard's fill from 4 pt under `keyboardTop` up to where it ends, then the gap above that up
    /// to where it ends (the field's edge). The middle reading of the three of each.
    /// Checked against frames of these runs: iOS 27.2 and 26.5, light and dark, within 1 pt.
    func edges(keyboardTop: CGFloat) -> (keyboardTop: CGFloat, fieldBottom: CGFloat)? {
        let start = Int((keyboardTop + 4) * scale)
        guard start > 0, start < height else { return nil }
        var tops: [CGFloat] = [], bottoms: [CGFloat] = []
        for fraction in [0.4, 0.5, 0.6] {
            let x = Int(Double(width) * fraction)
            let top = runTop(x: x, from: start)
            let gap = top - Int(4 * scale)
            guard gap > 0 else { return nil }
            tops.append(CGFloat(top) / scale)
            bottoms.append(CGFloat(runTop(x: x, from: gap)) / scale)
        }
        return (tops.sorted()[1], bottoms.sorted()[1])
    }
}

/// SplitMix64: the same steps for the same seed on every host.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
