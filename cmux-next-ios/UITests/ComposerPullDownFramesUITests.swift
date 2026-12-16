import XCTest

/// Aziz, 2026-12-15: "pulling the composer bar down (interactive keyboard dismiss) has a slight hitch /
/// jarring moment". A finger that pulls the message bar down takes the keyboard with it, frame by frame:
/// the bar and the transcript follow the finger and the keyboard exactly, on a drag, on its release (a
/// flick or a slow let-go), on a cancel (let go partway, the keyboard comes back), and on the next show.
///
/// Every composer: Chief's conversation (long history and a new, empty chat, one line and four lines), the
/// agent chat, and the terminal's; light and dark. The app's per-frame trace (`-cmux-mobile-kbd-pin-trace`)
/// records the keyboard's top edge, the field's bottom edge and the content at the composer's top edge as
/// drawn on each display frame. A frame fails when:
///
/// - the field is off its place against the keyboard by more than `tolerance` (it rides the keyboard's top
///   edge at the docked gap, and rests at its resting line once the keyboard is below that);
/// - the content at the composer's top edge moved against the composer (`ca` changed while the
///   transcript was not under the finger): the messages left the bar;
/// - a display frame was skipped (the next frame's target time is more than 1.5 frames after the last's):
///   the app's main thread missed a frame while something moved.
///
/// Each gesture's frames go into the result (`pull-<surface>-<look>-<gesture>.json`) for the report, and a
/// `pull-step` line per gesture into the log.
final class ComposerPullDownFramesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    /// How far (pt) a drawn field may be from its place against the drawn keyboard in a frame.
    static let tolerance: CGFloat = 1.5
    /// The most (pt) the field may move in one frame under a slow pull (`XCUIGestureVelocity.slow`).
    static let largestDragStep: CGFloat = 40

    enum Look: String, CaseIterable {
        case light, dark
        var device: XCUIDevice.Appearance { self == .dark ? .dark : .light }
    }

    struct Surface {
        var name: String
        var demo: String
        var field: String
        var extra: [String] = []
        /// Lines typed into the field before the gestures (a multiline composer).
        var lines = 1
    }

    static let chiefLong = Surface(name: "chief-long", demo: "chief-open", field: "conversation.composer.text",
                                   extra: ["-cmux-mobile-chief-long-history"])
    static let chiefEmpty = Surface(name: "chief-empty", demo: "chief-empty", field: "conversation.composer.text")
    static let agentChat = Surface(name: "agent-chat", demo: "kbd-chat", field: "chat.composer.field")
    static let terminal = Surface(name: "terminal", demo: "ws-terminal-idle", field: "terminal.composer.field")

    @MainActor
    func testChiefLongChatComposerFollowsPull() {
        for look in Look.allCases { run(Self.chiefLong, look: look) }
    }

    @MainActor
    func testChiefEmptyChatComposerFollowsPull() {
        for look in Look.allCases { run(Self.chiefEmpty, look: look) }
    }

    @MainActor
    func testChiefMultilineComposerFollowsPull() {
        var surface = Self.chiefLong
        surface.name = "chief-multiline"
        surface.lines = 4
        for look in Look.allCases { run(surface, look: look) }
    }

    @MainActor
    func testAgentChatComposerFollowsPull() {
        for look in Look.allCases { run(Self.agentChat, look: look) }
    }

    @MainActor
    func testAgentChatMultilineComposerFollowsPull() {
        var surface = Self.agentChat
        surface.name = "agent-chat-multiline"
        surface.lines = 4
        for look in Look.allCases { run(surface, look: look) }
    }

    @MainActor
    func testTerminalComposerFollowsPull() {
        for look in Look.allCases { run(Self.terminal, look: look) }
    }

    // MARK: The run

    enum Gesture: String, CaseIterable {
        /// A slow pull from the bar to the screen's bottom edge: the keyboard goes.
        case drag
        /// A short pull, held still, let go: the keyboard comes back up.
        case cancel
        /// A quick flick down from the bar: the keyboard goes with the finger's speed.
        case flick
    }

    @MainActor
    private func run(_ surface: Surface, look: Look) {
        XCUIDevice.shared.appearance = look.device
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-demo", surface.demo, "-cmux-mobile-kbd-pin-trace"] + surface.extra
        app.launch()
        app.passFirstRunSetup(appearTimeout: 6)
        defer { app.terminate() }
        let probe = app.staticTexts["debug.kbd-pin"]
        XCTAssertTrue(probe.waitForExistence(timeout: 30), "the app's keyboard pin probe")
        let field = app.textViews[surface.field].firstMatch
        let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
        guard field.waitForExistence(timeout: 30) || collapsed.waitForExistence(timeout: 5) else {
            XCTFail("\(surface.name): composer field \(surface.field)\n\(app.debugDescription)")
            return
        }
        pause(1.0)
        let tag = "\(surface.name)-\(look.rawValue)"

        // From rest: where the field sits with no keyboard.
        if reading(probe).keyboardTop != nil { field.typeText("") ; pullDown(app, field: field, speed: .slow) }
        let rest = reading(probe) { $0.keyboardTop == nil }
        guard rest.keyboardTop == nil else {
            XCTFail("\(tag): keyboard still up before the run (\(rest.line.prefix(300)))")
            return
        }

        focus(app, field: field)
        if surface.lines > 1 {
            field.typeText((1..<surface.lines).map { "line \($0)" }.joined(separator: "\n") + "\nline \(surface.lines)")
        }
        let docked = reading(probe) { $0.keyboardTop != nil }
        guard let dockedTop = docked.keyboardTop else {
            XCTFail("\(tag): no keyboard after a tap on the field (\(docked.line.prefix(300)))")
            return
        }
        // A composer that collapses at rest (the agent chat's) has no field there: the field rides the
        // keyboard all the way down until it goes.
        let geometry = Geometry(gap: dockedTop - docked.fieldBottom,
                                restBottom: rest.fieldBottom >= 0 ? rest.fieldBottom : .greatestFiniteMagnitude)
        attach(app, "\(tag)-docked")

        for gesture in Gesture.allCases {
            if reading(probe).keyboardTop == nil { focus(app, field: field) }
            let before = reading(probe) { $0.keyboardTop != nil }
            guard before.keyboardTop != nil else {
                XCTFail("\(tag) \(gesture.rawValue): no keyboard to pull (\(before.line.prefix(300)))")
                continue
            }
            let mark = traceLength(probe)
            switch gesture {
            case .drag: pullDown(app, field: field, speed: .slow)
            case .cancel: pullPartway(app, field: field)
            case .flick: pullDown(app, field: field, speed: .fast)
            }
            let after = reading(probe) { gesture == .cancel ? $0.keyboardTop != nil : $0.keyboardTop == nil }
            let frames = traceFrames(probe, from: mark)
            let report = PullReport(frames: frames, geometry: geometry)
            record(report, tag: "\(tag)-\(gesture.rawValue)")
            switch gesture {
            case .drag, .flick:
                XCTAssertNil(after.keyboardTop, "\(tag) \(gesture.rawValue): the pull took the keyboard away (\(after.line.prefix(200)))")
                if rest.fieldBottom >= 0, after.fieldBottom >= 0 {
                    XCTAssertEqual(after.fieldBottom, rest.fieldBottom, accuracy: 1, "\(tag) \(gesture.rawValue): the field is back at rest")
                }
                XCTAssertGreaterThan(report.followedFrames, 0, "\(tag) \(gesture.rawValue): the bar never moved under the finger")
            case .cancel:
                XCTAssertNotNil(after.keyboardTop, "\(tag) cancel: let go partway, the keyboard comes back (\(after.line.prefix(200)))")
                XCTAssertEqual(after.fieldBottom, before.fieldBottom, accuracy: 1, "\(tag) cancel: the field is back on the keyboard")
                XCTAssertGreaterThan(report.followedFrames, 0, "\(tag) cancel: the bar never moved under the finger")
            }
            if gesture == .drag {
                // A slow pull moves the bar a few points a frame; the keyboard hiding by itself moved it
                // 50 to 110 pt in one.
                XCTAssertLessThanOrEqual(report.largestStep, Self.largestDragStep,
                                         "\(tag) drag: the bar jumped \(report.largestStep) pt in one frame at \(report.largestStepAt)")
            }
            XCTAssertLessThanOrEqual(report.worstError, Self.tolerance,
                                     "\(tag) \(gesture.rawValue): the field left the keyboard by \(report.worstError) pt at \(report.worstAt)")
            XCTAssertEqual(report.contentBreaks, 0,
                           "\(tag) \(gesture.rawValue): the messages left the bar in \(report.contentBreaks) frames (worst \(report.worstContent) pt)")
            XCTAssertEqual(report.droppedFrames, 0,
                           "\(tag) \(gesture.rawValue): \(report.droppedFrames) display frames skipped while the bar moved (at \(report.droppedAt))")
            attach(app, "\(tag)-\(gesture.rawValue)")
        }

        // The next show lands on the same gap.
        if reading(probe).keyboardTop == nil { focus(app, field: field) }
        let again = reading(probe) { $0.keyboardTop != nil }
        if let top = again.keyboardTop {
            XCTAssertEqual(top - again.fieldBottom, geometry.gap, accuracy: 1, "\(tag): the next show docks at the same gap")
        } else {
            XCTFail("\(tag): no keyboard on the next show (\(again.line.prefix(200)))")
        }
    }

    // MARK: Gestures

    @MainActor
    private func focus(_ app: XCUIApplication, field: XCUIElement) {
        let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
        if collapsed.exists, collapsed.isHittable { collapsed.tap() } else { field.tap() }
    }

    /// From the field's middle to the screen's bottom edge.
    @MainActor
    private func pullDown(_ app: XCUIApplication, field: XCUIElement, speed: XCUIGestureVelocity) {
        let from = field.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.995))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: speed, thenHoldForDuration: speed == .fast ? 0 : 0.1)
    }

    /// 110 pt down from the field, held still, let go.
    @MainActor
    private func pullPartway(_ app: XCUIApplication, field: XCUIElement) {
        let from = field.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        let to = from.withOffset(CGVector(dx: 0, dy: 110))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.5)
    }

    // MARK: Trace

    struct Geometry {
        /// The keyboard's top edge minus the field's bottom edge, docked.
        var gap: CGFloat
        /// The field's bottom edge with no keyboard.
        var restBottom: CGFloat
    }

    /// One display frame of the trace.
    struct Frame: Codable {
        var t: Double
        var kb: Double?
        var fb: Double
        var ct: Double?
        var ca: Double?
        /// The transcript was under the finger (its own scroll moves the content).
        var tracking: Bool
        /// The keyboard read at a notified end frame (its placeholder, not where it is drawn).
        var placeholder: Bool
    }

    struct PullReport: Codable {
        var frames: [Frame]
        var errors: [Double]
        var followedFrames = 0
        var worstError: CGFloat = 0
        var worstAt = "-"
        var contentBreaks = 0
        var worstContent: CGFloat = 0
        var droppedFrames = 0
        var droppedAt = "-"
        var nominal: Double = 0
        /// The field's largest move between two drawn frames.
        var largestStep: CGFloat = 0
        var largestStepAt = "-"

        init(frames: [Frame], geometry: Geometry) {
            self.frames = frames
            errors = []
            let steps = zip(frames, frames.dropFirst()).map { $1.t - $0.t }.filter { $0 > 0 }.sorted()
            nominal = steps.isEmpty ? 1.0 / 60 : steps[steps.count / 2]
            var dropped: [String] = []
            for (index, frame) in frames.enumerated() {
                let expected = frame.kb.map { min(CGFloat($0) - geometry.gap, geometry.restBottom) } ?? geometry.restBottom
                let error = frame.placeholder ? 0 : abs(CGFloat(frame.fb) - expected)
                errors.append(Double(error))
                if error > worstError { worstError = error; worstAt = String(format: "t=%.3f fb=%.1f kb=%@", frame.t, frame.fb, frame.kb.map { String(format: "%.1f", $0) } ?? "-") }
                guard index > 0 else { continue }
                let last = frames[index - 1]
                let moved = abs(frame.fb - last.fb) > 0.25 || abs((frame.kb ?? -1) - (last.kb ?? -1)) > 0.25
                if abs(frame.fb - last.fb) > 0.25 { followedFrames += 1 }
                if CGFloat(abs(frame.fb - last.fb)) > largestStep {
                    largestStep = CGFloat(abs(frame.fb - last.fb))
                    largestStepAt = String(format: "t=%.3f fb=%.1f->%.1f", frame.t, last.fb, frame.fb)
                }
                if moved, !frame.tracking, let ca = frame.ca, let was = last.ca, abs(ca - was) > 0.5 {
                    contentBreaks += 1
                    worstContent = max(worstContent, CGFloat(abs(ca - was)))
                }
                let gap = frame.t - last.t
                if moved, gap > nominal * 1.5 {
                    let missed = Int((gap / nominal).rounded()) - 1
                    droppedFrames += max(1, missed)
                    dropped.append(String(format: "t=%.3f+%d", last.t, max(1, missed)))
                }
            }
            if !dropped.isEmpty { droppedAt = dropped.prefix(6).joined(separator: ",") }
        }
    }

    /// The probe's reading once the keyboard and the field hold still.
    struct Reading: Equatable {
        var line: String
        var keyboardTop: CGFloat?
        var fieldBottom: CGFloat

        init(_ line: String) {
            self.line = line
            let values = Self.values(line)
            keyboardTop = values["kb"].flatMap { Double($0) }.map { CGFloat($0) }
            fieldBottom = CGFloat(values["fb"].flatMap { Double($0) } ?? -1)
        }

        static func values(_ line: String) -> [String: String] {
            var values: [String: String] = [:]
            for pair in line.split(separator: " ") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2, values[String(kv[0])] == nil { values[String(kv[0])] = String(kv[1]) }
            }
            return values
        }

        static func == (a: Reading, b: Reading) -> Bool {
            a.keyboardTop == b.keyboardTop && a.fieldBottom == b.fieldBottom
        }
    }

    @MainActor
    private func reading(_ probe: XCUIElement, timeout: TimeInterval = 6, until: (Reading) -> Bool = { _ in true }) -> Reading {
        let deadline = Date().addingTimeInterval(timeout)
        var last = Reading(probe.value as? String ?? "")
        while Date() < deadline, !until(last) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            last = Reading(probe.value as? String ?? "")
        }
        var stable = 0
        while Date() < deadline, stable < 3 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let now = Reading(probe.value as? String ?? "")
            stable = now == last ? stable + 1 : 0
            last = now
        }
        return last
    }

    @MainActor
    private func traceURL(_ probe: XCUIElement) -> URL? {
        let line = probe.value as? String ?? ""
        guard let file = line.split(separator: " ").first(where: { $0.hasPrefix("file=") })?.dropFirst(5) else { return nil }
        return URL(fileURLWithPath: String(file).replacingOccurrences(of: "%20", with: " "))
    }

    @MainActor
    private func traceLength(_ probe: XCUIElement) -> UInt64 {
        guard let url = traceURL(probe),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return 0 }
        return size.uint64Value
    }

    /// The display frames the trace wrote after `offset` (a byte offset into the file).
    @MainActor
    private func traceFrames(_ probe: XCUIElement, from offset: UInt64) -> [Frame] {
        guard let url = traceURL(probe), let handle = try? FileHandle(forReadingFrom: url) else {
            XCTFail("trace unreadable (\(String(describing: probe.value).prefix(200)))")
            return []
        }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        let text = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
        return text.split(separator: "\n").compactMap { raw -> Frame? in
            let line = String(raw)
            guard line.contains(" win="), line.contains(" fb=") else { return nil }
            let v = Reading.values(line)
            guard let t = v["t"].flatMap(Double.init), let fb = v["fb"].flatMap(Double.init) else { return nil }
            return Frame(t: t, kb: v["kb"].flatMap(Double.init), fb: fb, ct: v["ct"].flatMap(Double.init),
                         ca: v["ca"].flatMap(Double.init), tracking: v["ptrk"] == "1" || v["trk"] == "1",
                         placeholder: v["kbp"] == "1")
        }
    }

    @MainActor
    private func record(_ report: PullReport, tag: String) {
        let line = String(format: "pull-step %@ frames=%d followed=%d worst=%.2f at %@ contentBreaks=%d worstContent=%.2f dropped=%d at %@ nominal=%.4f largestStep=%.1f at %@",
                          tag, report.frames.count, report.followedFrames, report.worstError, report.worstAt,
                          report.contentBreaks, report.worstContent, report.droppedFrames, report.droppedAt, report.nominal,
                          report.largestStep, report.largestStepAt)
        print(line)
        XCTContext.runActivity(named: line) { _ in }
        if let data = try? JSONEncoder().encode(report) {
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            attachment.name = "pull-\(tag).json"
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
