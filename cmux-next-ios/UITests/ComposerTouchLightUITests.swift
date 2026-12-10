import UIKit
import XCTest

/// The composer field lights under a finger, as interactive Liquid Glass does: the terminal's field,
/// Chief's and New Message's.
///
/// The terminal composer's field is interactive glass (`.regular.interactive()`), and on iOS 26 over a
/// dark backing, where it draws the one-line glass's look itself, a drawn light under the finger
/// (`ComposerTouchLight`, +17 at the touch as it lands, +11 held, gone 0.3 s after the lift) and a
/// 1.6 pt grow. Chief's and New Message's field (one `ConversationComposerView`) was glass that took no
/// touch (`interactive: false`), and the surface it draws on iOS 26 over dark had no light either:
/// under a finger it stayed as it was.
///
/// Each case focuses the field, then holds a finger on it for `hold` seconds while the test takes
/// screenshots (the hold is played through XCTest's runner session without waiting for it, see
/// `FieldHold`; XCUITest takes no screenshot while its own press runs), and once more after the lift.
/// It reads the field beside the finger, the field's left edge and the whole field in each frame
/// against the frame before the touch: the field must light (or grow) under the finger and not stay
/// lit after the lift. Where the field keeps the system's glass and it grows, Chief's placeholder, laid
/// over the glass, moves out with the text it stands for and is back in place after the lift.
/// Every frame and its numbers are attachments (`touch-SURFACE-LOOK-PHASE-MS`), for the PR's crops.
final class ComposerTouchLightUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// How long the finger stays down: a press, shorter than the half second after which the text
    /// view's long press lifts its loupe and moves the caret under the finger. That caret is a bright
    /// bar, and it read as light on the base build, which has none.
    static let hold: Double = 0.4
    /// How much the field beside the finger must brighten while held (luma, 0-255): the drawn light adds
    /// 11 there over a dark field (`ComposerFieldLook.touchHeld` of +17), 16 as it lands.
    static let minLift: Double = 4
    /// Or how far its edge must move out (pt): the interactive glass grows about 1.6 pt a side.
    static let minGrow: Double = 1
    /// Or how much the whole field must change (mean luma): the drawn light moves it 7 over dark, the
    /// system glass 13 to 21; a field that takes no touch moved at most 2 (its caret, the keyboard).
    static let minFieldChange: Double = 4
    /// After the lift the field is no brighter than it was by more than this (luma). It may be darker:
    /// the edit menu a press brings up can shade it.
    static let restDrift: Double = 2
    /// A held frame is one asked for at least this long after the hold was sent (s). A frame's time is
    /// when it was asked for; it is taken about 0.12 s later. The light shows in the frame asked for at
    /// 0.115 s (the terminal's, at the base), so the frames asked for earlier can be from before the
    /// finger lands and are left out.
    static let heldFrom: Double = 0.1
    /// The frames there must be while the finger is down: a screenshot takes about 0.12 s, so a 0.4 s
    /// press gets 4 or 5; fewer means the frames came too slowly to read the light.
    static let minHeldFrames = 2
    /// Where the field keeps the system's glass and it grows under the finger, its placeholder moves
    /// out with the text it stands for: at least this far (pt) toward the field's leading edge. The
    /// interactive glass moves the text view (and its caret) about 7.8 pt there (iOS 27.2); a placeholder
    /// left over the glass stayed where it was (0), the caret sliding off it.
    static let minPlaceholderShift: Double = 1
    /// After the lift the placeholder is back where it was, within this (pt).
    static let placeholderRestDrift: Double = 0.67

    // MARK: The terminal composer, the reference

    @MainActor func testTerminalFieldLightsDark() throws { try terminal(look: "dark", appearance: .dark) }
    @MainActor func testTerminalFieldLightsLight() throws { try terminal(look: "light", appearance: .light) }
    /// A colored dark Mac theme: the drawn look tinted by it (Catppuccin Frappé's slate).
    @MainActor func testTerminalFieldLightsDarkTheme() throws {
        try terminal(look: "catppuccin-frappe", appearance: .dark,
                     extra: ["-cmux-mobile-mock-mac-terminals", "pane", "-cmux-mobile-mock-mac-pane", "36x14",
                             "-cmux-mobile-mock-mac-theme", "#303446"])
    }
    /// A light Mac theme (Solarized Light's cream): the field keeps the system's glass.
    @MainActor func testTerminalFieldLightsLightTheme() throws {
        try terminal(look: "light-theme", appearance: .dark, darkBacking: false,
                     extra: ["-cmux-mobile-mock-mac-terminals", "pane", "-cmux-mobile-mock-mac-pane", "36x14",
                             "-cmux-mobile-mock-mac-theme", "light"])
    }

    // MARK: Chief and New Message

    @MainActor func testChiefFieldLightsDark() throws { try conversation(surface: "chief", look: "dark", appearance: .dark) }
    @MainActor func testChiefFieldLightsLight() throws { try conversation(surface: "chief", look: "light", appearance: .light) }
    @MainActor func testNewMessageFieldLightsDark() throws { try conversation(surface: "new-message", look: "dark", appearance: .dark) }
    @MainActor func testNewMessageFieldLightsLight() throws { try conversation(surface: "new-message", look: "light", appearance: .light) }

    @MainActor
    private func terminal(look: String, appearance: XCUIDevice.Appearance, darkBacking: Bool = true,
                          extra: [String] = []) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"] + extra
        app.launch()
        defer { app.terminate() }
        let field = app.textViews["terminal.composer.field"]
        let send = app.buttons["terminal.composer.send"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), "terminal \(look): the composer field\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 2)
        // A draft kept from an earlier launch goes with a send.
        if let value = field.value as? String, !value.isEmpty, field.frame.height > 45 {
            send.tap()
            Thread.sleep(forTimeInterval: 1.5)
        }
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "terminal \(look): the keyboard comes up")
        Thread.sleep(forTimeInterval: 1.5)
        // The field: from 14 pt left of the text view to 6 pt right of the send circle
        // (`TerminalComposer.fieldContainer`), the text view's height.
        let frame = field.frame, circle = send.frame
        let glass = CGRect(x: frame.minX - 14, y: frame.minY, width: circle.maxX + 6 - (frame.minX - 14), height: frame.height)
        try press(app, surface: "terminal", look: look, glass: glass, darkBacking: darkBacking)
    }

    @MainActor
    private func conversation(surface: String, look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let newMessage = surface == "new-message"
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", appearance == .light ? "light" : "dark",
                                "-cmux-mobile-demo", newMessage ? "new-message-many" : "chief-open"]
        app.launch()
        defer { app.terminate() }
        let field: XCUIElement
        if newMessage {
            app.passFirstRunSetup(appearTimeout: 6)
            XCTAssertTrue(app.openNewMessageFromChief(), "\(surface) \(look): New Message from the Chief tab's menu\n\(app.debugDescription)")
            field = app.inNewMessage(.textView, "conversation.composer.text")
        } else {
            field = app.textViews["conversation.composer.text"]
        }
        XCTAssertTrue(field.waitForExistence(timeout: 30), "\(surface) \(look): the message box\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 2)
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(surface) \(look): the keyboard comes up")
        if let value = field.value as? String, !value.isEmpty, field.frame.height > 45 {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
        }
        Thread.sleep(forTimeInterval: 1.5)
        // The field starts 16 pt left of the text view (`ConversationComposerView`'s `fieldTextInset`);
        // the send button sits in its last 46 pt once there is a draft.
        let frame = field.frame
        let glass = CGRect(x: frame.minX - 16, y: frame.minY, width: frame.width + 32, height: frame.height)
        // Chief's empty field shows its placeholder ("Message Chief") from the text view's leading edge;
        // New Message's shows none. The field itself ends the send button's width and 10 pt past the
        // text view (`ComposerBarGeometry.sendSize`), its microphone glyph 21 pt in from there.
        try press(app, surface: surface, look: look, glass: glass, darkBacking: appearance == .dark,
                  placeholderStart: newMessage ? nil : frame.minX, fieldTrailing: frame.maxX + 38 + 10)
    }

    // MARK: The press

    /// One frame's reading: the field beside the finger, its left edge, and the whole field against the
    /// frame before the touch.
    private struct Frame: Codable {
        var phase: String
        /// Seconds since the hold was sent.
        var t: Double
        /// Luma (0-255) of the field beside the finger: two 3 pt squares 30 pt to its left and right,
        /// clear of the caret (the light's 230 pt glow is within 1 of its center there).
        var nearFinger: Double
        /// Where the field's left edge is on its middle row (the steepest change in luma), in pt from
        /// where the field should be (negative: out).
        var edge: Double
        /// The mean luma change over the field, against the frame before the touch.
        var fieldDiff: Double
        /// How far the placeholder's text has moved from where it was before the touch (pt; negative:
        /// toward the leading edge), or nil where the field shows no placeholder.
        var placeholderShift: Double?
        /// Where the field's right edge is on its middle row, in pt from where the field should be
        /// (positive: out).
        var trailingEdge: Double = 0
        /// How far the microphone glyph (the field's last 40 pt) has moved from where it was before the
        /// touch (pt; positive: toward the trailing edge).
        var micShift: Double = 0
    }

    /// `darkBacking`: the field sits on a dark backing (a dark Mac theme, or the conversation in dark
    /// mode), where on iOS 26 it draws its own surface (`ComposerFieldLook.current`).
    @MainActor
    private func press(_ app: XCUIApplication, surface: String, look: String, glass: CGRect, darkBacking: Bool,
                       placeholderStart: CGFloat? = nil, fieldTrailing: CGFloat? = nil) throws {
        let window = app.windows.firstMatch.frame
        // Right of the placeholder and the caret, left of the send button.
        let finger = CGPoint(x: glass.minX + glass.width * 0.62, y: glass.midY)
        let name = "touch-\(surface)-\(look)"
        guard let rest = shoot(name, "0-rest", t: 0, window: window, glass: glass, finger: finger, placeholderStart: placeholderStart, fieldTrailing: fieldTrailing, reference: nil) else {
            XCTFail("\(name): no frame before the touch"); return
        }
        var frames: [Frame] = [rest.frame]
        let sent = Date()
        guard let hold = FieldHold.start(at: finger, lead: 0.3, hold: Self.hold) else {
            XCTFail("\(name): this XCTest has no runner session to play a touch without waiting for it"); return
        }
        // While the finger is down: as many frames as fit, each named by its time.
        while !hold.isDone, Date().timeIntervalSince(sent) < 8 {
            let t = Date().timeIntervalSince(sent)
            if let shot = shoot(name, String(format: "1-held-%04.0f", t * 1000), t: t, window: window, glass: glass,
                                finger: finger, placeholderStart: placeholderStart, fieldTrailing: fieldTrailing, reference: rest.pixels) {
                frames.append(shot.frame)
            }
        }
        XCTAssertTrue(hold.isDone, "\(name): the hold never ended")
        let lifted = Date().timeIntervalSince(sent)
        Thread.sleep(forTimeInterval: 0.1)
        if let shot = shoot(name, "2-lifting", t: Date().timeIntervalSince(sent), window: window, glass: glass,
                            finger: finger, placeholderStart: placeholderStart, fieldTrailing: fieldTrailing, reference: rest.pixels) {
            frames.append(shot.frame)
        }
        Thread.sleep(forTimeInterval: 0.9)
        let after = shoot(name, "3-after", t: Date().timeIntervalSince(sent), window: window, glass: glass,
                          finger: finger, placeholderStart: placeholderStart, fieldTrailing: fieldTrailing, reference: rest.pixels)
        if let after { frames.append(after.frame) }
        // A drawn surface (iOS 26 over a dark backing) must show the light itself beside the finger, and
        // grow unless Reduce Motion is on: the grow alone would pass with no light drawn. Where the field
        // keeps the system's glass, the glass lights and grows its own way, and any reading will do.
        let drawn: Bool
        if #available(iOS 27.0, *) { drawn = false } else { drawn = darkBacking }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled

        // While held: the frames asked for from `heldFrom` until the hold was played out. The runner plays
        // the touch about 0.1 s after it is sent (the terminal's light shows from the frame asked for at
        // 0.115 s); a frame asked for before that is taken before the finger lands.
        let held = frames.filter { $0.phase.hasPrefix("1-held") && $0.t >= Self.heldFrom }
        let lift = held.map { $0.nearFinger - rest.frame.nearFinger }.max() ?? 0
        let grow = held.map { rest.frame.edge - $0.edge }.max() ?? 0
        let change = held.map(\.fieldDiff).max() ?? 0
        // The placeholder where the field stood out most: the held frame whose edge moved out furthest.
        let widest = held.max { (rest.frame.edge - $0.edge) < (rest.frame.edge - $1.edge) }
        let placeholderShift = widest?.placeholderShift
        // The microphone where the field's right edge stood out most.
        let trailingGrow = held.map { $0.trailingEdge - rest.frame.trailingEdge }.max() ?? 0
        let widestTrailing = held.max { ($0.trailingEdge - rest.frame.trailingEdge) < ($1.trailingEdge - rest.frame.trailingEdge) }
        let micShift = widestTrailing?.micShift ?? 0
        let summary = String(format: "%@ rest=%.1f lift=%.1f grow=%.2f change=%.1f held-frames=%d after=%.1f lifted=%.2f drawn=%d reduce-motion=%d",
                             name, rest.frame.nearFinger, lift, grow, change, held.count, after?.frame.nearFinger ?? -1, lifted,
                             drawn ? 1 : 0, reduceMotion ? 1 : 0)
        let placeholderNote = (placeholderShift.map { String(format: " placeholder-shift=%.2f after=%.2f", $0, after?.frame.placeholderShift ?? .nan) } ?? "")
            + String(format: " trailing-grow=%.2f mic-shift=%.2f after=%.2f", trailingGrow, micShift, after?.frame.micShift ?? .nan)
        print("CMUX_TOUCH_LIGHT \(summary)\(placeholderNote)")
        let note = XCTAttachment(string: summary + "\n" + frames.map {
            String(format: "%@ t=%.3f nearFinger=%.1f edge=%.2f trailingEdge=%.2f fieldDiff=%.2f micShift=%.2f",
                   $0.phase, $0.t, $0.nearFinger, $0.edge, $0.trailingEdge, $0.fieldDiff, $0.micShift)
        }.joined(separator: "\n"))
        note.name = "\(name)-numbers"
        note.lifetime = .keepAlways
        add(note)
        if let json = try? JSONEncoder().encode(frames) {
            let data = XCTAttachment(data: json, uniformTypeIdentifier: "public.json")
            data.name = "\(name)-frames.json"
            data.lifetime = .keepAlways
            add(data)
        }
        guard held.count >= Self.minHeldFrames else {
            XCTFail("\(name): \(held.count) frames while the finger was down, want \(Self.minHeldFrames): the screenshots came too slowly, or the hold was played out early (lifted \(String(format: "%.2f", lifted)) s after it was sent) (\(summary))")
            return
        }
        if drawn {
            XCTAssertGreaterThanOrEqual(lift, Self.minLift,
                                        "\(name): the drawn field shows no light beside the finger: +\(Int(lift)) (\(summary))")
            if !reduceMotion {
                XCTAssertGreaterThanOrEqual(grow, Self.minGrow,
                                            "\(name): the drawn field does not grow under the finger: edge out \(String(format: "%.2f", grow)) pt (\(summary))")
            }
        } else {
            // The glass moves its own content (the text view, its caret) as it grows; the placeholder,
            // laid over the glass, has to go with it.
            // iOS 27's interactive glass grows under the finger (about 7.8 pt out on 27.2): a reading
            // that misses it would skip the placeholder's check, so it fails instead.
            if placeholderShift != nil, !reduceMotion, ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
                XCTAssertGreaterThanOrEqual(grow, Self.minGrow,
                                            "\(name): the field's glass does not grow under the finger: edge out \(String(format: "%.2f", grow)) pt (\(summary))")
            }
            // The microphone, laid over the glass as the placeholder is, goes out with its trailing edge.
            if fieldTrailing != nil, !reduceMotion, ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
                XCTAssertGreaterThanOrEqual(trailingGrow, Self.minGrow,
                                            "\(name): the field's right edge does not go out under the finger: \(String(format: "%.2f", trailingGrow)) pt (\(summary))")
                XCTAssertGreaterThanOrEqual(micShift, Self.minPlaceholderShift,
                                            "\(name): the field's right edge went out \(String(format: "%.2f", trailingGrow)) pt under the finger but its microphone moved \(String(format: "%.2f", micShift)) pt (\(summary))")
            }
            if let placeholderShift, grow >= Self.minGrow {
                XCTAssertLessThanOrEqual(placeholderShift, -Self.minPlaceholderShift,
                                         "\(name): the field grew \(String(format: "%.2f", grow)) pt under the finger but its placeholder moved \(String(format: "%.2f", placeholderShift)) pt: it stays behind the text it stands for (\(summary))")
            }
            XCTAssertTrue(lift >= Self.minLift || grow >= Self.minGrow || change >= Self.minFieldChange,
                          "\(name): the field does not light under the finger: +\(Int(lift)) beside the finger, edge out \(String(format: "%.2f", grow)) pt, field changed \(String(format: "%.1f", change)) (\(summary))")
        }
        guard let after else {
            XCTFail("\(name): no frame after the lift (\(summary))"); return
        }
        XCTAssertLessThanOrEqual(after.frame.nearFinger - rest.frame.nearFinger, Self.restDrift,
                                 "\(name): the light stays after the lift (\(summary))")
        XCTAssertLessThanOrEqual(abs(after.frame.micShift), Self.placeholderRestDrift,
                                 "\(name): the microphone is \(String(format: "%.2f", after.frame.micShift)) pt from its place after the lift (\(summary))")
        if let shift = after.frame.placeholderShift {
            XCTAssertLessThanOrEqual(abs(shift), Self.placeholderRestDrift,
                                     "\(name): the placeholder is \(String(format: "%.2f", shift)) pt from its place after the lift (\(summary))")
        }
    }

    /// A frame of the screen now, attached as `NAME-PHASE`, and its reading.
    @MainActor
    private func shoot(_ name: String, _ phase: String, t: Double, window: CGRect, glass: CGRect, finger: CGPoint,
                       placeholderStart: CGFloat? = nil, fieldTrailing: CGFloat? = nil, reference: TouchPixels?) -> (frame: Frame, pixels: TouchPixels)? {
        let screen = XCUIScreen.main.screenshot()
        let shot = XCTAttachment(screenshot: screen)
        shot.name = "\(name)-\(phase)"
        shot.lifetime = .keepAlways
        add(shot)
        guard let pixels = TouchPixels(screen.image), window.width > 0 else { return nil }
        let scale = Double(pixels.width) / window.width
        func luma(_ x: CGFloat, _ y: CGFloat) -> Double { pixels.luma(Int(Double(x) * scale), Int(Double(y) * scale)) }
        // A 3 pt square 30 pt either side of the finger.
        var sum = 0.0, count = 0.0
        for side in [CGFloat(-30), 30] {
            for dx in stride(from: CGFloat(-1.5), through: 1.5, by: 0.5) {
                for dy in stride(from: CGFloat(-1.5), through: 1.5, by: 0.5) {
                    sum += luma(finger.x + side + dx, finger.y + dy)
                    count += 1
                }
            }
        }
        // The left edge on the field's middle row: the steepest change in luma from 6 pt out to 4 pt in
        // (over a light page the field is as bright as the page; its rim and shadow still change).
        let step = 1 / CGFloat(scale)
        var edge: CGFloat = 0, steepest = -1.0
        for offset in stride(from: CGFloat(-6), through: 4, by: step) {
            let value = abs(luma(glass.minX + offset + step, glass.midY) - luma(glass.minX + offset - step, glass.midY))
            if value > steepest { steepest = value; edge = offset }
        }
        // The field's right edge (where it ends, not the text view): the steepest change from 4 pt in to
        // 10 pt out, past a 7.8 pt grow.
        var trailing: CGFloat = 0
        if let fieldTrailing {
            steepest = -1
            for offset in stride(from: CGFloat(-4), through: 10, by: step) {
                let value = abs(luma(fieldTrailing + offset + step, glass.midY) - luma(fieldTrailing + offset - step, glass.midY))
                if value > steepest { steepest = value; trailing = offset }
            }
        }
        var diff = 0.0, samples = 0.0
        if let reference {
            for x in stride(from: glass.minX + 2, through: glass.maxX - 2, by: 2) {
                for y in stride(from: glass.minY + 2, through: glass.maxY - 2, by: 2) {
                    let px = Int(Double(x) * scale), py = Int(Double(y) * scale)
                    diff += abs(pixels.luma(px, py) - reference.luma(px, py))
                    samples += 1
                }
            }
        }
        var placeholderShift: Double?
        if let placeholderStart {
            placeholderShift = reference.map {
                TouchPixels.textShift(from: $0, to: pixels, x: placeholderStart, y: glass.midY, scale: CGFloat(scale))
            } ?? 0
        }
        // The microphone glyph, centered 21 pt in from the field's end: 36 to 6 pt in, clear of the rim,
        // found from 4 pt in to 10 pt out.
        var micShift = 0.0
        if let fieldTrailing, let reference {
            micShift = TouchPixels.textShift(from: reference, to: pixels, x: fieldTrailing - 36, y: glass.midY, scale: CGFloat(scale),
                                             span: 30, search: -4 ... 10)
        }
        return (Frame(phase: phase, t: t, nearFinger: sum / count, edge: Double(edge), fieldDiff: samples > 0 ? diff / samples : 0,
                      placeholderShift: placeholderShift, trailingEdge: Double(trailing), micShift: micShift), pixels)
    }
}

