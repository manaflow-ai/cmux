import XCTest

/// The photo library slides up as a sheet, on its first open as on every later one, from every composer
/// that offers it (T53, Aziz 2026-12-06: "the photo library snaps into place. make it so that it appears
/// gracefully in all places").
///
/// The app's sheet trace (`-cmux-mobile-sheet-trace`, `SheetSlideTrace`) writes the presented sheet's top
/// edge as drawn on every display frame until it holds still. A sheet that slides up is drawn below its
/// resting place on several frames; one presented without its animation is drawn at rest from its first
/// frame. Each open is read with the keyboard down and up, the first open of a launch (which builds the
/// lazy picker, `lazyPhotosPicker`) and a later one, in light and dark. Before the first tap the trace's
/// photo library count must be 0: the lazy picker still costs a composer nothing until Photos is asked for.
///
/// Each open prints `SHEETSLIDE {json}` with its wall-clock time, so the step's recording can be cut to it.
final class PhotosPickerSlideUITests: XCTestCase {
    typealias C = UIStateCaptureCase
    typealias Look = UIStateCaptureCase.Look

    /// One presentation as the trace read it.
    struct Reading: CustomStringConvertible {
        var site: String
        var open: String
        var look: String
        var keyboard: String
        var controller: String
        var first: Double
        var rest: Double
        var moved: Int
        var fade: Int
        var frames: Int
        var keyboardFrom: Double
        var keyboardTo: Double
        var keyboardMoved: Int
        /// Seconds from the presentation's start to its first drawn frame (the trace's `lag`).
        var lag: Double
        var reduceMotion: Bool
        var tapped: Double
        /// Wall clock when the presentation began (the trace's `wall`), to cut the recording to it.
        var began: Double

        /// Slid in: drawn well below its resting place on its first frame, and away from it on another. One
        /// presented without its animation is drawn at rest from its first frame (`moved` 0 on all 30 of the
        /// base's first opens). A simulator stall in the middle of a slide can hide most of its frames (the
        /// cmux-next-ios-2 carry, 17 Pro Max: 3 of 16, across one 365 ms gap), so two count. With Reduce
        /// Motion on, a cross-fade over several frames is the system's form of the same animation.
        var animated: Bool {
            (moved >= 2 && first - rest > 80) || (reduceMotion && fade >= 4)
        }

        /// The trace drew the sheet first more than 250 ms after it began, at rest, so it cannot tell how it
        /// came in (a document picker's first open, once: 0.76 s, while the recording shows it sliding). Every
        /// snap the trace has read was drawn within 50 ms of its start, every slide within 125 ms.
        var unread: Bool { !animated && lag > 0.25 }

        var json: String {
            String(format: #"{"site":"%@","open":"%@","look":"%@","keyboard":"%@","vc":"%@","first":%.2f,"rest":%.2f,"moved":%ld,"fade":%ld,"frames":%ld,"kb0":%.2f,"kb1":%.2f,"kbmoved":%ld,"lag":%.3f,"rm":%ld,"animated":%ld,"unread":%ld,"t":%.3f,"wall":%.3f}"#,
                   site, open, look, keyboard, controller, first, rest, moved, fade, frames, keyboardFrom, keyboardTo,
                   keyboardMoved, lag, reduceMotion ? 1 : 0, animated ? 1 : 0, unread ? 1 : 0, tapped, began)
        }

        var description: String {
            "\(site) \(open) open, keyboard \(keyboard), \(look): \(controller) first drawn at y=\(first), at rest y=\(rest), "
                + "\(moved) of \(frames) frames away from rest, \(fade) faded, first drawn \(Int((lag * 1000).rounded())) ms after it began; "
                + "keyboard \(keyboardFrom) -> \(keyboardTo) over \(keyboardMoved) frames"
        }
    }

    override func setUp() {
        continueAfterFailure = true
    }

    // MARK: Launch and trace

