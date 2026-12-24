import UIKit
import XCTest

/// A bug report, 2026-12-12 (iPhone, screen recording): "there's a bug where the text doesn't appear in the
/// second line once the first line is full." Chief's composer held a video card above its text; the
/// person typed until the draft wrapped, the field grew a line, and the new line stayed blank while the
/// first line kept showing.
///
/// Types into Chief's composer with the real keyboard, a letter at a time, past the wrap, with a
/// video card on the field and without one, in light and dark. After every letter once the draft
/// has wrapped, the field's last line must show ink: text drawn there, not an empty band. Frames
/// at the wrap and at the end are attachments (`second-line~~<case>~~<step>`).
final class ChiefComposerSecondLineUITests: XCTestCase {
    typealias C = UIStateCaptureCase
    typealias Look = UIStateCaptureCase.Look

    static let draft = "launch an agent to perfect the transition animation for every screen"
    static let scenes = "Video, 0:06"

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testSecondLineShowsWithAVideoDark() throws { try run(.dark, video: true) }
    @MainActor func testSecondLineShowsWithAVideoLight() throws { try run(.light, video: true) }
    @MainActor func testSecondLineShowsWithoutAttachmentDark() throws { try run(.dark, video: false) }
    @MainActor func testSecondLineShowsWithoutAttachmentLight() throws { try run(.light, video: false) }
    /// As in the recording: a long word wraps, is selected and deleted (the field back to one line),
    /// a word is selected and deleted again, then the draft is typed past the wrap.
    @MainActor func testSecondLineShowsAfterSelectingAndDeletingWithAVideoDark() throws { try run(.dark, video: true, edits: true) }
    @MainActor func testSecondLineShowsAfterSelectingAndDeletingWithoutAttachmentDark() throws { try run(.dark, video: false, edits: true) }
    @MainActor func testSecondLineShowsAfterSelectingAndDeletingWithAVideoLight() throws { try run(.light, video: true, edits: true) }
    /// An image pasted into the field (edit menu Paste) as the card, then the same edits.
    @MainActor func testSecondLineShowsAfterSelectingAndDeletingWithAPastedImageLight() throws {
        try run(.light, video: false, edits: true, paste: true)
    }
    @MainActor func testSecondLineShowsAfterSelectingAndDeletingWithAPastedImageDark() throws {
        try run(.dark, video: false, edits: true, paste: true)
    }
    /// The video still preparing the whole time, its ring ticking (`-cmux-mobile-video-hold-preparing`),
    /// as the reported 13 s recording was during typing: each tick redraws the card beside the text.
    @MainActor func testSecondLineShowsBesideAPreparingVideoDark() throws { try run(.dark, video: true, preparing: true) }
    @MainActor func testSecondLineShowsBesideAPreparingVideoLight() throws { try run(.light, video: true, preparing: true) }
    @MainActor func testSecondLineShowsAfterSelectingAndDeletingBesideAPreparingVideoDark() throws {
        try run(.dark, video: true, edits: true, preparing: true)
    }
    /// The agent chat's composer (its own growing text view, `ChatComposerField`) past the same wrap.
    @MainActor func testAgentChatSecondLineShowsDark() throws { try agentChat(.dark) }
    @MainActor func testAgentChatSecondLineShowsLight() throws { try agentChat(.light) }

    @MainActor
    private func agentChat(_ look: Look) throws {
        let name = "agent-chat-\(look.rawValue)"
        XCUIDevice.shared.appearance = look.device
        defer { XCUIDevice.shared.appearance = .light }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-demo", "kbd-chat"]
        app.launch()
        defer { app.terminate() }
        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 30) { app.buttons["agentChat.composer.collapsed"].firstMatch.tap() }
        try require(field.waitForExistence(timeout: 10), "the agent chat's composer", app)
        if !app.keyboards.firstMatch.exists { field.tap() }
        try require(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard", app)
        try type(app, field, Self.draft, name, bottomPadding: 0)
    }

    // MARK: Flow