/// A finger held on the screen through XCTest's runner session (`XCTRunnerDaemonSession`'s
/// `synthesizeEvent:completion:`, which `XCSynthesizedEventRecord.synthesizeWithError:` calls and then
/// waits on), so the test can take screenshots while it is down. The record and its touch path are
/// XCTest's own event classes (`AzizFlings.Kit`).
@MainActor
final class FieldHold {
    private let done = FieldHoldDone()
    var isDone: Bool { done.isDone }

    private init() {}

    /// A touch at `point` (screen points) `lead` seconds into the record, held `hold` seconds, then
    /// lifted; nil when this XCTest cannot play it without waiting.
    static func start(at point: CGPoint, lead: Double, hold: Double) -> FieldHold? {
        guard let kit = AzizFlings.Kit(), let record = kit.record(), let path = kit.path(at: point, offset: lead),
              let sessionClass = NSClassFromString("XCTRunnerDaemonSession") else { return nil }
        let sharedSelector = NSSelectorFromString("sharedSession")
        guard let shared = class_getClassMethod(sessionClass, sharedSelector) else { return nil }
        typealias Shared = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        guard let session = unsafeBitCast(method_getImplementation(shared), to: Shared.self)(sessionClass, sharedSelector)?
            .takeUnretainedValue() else { return nil }
        let synthesize = NSSelectorFromString("synthesizeEvent:completion:")
        guard session.responds(to: synthesize), let sessionType = object_getClass(session),
              let imp = class_getMethodImplementation(sessionType, synthesize) else { return nil }
        // Moves in place every 1/30 s keep the touch alive, then the lift. The last move comes before
        // the lift: a path takes no event at an offset before its last one, and lead + hold * n / n can
        // round above lead + hold (0.3 + 0.4 did).
        let steps = max(1, Int(hold * 30))
        for step in 1..<steps {
            kit.move(path, to: point, at: lead + hold * Double(step) / Double(steps))
        }
        unsafeBitCast(kit.liftIMP, to: AzizFlings.Kit.Offset.self)(path, NSSelectorFromString("liftUpAtOffset:"), lead + hold)
        kit.add(path, to: record)
        let held = FieldHold()
        typealias Synthesize = @convention(c) (AnyObject, Selector, AnyObject, @convention(block) (ObjCBool, NSError?) -> Void) -> Void
        unsafeBitCast(imp, to: Synthesize.self)(session, synthesize, record, held.done.completion())
        return held
    }
}

