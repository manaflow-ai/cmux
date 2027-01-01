import XCTest

/// Aziz, 2026-12-21: "dragging the transcript to unfocus/dismiss the keyboard from the focused composer bar
/// feels laggy in the agent GUI chat". A drag that starts on the messages and reaches the composer takes the
/// keyboard with the finger (`keyboardDismissMode = .interactive`); the composer has to stay on the keyboard
/// in every display frame of the drag, and after the finger lets go it has to go on from where it is, with no
/// stop and no jump. Chief's conversation is measured beside the agent chat, as the reference.
///
/// `ComposerPullDownFramesUITests` checks the same for a pull that starts on the bar, and owns the per-frame
/// report used here. The keyboard's top edge during the drag is the finger plus the dismiss padding, never
/// above the docked keyboard (`fin=` and `pad=` in the trace): UIKit moves neither the keyboard's placeholder
/// nor, on iOS 27, its layout guide.
final class TranscriptPullDownFramesUITests: XCTestCase {
    typealias Pull = ComposerPullDownFramesUITests

    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    struct Surface {
        var name: String
        var demo: String?
        var field = "chat.composer.field"
        var arguments: [String] = []
        var environment: [String: String] = [:]
        /// Sends a prompt before each gesture, so an answer streams under it.
        var streams = false
    }

    /// A chat pushed on its own page: the chat's controller owns the composer.
    static let pushed = Surface(name: "gui-pushed", demo: "kbd-chat")
    /// The same chat in a workspace tab: the tab screen draws the composer.
    static let tab = Surface(name: "gui-tab", demo: "kbd-tab")
    /// 200 replayed turns in a workspace tab.
    static let long = Surface(name: "gui-tab-long", demo: nil, environment: [
        "CMUX_MOBILE_LIST_SCREEN": "chat", "CMUX_MOBILE_LIST_COUNT": "200", "CMUX_MOBILE_LIST_PASSES": "0",
        "CMUX_MOBILE_LIST_LEAVE_NEWEST": "0",
    ])
    static let streaming: Surface = {
        var surface = long
        surface.name = "gui-tab-streaming"
        surface.environment["CMUX_MOBILE_LIST_COUNT"] = "40"
        surface.streams = true
        return surface
    }()
    static let chief = Surface(name: "chief-long", demo: "chief-open", field: "conversation.composer.text",
                               arguments: ["-cmux-mobile-chief-long-history"])

    enum Gesture: String, CaseIterable {
        /// Slowly from the messages to the screen's bottom edge.
        case drag
        /// Slowly to 110 pt past the composer's top edge, then let go still moving.
        case release
        /// A fast flick from the messages to the bottom edge.
        case flick
        /// Down past the composer, back up, let go: the keyboard comes back with the finger.
        case reshow
    }

    @MainActor func testPushedChatFollowsTranscriptDrag() { for look in Pull.Look.allCases { run(Self.pushed, look: look) } }
    @MainActor func testTabChatFollowsTranscriptDrag() { for look in Pull.Look.allCases { run(Self.tab, look: look) } }
    @MainActor func testLongTabChatFollowsTranscriptDrag() { for look in Pull.Look.allCases { run(Self.long, look: look) } }
    @MainActor func testStreamingTabChatFollowsTranscriptDrag() { for look in Pull.Look.allCases { run(Self.streaming, look: look) } }
    @MainActor func testChiefFollowsTranscriptDrag() { for look in Pull.Look.allCases { run(Self.chief, look: look) } }