    @MainActor
    private func run(_ look: Look, video: Bool, edits: Bool = false, paste: Bool = false, preparing: Bool = false) throws {
        let card = video ? (preparing ? "preparing" : "video") : paste ? "pasted" : "plain"
        let name = "\(card)\(edits ? "-edits" : "")-\(look.rawValue)"
        XCUIDevice.shared.appearance = look.device
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.appearance = .light }
        let app = XCUIApplication()
        app.resetAuthorizationStatus(for: .photos)
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-demo", "chief-videos"]
        if preparing { app.launchArguments += ["-cmux-mobile-video-hold-preparing", "YES"] }
        app.launch()
        defer { app.terminate() }
        _ = app.wait(for: .runningForeground, timeout: 20)
        try allowPhotos(app)
        let field = app.textViews["conversation.composer.text"]
        try require(field.waitForExistence(timeout: 30), "Chief's composer", app)
        if video {
            try attachVideo(app, name, preparing: preparing)
        }
        try require(C.showKeyboard(app, field: field, "Chief composer") == nil, "the keyboard", app)
        if paste { try pasteImage(app, field, name) }
        var draft = Self.draft
        if edits {
            try selectAndDelete(app, field, name)
            draft = String(Self.draft.dropFirst("launch an agent to perfect ".count))
        }
        try type(app, field, draft, name, bottomPadding: 10)
        if preparing {
            let card = app.descendants(matching: .any).matching(identifier: "conversation.composer.attachment").firstMatch
            XCTAssertTrue((card.label).localizedCaseInsensitiveContains("preparing"),
                          "\(name): the card still prepares at the end (\(card.label))")
        }
    }

    /// Types `draft` a letter at a time; from two letters after the wrap, the field's last line
    /// (above `bottomPadding`) must hold ink.
    @MainActor
    private func type(_ app: XCUIApplication, _ field: XCUIElement, _ draft: String, _ name: String, bottomPadding: CGFloat) throws {
        let oneLine = field.frame
        var wrappedAt: Int?
        for (index, character) in draft.enumerated() {
            field.typeText(String(character))
            let frame = field.frame
            if wrappedAt == nil, frame.height > oneLine.height + 12 {
                wrappedAt = index
                keep(app, "\(name)~~wrapped")
            }
            // From two letters after the wrap: the word that moved down is on the new line.
            guard let wrapped = wrappedAt, index >= wrapped + 2, index <= wrapped + 14 else { continue }
            let shot = XCUIScreen.main.screenshot()
            let ink = lastLineInk(shot, field: frame, appWidth: app.frame.width, bottomPadding: bottomPadding)
            if ink < 18 {
                keep(app, "\(name)~~blank-at-\(index)")
                XCTFail("\(name): after \"\(draft.prefix(index + 1))\" the field (\(frame)) grew a line but its last line is blank (ink in \(ink) columns)")
                return
            }
        }
        try require(wrappedAt != nil, "the draft wrapped to a second line", app)
        keep(app, "\(name)~~end")
    }

    /// A copied image pasted into the empty field from its edit menu: Chief attaches it as a card.
    @MainActor
    private func pasteImage(_ app: XCUIApplication, _ field: XCUIElement, _ name: String) throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 600)).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 600))
        }
        UIPasteboard.general.image = image
        field.press(forDuration: 1.0)
        let paste = app.menuItems["Paste"].firstMatch
        try require(paste.waitForExistence(timeout: 10), "the edit menu's Paste", app)
        paste.tap()
        let card = app.descendants(matching: .any).matching(identifier: "conversation.composer.attachment").firstMatch
        try require(card.waitForExistence(timeout: 20), "the pasted image's card on the composer", app)
        C.pause(1)
        keep(app, "\(name)~~pasted-card")
    }

    /// "launch an agent to perfect", then a long word that wraps to a second line; the word selected
    /// (double tap, the edit menu up) and deleted, so the field is one line again; " sfar" typed,
    /// selected and deleted too. Leaves "launch an agent to perfect " with the caret at its end.
    @MainActor
    private func selectAndDelete(_ app: XCUIApplication, _ field: XCUIElement, _ name: String) throws {
        field.typeText("launch an agent to perfect ")
        let oneLine = field.frame.height
        field.typeText("ddudjdcufududududtthetransitiosnin")
        try require(field.frame.height > oneLine + 12, "the long word wrapped to a second line", app)
        keep(app, "\(name)~~long-word")
        // The long word is the last line: double tap it to select it.
        field.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: 40, dy: field.frame.height - 20)).doubleTap()
        C.pause(1)
        keep(app, "\(name)~~long-word-selected")
        app.keys["delete"].tap()
        C.pause(0.5)
        try require(abs(field.frame.height - oneLine) < 2, "the field back to one line (\(field.frame.height))", app)
        field.typeText("sfar")
        let end = field.frame
        field.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: end.width - 70, dy: end.height / 2)).doubleTap()
        C.pause(1)
        keep(app, "\(name)~~sfar-selected")
        app.keys["delete"].tap()
        C.pause(0.5)
        let value = field.value as? String ?? ""
        if !value.hasSuffix(" ") { field.typeText(" ") }
        keep(app, "\(name)~~after-edits")
    }

    // MARK: Pixels

    /// Columns of the field's last line that hold ink: a pixel far from the band's background.
    /// The caret is at most a few columns.
    private func lastLineInk(_ shot: XCUIScreenshot, field: CGRect, appWidth: CGFloat, bottomPadding: CGFloat) -> Int {
        guard let cg = shot.image.cgImage else { return 0 }
        let scale = CGFloat(cg.width) / appWidth
        let width = cg.width, height = cg.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0 }
        func luma(_ x: Int, _ y: Int) -> Double {
            let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
            return 0.2126 * Double(bytes[i]) + 0.7152 * Double(bytes[i + 1]) + 0.0722 * Double(bytes[i + 2])
        }
        // The last line: the 20 pt above the field's bottom padding, a few points in from each edge.
        let top = Int((field.maxY - bottomPadding - 20 + 3) * scale), bottom = Int((field.maxY - bottomPadding - 3) * scale)
        let left = Int((field.minX + 1) * scale), right = Int((field.maxX - 1) * scale)
        guard bottom > top, right > left else { return 0 }
        var samples: [Double] = []
        for x in stride(from: left, to: right, by: 3) { samples.append(luma(x, top)); samples.append(luma(x, bottom)) }
        let background = samples.sorted()[samples.count / 2]
        var columns = 0
        for x in left..<right where (top...bottom).contains(where: { abs(luma(x, $0) - background) > 70 }) {
            columns += 1
        }
        return Int(CGFloat(columns) / scale)
    }

    // MARK: Steps

    /// The demo saves its sample videos once Photos access is answered: Allow Full Access.
    @MainActor
    private func allowPhotos(_ app: XCUIApplication) throws {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = NSPredicate(format: "identifier == 'kTCCServicePhotos-allow-button' OR label BEGINSWITH 'Allow Full Access'")
        let button = springboard.alerts.buttons.matching(allow).firstMatch
        try require(button.waitForExistence(timeout: 30), "the Photos access alert", springboard)
        button.tap()
        for _ in 0..<4 {
            C.pause(1.5)
            let again = springboard.alerts.buttons.matching(allow).firstMatch
            if again.exists { again.tap() } else { break }
        }
    }

    /// The 0:06 sample picked in the Photos drawer: its card on the field, then the drawer closed.
    @MainActor
    private func attachVideo(_ app: XCUIApplication, _ name: String, preparing: Bool) throws {
        let plus = app.buttons["conversation.composer.plus"]
        try require(plus.waitForExistence(timeout: 30), "the composer's +", app)
        try require(C.tap(plus, "+") == nil, "+ tapped", app)
        try require(C.tap(C.any(app, "conversation.apps.photo.on.rectangle"), "Photos") == nil, "the apps menu's Photos", app)
        let drawer = C.any(app, "conversation.photoDrawer")
        try require(drawer.waitForExistence(timeout: 15), "the Photos drawer", app)
        let cell = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.photo.' AND label == %@", Self.scenes)).firstMatch
        try require(cell.waitForExistence(timeout: 90), "the drawer's 0:06 video", app)
        cell.tap()
        let ready = preparing ? NSPredicate(format: "label CONTAINS[c] 'preparing'") : NSPredicate(format: "label == %@", Self.scenes)
        let card = app.descendants(matching: .any).matching(identifier: "conversation.composer.attachment").matching(ready).firstMatch
        try require(card.waitForExistence(timeout: 60), "the video's card on the composer (\(preparing ? "preparing" : "ready"))", app)
        for _ in 0..<3 where drawer.exists {
            drawer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.01))
                .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99)))
            let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: drawer)
            if XCTWaiter().wait(for: [gone], timeout: 4) == .completed { break }
        }
        try require(!drawer.exists, "the drawer closed", app)
        keep(app, "\(name)~~card")
    }

    @MainActor
    private func keep(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "second-line~~\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func require(_ ok: Bool, _ what: String, _ app: XCUIApplication) throws {
        guard !ok else { return }
        keep(app, "miss-\(what.replacingOccurrences(of: " ", with: "-"))")
        throw Miss(what: what)
    }

    struct Miss: LocalizedError {
        let what: String
        var errorDescription: String? { "missing: \(what)" }
    }
}