    @MainActor
    func launch(_ args: [String], look: Look, settle: Double = 5) -> XCUIApplication {
        XCUIDevice.shared.appearance = look.device
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-sheet-trace"] + args
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        C.pause(settle)
        if app.scrollViews["setup.teams.choose"].exists, app.buttons["Manaflow"].exists { app.buttons["Manaflow"].tap() }
        return app
    }

    /// The photo library count before the first request must be 0: the lazy picker costs a composer nothing until
    /// Photos is asked for. `-` is a counter the trace could not install (the private class method is gone).
    @MainActor
    func checkNoLibraryYet(_ fields: [String: String], _ what: String) {
        guard let library = fields["phlib"] else { return XCTFail("\(what): no photo library count in the probe") }
        if library == "-" { return XCTFail("\(what): the photo library counter is not available in this OS") }
        XCTAssertEqual(library, "0", "\(what): the photo library was opened before the first request")
    }

    /// The probe's fields (`eps=`, `phlib=`, `rm=`, `file=`).
    @MainActor
    func probe(_ app: XCUIApplication) -> [String: String] {
        let element = app.staticTexts["debug.sheet-trace"].firstMatch
        guard element.waitForExistence(timeout: 10), let value = element.value as? String else { return [:] }
        return Dictionary(value.split(separator: " ").compactMap { pair -> (String, String)? in
            let kv = pair.split(separator: "=", maxSplits: 1)
            return kv.count == 2 ? (String(kv[0]), String(kv[1])) : nil
        }, uniquingKeysWith: { _, last in last })
    }