    @MainActor
    private func run(_ surface: Surface, look: Pull.Look) {
        XCUIDevice.shared.appearance = look.device
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment.merge(surface.environment) { _, new in new }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-kbd-pin-trace"] + surface.arguments
        if let demo = surface.demo { app.launchArguments += ["-cmux-mobile-demo", demo] }
        app.launch()
        app.passFirstRunSetup(appearTimeout: 6)
        defer { app.terminate() }
        let tag = "\(surface.name)-\(look.rawValue)"
        let probe = app.staticTexts["debug.kbd-pin"]
        XCTAssertTrue(probe.waitForExistence(timeout: 30), "the app's keyboard pin probe")
        let field = app.textViews[surface.field].firstMatch
        let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
        guard collapsed.waitForExistence(timeout: 20) || field.waitForExistence(timeout: 20) else {
            return XCTFail("\(tag): no composer\n\(app.debugDescription)")
        }
        pause(3)
        for gesture in Gesture.allCases {
            focus(app, field)
            if surface.streams {
                field.typeText("go")
                let send = app.buttons["agentChat.composer.send"].firstMatch
                if send.waitForExistence(timeout: 3) { send.tap() }
                // The send takes the keyboard down: `focus` must not find it still leaving.
                pause(1)
                focus(app, field)
            }
            let docked = settled(probe) { $0.keyboardTop != nil }
            guard let top = docked.keyboardTop, let bar = docked.composerTop else {
                XCTFail("\(tag) \(gesture.rawValue): no docked keyboard (\(docked.line.prefix(300)))")
                continue
            }
            if gesture == .drag { attach(app, "\(tag)-docked") }
            let mark = length(probe)
            play(gesture, app: app, barTop: bar)
            pause(1)
            let after = settled(probe) { gesture == .reshow ? $0.keyboardTop != nil : $0.keyboardTop == nil }
            let text = trace(probe, from: mark)
            let geometry = Pull.Geometry(gap: top - bar, restEdge: .greatestFiniteMagnitude, tolerance: Pull.tolerance,
                                         contentRides: !surface.streams,
                                         // Two pixels: the offset and the bar's edge are each drawn on one.
                                         contentTolerance: 0.67)
            let report = Pull.PullReport(frames: Self.frames(in: text, docked: Double(top)), geometry: geometry, hides: Pull.hides(in: text))
            save(report, text, "\(tag)-\(gesture.rawValue)")
            let drag = Self.drag(in: text, docked: docked)
            print(String(format: "transcript-bar %@-%@ field %.1f/%.1f stack %.1f/%.1f apart %.1f", tag, gesture.rawValue,
                         drag.field, drag.asked, drag.stack, drag.asked, drag.apart))
            // The report's floor is where the bar stopped, so a bar that never moved passes it.
            let reach = Swift.min(drag.asked, 200) * 0.8
            XCTAssertGreaterThanOrEqual(drag.field, reach, "\(tag) \(gesture.rawValue): the composer moved \(drag.field) of \(drag.asked) pt")
            XCTAssertGreaterThanOrEqual(drag.stack, reach, "\(tag) \(gesture.rawValue): the messages' edge moved \(drag.stack) of \(drag.asked) pt")
            XCTAssertLessThanOrEqual(drag.apart, 1, "\(tag) \(gesture.rawValue): the composer and the messages' edge came \(drag.apart) pt apart")
            attach(app, "\(tag)-\(gesture.rawValue)")
            let parted = Self.settleApart(in: text)
            print(String(format: "transcript-settle %@-%@ apart %.1f at t=%.3f", tag, gesture.rawValue, parted.points, parted.at))
            // Chief's and a pushed chat's composer is UIKit's own: only a tab's row is measured here.
            if tag.hasPrefix("gui-tab"), gesture != .reshow {
                XCTAssertGreaterThan(parted.frames, 0, "\(tag) \(gesture.rawValue): no frame says where the tab's row was")
            }
            XCTAssertLessThanOrEqual(parted.points, Self.settleTolerance,
                                     "\(tag) \(gesture.rawValue): after the let-go the messages were \(parted.points) pt from the composer at t=\(parted.at)")

            XCTAssertGreaterThan(report.pullFrames, 0, "\(tag) \(gesture.rawValue): no drag reached the messages")
            XCTAssertLessThanOrEqual(report.worstError, Pull.tolerance,
                                     "\(tag) \(gesture.rawValue): the bar left the keyboard by \(report.worstError) pt at \(report.worstAt)")
            XCTAssertEqual(report.jumps, 0, "\(tag) \(gesture.rawValue): the bar jumped (\(report.jumpsAt))")
            XCTAssertEqual(report.contentBreaks, 0,
                           "\(tag) \(gesture.rawValue): the messages left the bar in \(report.contentBreaks) frames (worst \(report.worstContent) pt)")
            if gesture == .reshow {
                XCTAssertEqual(after.keyboardTop ?? -1, top, accuracy: 1, "\(tag): the keyboard comes back")
                XCTAssertEqual(after.composerTop ?? -1, bar, accuracy: 1, "\(tag): the bar comes back with it")
            } else {
                XCTAssertNil(after.keyboardTop, "\(tag) \(gesture.rawValue): the drag took the keyboard away")
            }
            // The shared simulator Mac's own missed frames: recorded, blocking only when asked.
            let pacing = XCTExpectedFailure.Options()
            pacing.isStrict = false
            pacing.isEnabled = ProcessInfo.processInfo.environment["CMUX_COMPOSER_PULL_STRICT"] != "1"
            XCTExpectFailure("display pacing on the simulator (FlowSuite/CHECKLIST.md)", options: pacing) {
                XCTAssertEqual(report.hitches, 0, "\(tag) \(gesture.rawValue): \(report.hitches) hitches (\(report.droppedAt))")
            }
        }
    }