/// Set once the runner session has played the hold, from whichever queue it answers on.
private final class FieldHoldDone: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isDone: Bool { lock.withLock { value } }

    /// The session's completion: made here, outside the main actor, since the session calls it on its own queue.
    nonisolated func completion() -> @convention(block) (ObjCBool, NSError?) -> Void {
        { [self] _, _ in lock.withLock { value = true } }
    }
}

/// A screenshot's RGBA bytes, for Rec. 709 lumas (0-255).
struct TouchPixels {
    let width: Int
    let height: Int
    private let data: [UInt8]

    init?(_ image: UIImage) {
        guard let cg = image.cgImage else { return nil }
        width = cg.width
        height = cg.height
        var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                          bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return true
        }
        guard drawn else { return nil }
        data = bytes
    }

    /// How far the text or glyph on the row at `y` has moved from `reference` to `now`, in points
    /// (negative: left): the shift within `search` that best lines up the two rows' luma-gradient profiles
    /// from 8 to 80 pt right of `x` (clear of a caret at `x`, which blinks), or `span` pt from `x` when
    /// given. A gradient profile, so a soft light over the field does not move it.
    static func textShift(from reference: TouchPixels, to now: TouchPixels, x: CGFloat, y: CGFloat, scale: CGFloat,
                          span: CGFloat? = nil, search: ClosedRange<CGFloat> = -12 ... 4) -> Double {
        let x0 = Int((x + (span == nil ? 8 : 0)) * scale), x1 = Int((x + (span ?? 80)) * scale)
        let rows = Array(Int((y - 5) * scale)...Int((y + 5) * scale))
        func profile(_ p: TouchPixels, _ from: Int, _ to: Int) -> [Double] {
            (from...to).map { px in rows.reduce(0) { $0 + abs(p.luma(px + 1, $1) - p.luma(px - 1, $1)) } }
        }
        let low = Int(search.lowerBound * scale), high = Int(search.upperBound * scale)
        let base = profile(reference, x0, x1)
        var best = 0, bestCost = Double.infinity
        for k in low...high {
            let moved = profile(now, x0 + k, x1 + k)
            let cost = zip(base, moved).reduce(0) { $0 + abs($1.0 - $1.1) }
            if cost < bestCost { bestCost = cost; best = k }
        }
        return Double(best) / Double(scale)
    }

    func luma(_ x: Int, _ y: Int) -> Double {
        let x = min(max(x, 0), width - 1), y = min(max(y, 0), height - 1)
        let i = (y * width + x) * 4
        return 0.2126 * Double(data[i]) + 0.7152 * Double(data[i + 1]) + 0.0722 * Double(data[i + 2])
    }
}