    /// The trace's lines, grouped by episode.
    static func episodes(_ path: String) -> [Int: [String]] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [:] }
        var out: [Int: [String]] = [:]
        for line in text.split(separator: "\n") {
            guard let range = line.range(of: #" ep=\d+ "#, options: .regularExpression),
                  let index = Int(line[range].dropFirst(4).dropLast()) else { continue }
            out[index, default: []].append(String(line))
        }
        return out
    }

    /// The episodes that are sheets: the + menu is presented too (`_UIContextMenu…ViewController`), and is not one.
    static func sheets(_ path: String) -> [Int: [String]] {
        episodes(path).filter { !($0.value.first { $0.contains(" start ") }?.contains("ContextMenu") ?? false) }
    }

    static func field(_ line: String, _ key: String) -> String? {
        line.split(separator: " ").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
    }

    /// Runs `trigger`, then waits for the newest presentation it started to come to rest and reads it.
    @MainActor
    func present(_ app: XCUIApplication, path: String, site: String, open: String, look: Look, keyboard: String,
                 reduceMotion: Bool, trigger: @MainActor () -> String?) -> (Reading?, String?) {
        let before = Self.episodes(path).keys.max() ?? 0
        var tapped = Date().timeIntervalSince1970
        if let miss = trigger() { return (nil, miss) }
        var settled: (Int, String)?
        let done = NSPredicate { _, _ in
            let all = Self.sheets(path)
            guard let newest = all.keys.max(), newest > before,
                  let line = all[newest]?.first(where: { $0.contains(" settled ") }) else { return false }
            settled = (newest, line)
            return true
        }
        let expectation = XCTNSPredicateExpectation(predicate: done, object: nil)
        if XCTWaiter().wait(for: [expectation], timeout: 10) != .completed, (Self.sheets(path).keys.max() ?? 0) <= before {
            // Nothing was presented: the menu closed without opening its item (16e, once in 30). Asked once more.
            XCTContext.runActivity(named: "\(site) \(open): no sheet 10 s after the tap; asked once more") { _ in }
            tapped = Date().timeIntervalSince1970
            if let miss = trigger() { return (nil, miss) }
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: done, object: nil)], timeout: 15)
        } else if settled == nil {
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: done, object: nil)], timeout: 5)
        }
        guard let (index, _) = settled else {
            print("SHEETSLIDE-TREE \(site) \(open)\n\(app.debugDescription)")
            return (nil, "no sheet came to rest after the tap (\(site), \(open))")
        }
        return (read(path, episode: index, site: site, open: open, look: look, keyboard: keyboard,
                     reduceMotion: reduceMotion, tapped: tapped), nil)
    }

    /// One settled episode of the trace as a reading, printed (`SHEETSLIDE`) and attached with its frames.
    @MainActor
    func read(_ path: String, episode index: Int, site: String, open: String, look: Look, keyboard: String,
              reduceMotion: Bool, tapped: Double) -> Reading? {
        let lines = Self.episodes(path)[index] ?? []
        guard let line = lines.first(where: { $0.contains(" settled ") }) else { return nil }
        let start = lines.first { $0.contains(" start ") } ?? ""
        let number = { (key: String) in Double(Self.field(line, key) ?? "") ?? .nan }
        let reading = Reading(site: site, open: open, look: look.rawValue, keyboard: keyboard,
                              controller: Self.field(start, "vc") ?? "?",
                              first: number("first"), rest: number("rest"), moved: Int(number("moved")),
                              fade: Int(number("fade")), frames: Int(number("frames")),
                              keyboardFrom: number("kb0"), keyboardTo: number("kb1"), keyboardMoved: Int(number("kbmoved")),
                              lag: number("lag"), reduceMotion: reduceMotion, tapped: tapped, began: Double(Self.field(start, "wall") ?? "") ?? .nan)
        print("SHEETSLIDE \(reading.json)")
        let note = XCTAttachment(string: reading.description + "\n" + lines.joined(separator: "\n"))
        note.name = "trace~~\(site)~~\(open)~~\(keyboard)~~\(look.rawValue)"
        note.lifetime = .keepAlways
        add(note)
        return reading
    }

    /// The trace's sheets that came to rest, oldest first.
    static func settledSheets(_ path: String) -> [Int] {
        sheets(path).filter { $0.value.contains { $0.contains(" settled ") } }.keys.sorted()
    }

    /// Fails an open that snapped into place. One the trace could not see come in (`unread`) is noted instead;
    /// `attachTable` fails a composer whose opens of one kind were all unread.
    @MainActor
    func expectSlide(_ reading: Reading) {
        if reading.unread {
            XCTContext.runActivity(named: "unread, not judged: \(reading)") { _ in }
        } else {
            XCTAssertTrue(reading.animated, "the sheet snapped into place: \(reading)")
        }
    }

    @MainActor
    func attachTable(_ site: String, _ readings: [Reading]) {
        for open in Set(readings.map(\.open)).sorted() where readings.allSatisfy({ $0.open != open || $0.unread }) {
            XCTFail("\(site): the trace saw none of its \(open) opens come in")
        }
        let table = readings.map(\.description).joined(separator: "\n")
        let note = XCTAttachment(string: table)
        note.name = "readings~~\(site)"
        note.lifetime = .keepAlways
        add(note)
        print("SHEETSLIDE-TABLE \(site)\n\(table)")
    }

    /// Closes the presented sheet (Cancel, Close, else a drag down from its top edge) and waits until it is gone.
    @MainActor
    func dismiss(_ app: XCUIApplication, path: String, restingTop: Double?) -> String? {
        let newest = Self.sheets(path).keys.max() ?? 0
        for label in ["Cancel", "Close", "Done"] {
            let button = app.buttons.matching(NSPredicate(format: "label == %@", label)).allElementsBoundByIndex
                .first { Self.onScreen($0, in: app) }
            if let button {
                button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                break
            }
        }
        let gone = NSPredicate { _, _ in Self.episodes(path)[newest]?.contains { $0.contains(" gone") } ?? true }
        if XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 4) != .completed {
            // A drag down from the sheet's header, left of center (its title and segmented control sit in the
            // middle). A sheet whose view reports y=0 at rest (the document picker's) is drawn below the status bar.
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let frame = app.frame
            let reported = restingTop.flatMap { $0.isFinite ? $0 : nil } ?? 0
            let top = reported > 40 ? reported : frame.height * 0.07
            let y = min(top + 30, frame.height - 40)
            origin.withOffset(CGVector(dx: frame.width * 0.3, dy: y))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: frame.width * 0.3, dy: frame.height - 4)),
                       withVelocity: .fast, thenHoldForDuration: 0)
            if XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 6) != .completed {
                return "the sheet did not close"
            }
        }
        // The sheet's dismissal and the keyboard's return.
        C.pause(1.2)
        return nil
    }

    @MainActor
    func shot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// On screen by its frame. `isHittable` is not asked: on an element of the system picker's remote view it
    /// fails the test ("Activation point invalid") instead of answering.
    @MainActor
    static func onScreen(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        // An element with no place on screen reports an infinite frame, whose middle reads as (0, 0).
        guard !frame.isEmpty, !frame.isInfinite, !frame.isNull, frame.width.isFinite, frame.height.isFinite,
              frame.width <= app.frame.width + 1 else { return false }
        return app.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    /// A menu item, once the menu has finished opening: the hittable one of that label.
    @MainActor
    static func menuItem(_ app: XCUIApplication, _ label: String) -> String? {
        let items = app.buttons.matching(NSPredicate(format: "label == %@", label))
        guard items.firstMatch.waitForExistence(timeout: 10) else { return "no \(label) in the menu" }
        C.pause(0.8)
        guard let item = items.allElementsBoundByIndex.first(where: { $0.isHittable }) ?? items.allElementsBoundByIndex.first else {
            return "no \(label) in the menu"
        }
        item.tap()
        return nil
    }

    @MainActor
    static func keyboardUp(_ app: XCUIApplication, field: XCUIElement, _ what: String) -> String? {
        if app.keyboards.firstMatch.exists { return nil }
        guard field.waitForExistence(timeout: 15) else { return "no \(what)" }
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        guard app.keyboards.firstMatch.waitForExistence(timeout: 8) else { return "the keyboard did not show for \(what)" }
        C.pause(0.8)
        return nil
    }

    /// One composer's opens in one look: a first open and a later one with the keyboard down, then a fresh
    /// launch for the first and a later open with the keyboard up. Every open must slide.
    @MainActor
    func check(_ site: String, args: [String], settle: Double = 5, looks: [Look] = Look.allCases,
               keyboards: [String] = ["down", "up"],
               ready: @escaping @MainActor (XCUIApplication) -> String?,
               raiseKeyboard: @escaping @MainActor (XCUIApplication) -> String?,
               lowerKeyboard: @escaping @MainActor (XCUIApplication) -> String? = { _ in nil },
               open: @escaping @MainActor (XCUIApplication) -> String?) {
        var readings: [Reading] = []
        for look in looks {
            for keyboard in keyboards {
                let app = launch(args, look: look, settle: settle)
                var miss = ready(app)
                let fields = probe(app)
                let path = fields["file"]?.replacingOccurrences(of: "%20", with: " ") ?? ""
                if miss == nil, path.isEmpty { miss = "no sheet trace probe (-cmux-mobile-sheet-trace)" }
                // The lazy picker: a composer on screen has not opened the photo library before the first tap.
                if miss == nil { checkNoLibraryYet(fields, "\(site) (\(look.rawValue))") }
                let reduceMotion = fields["rm"] == "1"
                for which in ["first", "later"] where miss == nil {
                    miss = keyboard == "up" ? raiseKeyboard(app) : lowerKeyboard(app)
                    if miss != nil { break }
                    shot(app, "\(site)-\(which)-kb-\(keyboard)-\(look.rawValue)-before")
                    // A menu that did not open (its button's tap landed while the keyboard moved) is asked once more.
                    let (reading, failed) = present(app, path: path, site: site, open: which, look: look, keyboard: keyboard,
                                                    reduceMotion: reduceMotion) {
                        guard let miss = open(app) else { return nil }
                        C.pause(1.0)
                        return open(app) == nil ? nil : miss
                    }
                    shot(app, "\(site)-\(which)-kb-\(keyboard)-\(look.rawValue)-shown")
                    if let failed {
                        miss = failed
                        break
                    }
                    if let reading {
                        readings.append(reading)
                        expectSlide(reading)
                    }
                    miss = dismiss(app, path: path, restingTop: reading?.rest)
                }
                if let miss {
                    shot(app, "\(site)-miss-\(look.rawValue)")
                    XCTFail("\(site), keyboard \(keyboard) (\(look.rawValue)): \(miss)")
                }
                app.terminate()
            }
        }
        attachTable(site, readings)
    }

    // MARK: Composers

    /// The agent chat's + menu > Photos (`ChatComposer`, `lazyPhotosPicker`).
    @MainActor
    func testAgentChatPhotosSlideUp() {
        check("agent-chat", args: ["-cmux-mobile-demo", "disclosure-chat"],
              ready: { app in C.wait(app.navigationBars.buttons["More"].firstMatch, "chat", timeout: 30) },
              raiseKeyboard: { app in
                  if app.keyboards.firstMatch.exists { return nil }
                  let bar = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reply to'")).firstMatch
                  if bar.waitForExistence(timeout: 3) {
                      _ = C.tap(bar, "composer bar")
                      if app.keyboards.firstMatch.waitForExistence(timeout: 8) { C.pause(0.8); return nil }
                  }
                  return Self.keyboardUp(app, field: C.any(app, "chat.composer.field"), "chat composer")
              },
              open: { app in
                  C.steps([
                      { C.tap(app.buttons["Add"].firstMatch, "+ menu") },
                      { Self.menuItem(app, "Photos") },
                  ])
              })
    }

    /// The terminal composer's photo library (`TerminalComposer`, `lazyPhotosPicker`) on the terminal demo page. Its
    /// `photos` / `photoskb` phase opens and closes it twice as the attach menu's Photo Library does
    /// (`showPhotoPicker = true`), with the keyboard down or up; the first open builds the lazy picker. The test goes
    /// around the menu: in the simulator the attach menu ignores XCUITest's tap on its items, on the base as well
    /// (PhotosPickerFirstTapUITests; T53's runs with `ws-terminal-armed` and `ws-terminal-idle`).
    @MainActor
    func testTerminalPhotoLibrarySlidesUp() {
        let site = "terminal"
        var readings: [Reading] = []
        for look in Look.allCases {
            for keyboard in ["down", "up"] {
                let app = launch(["-CmuxMobileTerminalDemo", "-CmuxMobileTerminalDemoPhases", keyboard == "up" ? "photoskb" : "photos"],
                                 look: look, settle: 2)
                let fields = probe(app)
                let path = fields["file"]?.replacingOccurrences(of: "%20", with: " ") ?? ""
                guard !path.isEmpty else {
                    XCTFail("\(site) (\(look.rawValue)): no sheet trace probe (-cmux-mobile-sheet-trace)")
                    app.terminate()
                    continue
                }
                // The demo says "photos ready" 4 s before its first open, the composer on screen for 10 s and more. It
                // asks for the picker on its own clock, in the turn that changes the note: a reading is from before the
                // request only if the note still said "photos ready" after it. A later one (a slow simulator's snapshot)
                // counts the picker the request built, so it is not held against the time before.
                let note = app.staticTexts["debug.terminal-demo"].firstMatch
                let ready = NSPredicate { _, _ in note.exists && note.label == "photos ready" }
                if XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 30) == .completed {
                    let early = probe(app)
                    if note.label == "photos ready" {
                        checkNoLibraryYet(early, "\(site) (\(look.rawValue))")
                    } else {
                        XCTContext.runActivity(named: "\(site) (\(look.rawValue)): the probe was read after the demo's request; "
                                               + "its photo library count is not checked") { _ in }
                    }
                } else {
                    XCTFail("\(site) (\(look.rawValue)): the demo never said photos ready (\(note.exists ? note.label : "no note"))")
                }
                shot(app, "\(site)-first-kb-\(keyboard)-\(look.rawValue)-before")
                let reduceMotion = fields["rm"] == "1"
                var miss: String?
                for (number, which) in ["first", "later"].enumerated() {
                    let settled = NSPredicate { _, _ in Self.settledSheets(path).count > number }
                    let timeout: TimeInterval = number == 0 ? 45 : 20
                    guard XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: settled, object: nil)], timeout: timeout) == .completed else {
                        miss = "the demo's \(which) photo library open did not come to rest"
                        break
                    }
                    shot(app, "\(site)-\(which)-kb-\(keyboard)-\(look.rawValue)-shown")
                    let index = Self.settledSheets(path)[number]
                    if let reading = read(path, episode: index, site: site, open: which, look: look, keyboard: keyboard,
                                          reduceMotion: reduceMotion, tapped: .nan) {
                        readings.append(reading)
                        expectSlide(reading)
                    }
                    if number == 0 {
                        // Between the two opens: the sheet gone, the keyboard as the phase set it.
                        let gone = NSPredicate { _, _ in Self.episodes(path)[index]?.contains { $0.contains(" gone") } ?? false }
                        if XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 8) == .completed {
                            C.pause(1.0)
                            shot(app, "\(site)-later-kb-\(keyboard)-\(look.rawValue)-before")
                        }
                    }
                }
                if let miss {
                    shot(app, "\(site)-miss-\(look.rawValue)")
                    XCTFail("\(site), keyboard \(keyboard) (\(look.rawValue)): \(miss)")
                }
                app.terminate()
            }
        }
        attachTable(site, readings)
    }

    /// New Task's attach menu > Photo Library (`TaskComposerScreen`, `lazyPhotosPicker`). Its prompt takes the
    /// keyboard as the screen opens, so its opens are read with the keyboard up.
    @MainActor
    func testNewTaskPhotosSlideUp() {
        check("new-task", args: ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-fresh-task-setup", "-cmux-mobile-no-restore"],
              keyboards: ["up"],
              ready: { app in
                  C.steps([
                      { C.tap(C.any(app, "workspaces.newTask"), "New Task button") },
                      { C.any(app, "taskComposer.prompt").waitForExistence(timeout: 10) ? nil : "composer did not open" },
                      { let next = app.buttons["Continue"].firstMatch
                        if next.waitForExistence(timeout: 1.5), next.isHittable { next.tap() }
                        C.pause(1.5)
                        return nil },
                  ])
              },
              raiseKeyboard: { app in Self.keyboardUp(app, field: C.any(app, "taskComposer.prompt"), "task prompt") },
              open: { app in
                  C.steps([
                      { C.tap(C.any(app, "taskComposer.attach"), "attach") },
                      { C.tap(C.any(app, "taskComposer.addPhotos"), "Photo Library") },
                  ])
              })
    }

    /// The Chief composer's + > Photos: Messages' photo drawer (`ConversationPhotoSheetController`, UIKit).
    @MainActor
    func testChiefPhotosSlideUp() {
        check("chief", args: ["-cmux-mobile-demo", "chief-open"],
              ready: { app in C.wait(app.buttons["conversation.composer.plus"], "Chief composer", timeout: 30) },
              raiseKeyboard: { app in Self.keyboardUp(app, field: app.textViews["conversation.composer.text"], "Chief composer") },
              open: { app in
                  C.steps([
                      { C.tap(app.buttons["conversation.composer.plus"], "+") },
                      { C.tap(C.any(app, "conversation.apps.photo.on.rectangle"), "Photos") },
                  ])
              })
    }

    /// The agent chat's + menu > Files (`fileImporter`, always attached): the same slide as the photo library.
    @MainActor
    func testAgentChatFilesSlideUp() {
        check("agent-chat-files", args: ["-cmux-mobile-demo", "disclosure-chat"], looks: [.light], keyboards: ["down"],
              ready: { app in C.wait(app.navigationBars.buttons["More"].firstMatch, "chat", timeout: 30) },
              raiseKeyboard: { _ in nil },
              open: { app in
                  C.steps([
                      { C.tap(app.buttons["Add"].firstMatch, "+ menu") },
                      { Self.menuItem(app, "Files") },
                  ])
              })
    }
}