    @MainActor
    private func focus(_ app: XCUIApplication, _ field: XCUIElement) {
        guard !app.keyboards.firstMatch.exists else { return }
        let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
        if collapsed.exists, collapsed.isHittable { collapsed.tap() } else { field.tap() }
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
    }

    /// Plays `gesture` from 180 pt above the composer.
    @MainActor
    private func play(_ gesture: Gesture, app: XCUIApplication, barTop: CGFloat) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let x = app.frame.width * 0.5
        let start = CGPoint(x: x, y: barTop - 180)
        let from = origin.withOffset(CGVector(dx: x, dy: start.y))
        let bottom = origin.withOffset(CGVector(dx: x, dy: app.frame.height * 0.995))
        switch gesture {
        case .drag: from.press(forDuration: 0.02, thenDragTo: bottom, withVelocity: .slow, thenHoldForDuration: 0.1)
        case .flick: from.press(forDuration: 0.02, thenDragTo: bottom, withVelocity: .fast, thenHoldForDuration: 0)
        case .release:
            from.press(forDuration: 0.02, thenDragTo: origin.withOffset(CGVector(dx: x, dy: barTop + 110)), withVelocity: .slow,
                       thenHoldForDuration: 0)
        case .reshow:
            guard let kit = AzizFlings.Kit(), let record = kit.record(), let path = kit.path(at: start, offset: 0.25) else {
                return XCTFail("no synthesized touches in this XCTest")
            }
            let steps = 120
            for step in 1...steps {
                // Down 320 pt and back up 240, over two seconds.
                let t = Double(step) / Double(steps)
                let y = t < 0.5 ? 320 * t * 2 : 320 - 240 * (t - 0.5) * 2
                kit.move(path, to: CGPoint(x: x, y: start.y + y), at: 0.25 + 2 * t)
            }
            unsafeBitCast(kit.liftIMP, to: AzizFlings.Kit.Offset.self)(path, NSSelectorFromString("liftUpAtOffset:"), 2.3)
            kit.add(path, to: record)
            XCTAssertTrue(kit.synthesize(record), "the touch path played")
        }
    }

    // MARK: Trace

    /// Under the finger: how far the drawn field and the edge the messages keep to went down, how far the
    /// finger asked, and the most the two came apart. A tab's composer is SwiftUI's and its messages
    /// UIKit's: each follows the keyboard on its own.
    static func drag(in text: String, docked: Pull.Reading) -> (field: Double, stack: Double, asked: Double, apart: Double) {
        guard let top = docked.keyboardTop.map(Double.init), let bar = docked.composerTop.map(Double.init) else { return (0, 0, 0, 0) }
        var result = (field: 0.0, stack: 0.0, asked: 0.0, apart: 0.0)
        for frame in frames(in: text, docked: top) {
            guard let pull = frame.pull, let ct = frame.ct else { continue }
            let field = frame.fb - Double(docked.fieldBottom), stack = ct - bar
            result.field = max(result.field, field)
            result.stack = max(result.stack, stack)
            result.asked = max(result.asked, pull - top)
            result.apart = max(result.apart, abs(field - stack))
        }
        return result
    }

    /// How far (pt) a tab's composer, as its screen drew it (`rt=`), may be from the edge its messages keep to.
    static let settleTolerance = 12.0

    /// The most the two were apart in a frame after the finger lifted. SwiftUI reports the row's place a frame
    /// late, so a frame is held against the edge's places in the frames beside it.
    static func settleApart(in text: String) -> (points: Double, at: Double, frames: Int) {
        var lifted = false
        var frames: [(t: Double, row: Double, edge: Double)] = []
        for line in text.split(separator: "\n") {
            let values = Pull.Reading.values(String(line))
            if values["fin"] != nil { lifted = true; frames.removeAll(); continue }
            guard lifted, let t = values["t"].flatMap(Double.init), let row = values["rt"].flatMap(Double.init),
                  let edge = values["ct"].flatMap(Double.init) else { continue }
            frames.append((t, row, edge))
        }
        var worst = (points: 0.0, at: 0.0, frames: frames.count)
        for (index, frame) in frames.enumerated() {
            let near = frames[max(0, index - 2)...min(frames.count - 1, index + 1)].map(\.edge)
            let apart = max(0, near.min()! - frame.row, frame.row - near.max()!)
            if apart > worst.points { worst = (apart, frame.t, frames.count) }
        }
        return worst
    }

    /// The most the messages may still scroll in the frame after the finger lifts (pt).
    static let liftStep = 4.0

    /// The display frames of `text`, each frame under the finger carrying where the keyboard is.
    static func frames(in text: String, docked: Double) -> [Pull.Frame] {
        var last: Pull.Frame?
        var lastTracked: Double?
        return text.split(separator: "\n").compactMap { raw -> Pull.Frame? in
            guard var frame = Pull.frames(in: String(raw)).first else { return nil }
            let values = Pull.Reading.values(String(raw))
            // A fling's momentum is the reader's own scroll, as the finger's is.
            if values["pdec"] == "1" { frame.tracking = true }
            if let finger = values["fin"].flatMap(Double.init), let padding = values["pad"].flatMap(Double.init) {
                frame.pull = max(docked, finger + padding)
            }
            // The finger's last scroll step can be drawn in the frame after the lift (1.3 to 3.3 pt, in Chief
            // too). Only that step: anything larger is the messages leaving the bar.
            let lifted = last?.pull != nil && frame.pull == nil
            last = frame
            if lifted, let ca = frame.ca, let was = lastTracked, abs(ca - was) <= liftStep { frame.tracking = true }
            if frame.pull != nil { lastTracked = frame.ca }
            return frame
        }
    }

    @MainActor
    private func settled(_ probe: XCUIElement, until: (Pull.Reading) -> Bool) -> Pull.Reading {
        let deadline = Date().addingTimeInterval(6)
        var last = Pull.Reading(probe.value as? String ?? "")
        var stable = 0
        while Date() < deadline, stable < 3 {
            pause(0.12)
            let now = Pull.Reading(probe.value as? String ?? "")
            stable = now.keyboardTop == last.keyboardTop && now.composerTop == last.composerTop && until(now) ? stable + 1 : 0
            last = now
        }
        return last
    }

    @MainActor
    private func url(_ probe: XCUIElement) -> URL? {
        (probe.value as? String ?? "").split(separator: " ").first { $0.hasPrefix("file=") }
            .map { URL(fileURLWithPath: $0.dropFirst(5).replacingOccurrences(of: "%20", with: " ")) }
    }

    @MainActor
    private func length(_ probe: XCUIElement) -> UInt64 {
        guard let url = url(probe) else { return 0 }
        return ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    @MainActor
    private func trace(_ probe: XCUIElement, from offset: UInt64) -> String {
        guard let url = url(probe), let handle = try? FileHandle(forReadingFrom: url) else {
            XCTFail("trace unreadable")
            return ""
        }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        return String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
    }

    private func save(_ report: Pull.PullReport, _ text: String, _ tag: String) {
        let line = String(format: "transcript-pull %@ frames=%d pullFrames=%d worst=%.2f at %@ jumps=%d at %@ contentBreaks=%d hitches=%d dropped=%d hide=%d largest=%.1f at %@ nominal=%.4f",
                          tag, report.frames.count, report.pullFrames, report.worstError, report.worstAt, report.jumps, report.jumpsAt,
                          report.contentBreaks, report.hitches, report.droppedFrames, report.hideHitch, report.largestStep,
                          report.largestStepAt, report.nominal)
        print(line)
        XCTContext.runActivity(named: line) { _ in }
        let trace = XCTAttachment(string: text)
        trace.name = "trace-\(tag).txt"
        trace.lifetime = .keepAlways
        add(trace)
        if let data = try? JSONEncoder().encode(report) {
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            attachment.name = "transcript-pull-\(tag).json"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
