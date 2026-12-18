import UIKit
import XCTest

/// T50 (Aziz, 2026-12-05): "when a tab I'm using or workspace I'm using closes while I'm using it on
/// the iOS app, handle it gracefully in the UX". The `closed-*` demos (DemoDriver+ClosedUnderYou)
/// put a page in a state, then the Mac closes what it shows the way the live link delivers it: the
/// close event, then the Mac's list without it.
///
/// What every close must do: the page lands at once (the tab the Mac's own close lands on, or back
/// to Workspaces when the workspace went), never a blank page or a 10 s wait on a stale frame; the
/// top toast says what closed and where, once; text the person typed and did not send is offered
/// back (Copy Text); the keyboard goes. A Mac that only went away (asleep) closes nothing.
final class ClosedUnderYouUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// Typing in a terminal (keyboard up, text in the composer) when the Mac closes its tab: the
    /// page moves to the next tab within a few seconds, the keyboard goes, and the toast says
    /// "“server” was closed on Mac Studio" with Copy Text for what was typed.
    @MainActor func testTerminalTabClosedWhileTypingLandsAtOnceAndKeepsTheText() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-terminal-typing", dark: dark)
            let field = app.textViews["terminal.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(mode): the terminal page opened\n\(app.debugDescription)")
            XCTAssertEqual(selectedTab(app), "t-strip-solo", "\(mode): it opened on “server”")
            field.tap()
            field.typeText("npm run deploy")
            attach(app, "typing-\(mode)-1-typing")
            let notice = closeNotice(app)
            XCTAssertTrue(notice.waitForExistence(timeout: 8), "\(mode): the close is said at once, not after a 10 s hold")
            XCTAssertTrue(text(app, "“server” was closed on Mac Studio").exists, "\(mode): what closed, and where\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons["closed.notice.copy"].exists, "\(mode): the unsent text is offered back")
            XCTAssertEqual(selectedTab(app), "t-strip-tests", "\(mode): the page went to the next tab, as the Mac's close does")
            XCTAssertFalse(chipExists(app, "t-strip-solo"), "\(mode): the closed tab left the strip")
            waitForKeyboard(app, shown: false, "\(mode): the keyboard went with the closed page")
            attach(app, "typing-\(mode)-2-landed")
            app.buttons["closed.notice.copy"].tap()
            XCTAssertTrue(waitGone(notice, 4), "\(mode): Copy Text takes the notice away")
            attach(app, "typing-\(mode)-3-copied")
            app.terminate()
        }
    }

    /// A real split can hide the list. The simulated Mac waits for a draft,
    /// so the close arrives while the sidebar is hidden and the keyboard is up.
    @MainActor func testIPadRevealsHiddenListWhenTheWorkspaceCloses() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Requires an iPad split")
        let app = launch("closed-workspace-draft", dark: true)
        defer { app.terminate() }
        let toggle = app.buttons["workspace.sidebarToggle"]
        let row = app.buttons["MobileWorkspaceRow-ws-cmux"]
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(toggle.wait(for: \.isHittable, toEqual: true, timeout: 30))
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 10))
        toggle.tap()
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: false, timeout: 10))
        // The demo has already focused the composer. Type through that keyboard
        // to check that hiding the list preserved focus and the typed draft.
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        app.typeText("unsent")
        attach(app, "hidden-list-before-close")
        XCTAssertTrue(waitGone(app.descendants(matching: .any)["workspace.ws-strip"].firstMatch, 15))
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["closed.notice.copy"].waitForExistence(timeout: 5), app.debugDescription)
        waitForKeyboard(app, shown: false, "Closing the page dismisses its keyboard")
        attach(app, "restored-list-after-close")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["workspace.ws-cmux"].firstMatch.waitForExistence(timeout: 10))
    }

    /// The shown terminal is the first tab of its pane and the Mac closes it: the page lands on the
    /// next tab of that pane (as the Mac's close does), and that tab's page draws (its composer and
    /// key row are there and can be tapped), not a black page under the top bar until another tab
    /// is opened (seen on a real Mac and phone when the landing ran inside an animation).
    @MainActor func testLandingOnTheNextTabOfItsPaneDrawsThatPage() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-terminal-next", dark: dark)
            let field = app.textViews["terminal.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(mode): the terminal page opened\n\(app.debugDescription)")
            XCTAssertEqual(selectedTab(app), "t-strip-solo", "\(mode): it opened on “server”, the first tab of its pane")
            attach(app, "next-\(mode)-1-before")
            // One query for the notice's words: a notice with no unsent text goes after 6 s, and on a
            // loaded simulator host a second query can come after it went.
            XCTAssertTrue(text(app, "“server” was closed on Mac Studio").waitForExistence(timeout: 12),
                          "\(mode): the close is said at once, what closed\n\(app.debugDescription)")
            XCTAssertTrue(waitFor(5) { self.selectedTab(app) == "t-strip-tests" }, "\(mode): the next tab of the pane, not \(self.selectedTab(app) ?? "none")")
            XCTAssertTrue(waitFor(5) { field.exists && field.isHittable }, "\(mode): the landed page draws its composer\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons["terminal.key.keyboard"].exists, "\(mode): and its key row")
            let window = app.windows.firstMatch.frame
            XCTAssertTrue(window.contains(field.frame), "\(mode): on screen, not on a page beside it (\(field.frame) in \(window))")
            attach(app, "next-\(mode)-2-landed")
            app.terminate()
        }
    }

    /// An agent chat showing an approval when the Mac closes its tab: the chat goes at once (no
    /// 10 s wait, no "closed" card) to the tab beside it, and the toast says so.
    @MainActor func testChatTabClosedWithApprovalShowingLandsAtOnce() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-chat-approval", dark: dark)
            let page = app.descendants(matching: .any)["workspace.ws-cmux"].firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 30), "\(mode): the cmux workspace opened\n\(app.debugDescription)")
            XCTAssertTrue(waitFor(10) { self.selectedTab(app) == "t-claude" }, "\(mode): it opened on the Claude chat")
            attach(app, "chat-\(mode)-1-approval")
            XCTAssertTrue(text(app, "“Claude” was closed on Mac Studio").waitForExistence(timeout: 10),
                          "\(mode): the close is said at once, what closed\n\(app.debugDescription)")
            XCTAssertNotEqual(selectedTab(app), "t-claude", "\(mode): the page left the closed chat")
            XCTAssertFalse(chipExists(app, "t-claude"), "\(mode): the closed chat left the strip")
            XCTAssertFalse(app.staticTexts["Tab closed"].exists, "\(mode): no closed card")
            attach(app, "chat-\(mode)-2-landed")
            app.terminate()
        }
    }

    /// The Mac closes the workspace while the person is in one of its tabs: back to Workspaces at
    /// once (never a blank page), the list says "“strip” was closed on Mac Studio", and the row
    /// leaves the list.
    @MainActor func testWorkspaceClosedFromInsideATabGoesBackToWorkspaces() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-workspace-tab", dark: dark)
            let page = app.descendants(matching: .any)["workspace.ws-strip"].firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 30), "\(mode): the strip workspace opened\n\(app.debugDescription)")
            attach(app, "workspace-\(mode)-1-open")
            // The list's notice shows only once the page has gone back (`WorkspacesScreen`).
            XCTAssertTrue(text(app, "“strip” was closed on Mac Studio").waitForExistence(timeout: 15),
                          "\(mode): back to Workspaces, which says what closed, in its words\n\(app.debugDescription)")
            XCTAssertTrue(waitGone(page, 5), "\(mode): the closed workspace's page went back")
            attach(app, "workspace-\(mode)-2-back")
            XCTAssertTrue(waitGone(app.buttons["MobileWorkspaceRow-ws-strip"], 5), "\(mode): its row left the list")
            attach(app, "workspace-\(mode)-3-row-gone")
            app.terminate()
        }
    }

    /// The Mac closes the workspace's only tab, and with it the workspace (one commit): back to
    /// Workspaces, with the notice; no new tab is opened on the Mac to fill the empty page.
    @MainActor func testLastTabClosingTakesItsWorkspaceBack() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-last-tab", dark: dark)
            let page = app.descendants(matching: .any)["workspace.ws-design"].firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 30), "\(mode): the design workspace opened\n\(app.debugDescription)")
            attach(app, "last-tab-\(mode)-1-open")
            XCTAssertTrue(text(app, "“design system” was closed on Mac Studio").waitForExistence(timeout: 15),
                          "\(mode): back to Workspaces, which names the workspace\n\(app.debugDescription)")
            XCTAssertTrue(waitGone(page, 5), "\(mode): the page went back")
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Opening a")).firstMatch.exists,
                           "\(mode): no new tab was opened to fill it")
            attach(app, "last-tab-\(mode)-2-back")
            app.terminate()
        }
    }

    /// A Mac that keeps the emptied workspace (an older Mac): the last tab closing still goes
    /// back to Workspaces, saying which tab closed; the workspace's row stays (it is still there).
    @MainActor func testLastTabClosingOnAMacThatKeepsTheWorkspaceGoesBack() {
        let app = launch("closed-last-tab-empty", dark: false)
        let page = app.descendants(matching: .any)["workspace.ws-design"].firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 30), "the design workspace opened\n\(app.debugDescription)")
        XCTAssertTrue(text(app, "“zsh” was closed on Mac Studio").waitForExistence(timeout: 15), "back to Workspaces, which names the tab\n\(app.debugDescription)")
        XCTAssertTrue(waitGone(page, 5), "back to Workspaces, not an empty page")
        XCTAssertTrue(app.buttons["MobileWorkspaceRow-ws-design"].exists, "the kept workspace stays listed")
        attach(app, "last-tab-kept-1-back")
        app.terminate()
    }

    /// The tab closes while the app is in the background: on return the page already shows the
    /// tab it landed on (no replayed motion), and the notice with the unsent text is still there.
    @MainActor func testClosedWhileInTheBackgroundShowsTheLandingOnReturn() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-background", dark: dark)
            let field = app.textViews["terminal.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(mode): the terminal page opened\n\(app.debugDescription)")
            XCTAssertTrue(waitFor(10) { (field.value as? String ?? "").contains("git push") }, "\(mode): the draft is in the composer")
            attach(app, "background-\(mode)-1-draft")
            XCUIDevice.shared.press(.home)
            Thread.sleep(forTimeInterval: 6)
            app.activate()
            XCTAssertTrue(closeNotice(app).waitForExistence(timeout: 10), "\(mode): the notice waits for the person\n\(app.debugDescription)")
            XCTAssertTrue(text(app, "“server” was closed on Mac Studio").exists, "\(mode): what closed")
            XCTAssertTrue(app.buttons["closed.notice.copy"].exists, "\(mode): with the unsent text")
            XCTAssertEqual(selectedTab(app), "t-strip-tests", "\(mode): already on the tab it landed on")
            attach(app, "background-\(mode)-2-returned")
            // A notice that holds unsent text stays until the person acts on it.
            Thread.sleep(forTimeInterval: 13)
            XCTAssertTrue(closeNotice(app).exists, "\(mode): the unsent text is not dropped on a timer")
            app.terminate()
        }
    }

    /// Not a close: the Mac goes to sleep, a list without the tab comes while it is away, and it
    /// comes back with the tab. Nothing moves and nothing is said (it passes on the base too:
    /// a guard that the fix does not take a disconnect for a close).
    @MainActor func testDisconnectIsNotAClose() {
        let app = launch("closed-disconnect", dark: false)
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the terminal page opened\n\(app.debugDescription)")
        XCTAssertEqual(selectedTab(app), "t-strip-solo")
        // The demo's Mac goes away 4 s in, stays away 15 s with the tab missing, then comes back.
        for second in 0..<24 {
            XCTAssertFalse(closeNotice(app).exists, "\(second) s: a Mac that went away closed nothing")
            XCTAssertEqual(selectedTab(app), "t-strip-solo", "\(second) s: the page stays on its tab while the Mac is away")
            if second % 8 == 6 { attach(app, "disconnect-\(second)s") }
            Thread.sleep(forTimeInterval: 1)
        }
        XCTAssertTrue(chipExists(app, "t-strip-solo"), "the tab is still listed after the Mac came back")
        app.terminate()
    }

    /// The notice at the largest accessibility text size (AX5), light and dark: it wraps, Copy Text
    /// stays reachable, and VoiceOver reads it as one element saying what closed and where (the
    /// accessibility tree is attached beside the still).
    @MainActor func testNoticeAtTheLargestTextSize() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-terminal-draft", dark: dark,
                             extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
            let notice = closeNotice(app)
            XCTAssertTrue(notice.waitForExistence(timeout: 30), "\(mode): the notice shows\n\(app.debugDescription)")
            XCTAssertTrue(text(app, "“server” was closed on Mac Studio").exists, "\(mode): what closed, and where, at AX5")
            let copy = app.buttons["closed.notice.copy"]
            XCTAssertTrue(copy.exists && copy.isHittable, "\(mode): Copy Text stays reachable at AX5")
            // The still shows where it settled: the closed chip gone and the toast's glass drawn
            // (the recording has the motion).
            XCTAssertTrue(waitFor(5) { !self.chipExists(app, "t-strip-solo") }, "\(mode): the closed tab left the strip")
            Thread.sleep(forTimeInterval: 1)
            attach(app, "ax5-\(mode)-notice")
            attachText("ax5-\(mode)-accessibility-tree", app.debugDescription)
            app.terminate()
        }
    }

    /// Every other permutation of the audit, light and dark, each with a still of where it landed:
    /// a shell that exited (close on exit), scrolled back, a browser page, the overview grid, the
    /// workspace closed on a chat page, with a draft, under a sheet (rename, palette, new tab), a
    /// tab then its workspace in a burst, a close missed while reconnecting, this phone's own close
    /// (says nothing) and a chat opened over the Chief tab's root (from Home until 2026-12-06).
    @MainActor func testEveryOtherPermutationLandsAndSaysSo() {
        continueAfterFailure = true
        struct Scene {
            let demo: String
            /// The line the person reads after (nil: nothing may be said).
            let line: String?
            /// Where it lands: a tab of the strip, or "workspaces" (back to the list), or nil.
            let lands: String?
            var types: Bool = false
            var within: TimeInterval = 20
        }
        let scenes = [
            Scene(demo: "closed-terminal-exit", line: "“server” closed when its process exited", lands: "t-strip-tests"),
            Scene(demo: "closed-terminal-scrolled", line: "“server” was closed on Mac Studio", lands: "t-strip-tests"),
            Scene(demo: "closed-browser", line: "“Swift docs” was closed on Mac Studio", lands: "t-strip-long"),
            Scene(demo: "closed-overview", line: "“server” was closed on Mac Studio", lands: nil),
            Scene(demo: "closed-workspace-page", line: "“cmux” was closed on Mac Studio", lands: "workspaces"),
            Scene(demo: "closed-workspace-draft", line: "“strip” was closed on Mac Studio", lands: "workspaces", types: true),
            Scene(demo: "closed-workspace-rename", line: "“strip” was closed on Mac Studio", lands: "workspaces"),
            Scene(demo: "closed-workspace-palette", line: "“strip” was closed on Mac Studio", lands: "workspaces"),
            Scene(demo: "closed-workspace-newtab", line: "“strip” was closed on Mac Studio", lands: "workspaces"),
            Scene(demo: "closed-burst", line: "“strip” was closed on Mac Studio", lands: "workspaces"),
            Scene(demo: "closed-reconnecting", line: "“server” is no longer on Mac Studio", lands: "t-strip-tests", within: 40),
            Scene(demo: "closed-this-phone", line: nil, lands: nil, within: 12),
            Scene(demo: "closed-agent-home", line: "“Claude” was closed on Mac Studio", lands: nil),
        ]
        for scene in scenes {
            for dark in [false, true] {
                let mode = dark ? "dark" : "light"
                let name = "\(scene.demo)-\(mode)"
                let app = launch(scene.demo, dark: dark)
                if scene.types {
                    let field = app.textViews["terminal.composer.field"]
                    XCTAssertTrue(field.waitForExistence(timeout: 30), "\(name): the terminal page opened")
                    field.tap()
                    field.typeText("rm -rf build && make")
                }
                if let line = scene.line {
                    let said = text(app, line)
                    XCTAssertTrue(said.waitForExistence(timeout: scene.within), "\(name): says \(line)\n\(app.debugDescription)")
                    if scene.types { XCTAssertTrue(app.buttons["closed.notice.copy"].exists, "\(name): the unsent text is offered back") }
                    switch scene.lands {
                    case "workspaces"?:
                        XCTAssertTrue(waitFor(5) { !app.descendants(matching: .any)["tabs.strip"].firstMatch.exists },
                                      "\(name): back to the list, no page left over")
                    case let tab?:
                        XCTAssertTrue(waitFor(5) { self.selectedTab(app) == tab }, "\(name): landed on \(tab), not \(self.selectedTab(app) ?? "none")")
                    case nil:
                        break
                    }
                    if !scene.types { waitForKeyboard(app, shown: false, "\(name): no keyboard left up") }
                } else {
                    // This phone's own close: nothing to say.
                    let end = Date().addingTimeInterval(scene.within)
                    while Date() < end {
                        XCTAssertFalse(closeNotice(app).exists, "\(name): its own close says nothing")
                        Thread.sleep(forTimeInterval: 1)
                    }
                }
                // Settled: the landing's and the toast's motion are over (the recording has them).
                Thread.sleep(forTimeInterval: 1)
                attach(app, "tour-\(name)")
                app.terminate()
            }
        }
    }

    /// T64 (Aziz, 2026-12-07): "the symbol next to the top toast notification is better off being a
    /// triangle /!\ as it's simpler and more familiar". Every close notice leads with the warning
    /// triangle, read as "Warning" by VoiceOver (never the symbol's name), wherever it shows: a tab
    /// on its page, the workspace on the list, a program that ended, one holding unsent text (Copy
    /// Text), the overview grid, and the app's top toast over the Chief tab. Light and dark; each
    /// saves the screen and a crop of the toast.
    @MainActor func testEveryNoticeLeadsWithTheWarningTriangle() {
        continueAfterFailure = true
        let scenes: [(demo: String, name: String, line: String)] = [
            ("closed-terminal-next", "tab", "“server” was closed on Mac Studio"),
            ("closed-workspace-tab", "workspace", "“strip” was closed on Mac Studio"),
            ("closed-terminal-exit", "program-exited", "“server” closed when its process exited"),
            ("closed-terminal-draft", "copy-text", "“server” was closed on Mac Studio"),
            ("closed-overview", "grid", "“server” was closed on Mac Studio"),
            ("closed-agent-home", "app-toast", "“Claude” was closed on Mac Studio"),
        ]
        for scene in scenes {
            for dark in [false, true] {
                let name = "\(scene.name)-\(dark ? "dark" : "light")"
                let app = launch(scene.demo, dark: dark)
                // One query for the words: a notice with no unsent text goes after 6 s.
                let said = text(app, scene.line)
                guard said.waitForExistence(timeout: 20) else {
                    XCTFail("\(name): says \(scene.line)\n\(app.debugDescription)")
                    app.terminate()
                    continue
                }
                let notice = closeNotice(app)
                let toast = notice.exists ? notice : said
                attachToast(app, toast, "triangle-\(name)")
                assertLeadsWithWarning(app, toast, name)
                if scene.name == "copy-text" {
                    XCTAssertTrue(app.buttons["closed.notice.copy"].exists, "\(name): Copy Text beside the triangle")
                }
                app.terminate()
            }
        }
    }

    /// The other toasts that warn (T64), the same triangle read as "Warning": a chat's send that did
    /// not go (it used a circle), Chief that could not start (a speech bubble), and a terminal whose
    /// Mac is offline (already the triangle; now read as "Warning"). Light and dark, with crops.
    @MainActor func testOtherWarningToastsLeadWithTheSameTriangle() {
        continueAfterFailure = true
        let scenes: [(demo: String, name: String, id: String, extra: [String])] = [
            ("page-notice-agent-error", "chat-send-failed", "agentChat.clientError", []),
            ("chief-unavailable", "chief-unavailable", "chief.unavailable", ["-cmuxMobile.chief.aiSharingConsent", "YES"]),
            ("page-notice-terminal-offline", "terminal-mac-offline", "terminal.connectionLine", []),
        ]
        for scene in scenes {
            for dark in [false, true] {
                let name = "\(scene.name)-\(dark ? "dark" : "light")"
                let app = launch(scene.demo, dark: dark, extra: scene.extra)
                let toast = app.descendants(matching: .any)[scene.id].firstMatch
                if !toast.waitForExistence(timeout: 12) { app.passFirstRunSetup(appearTimeout: 2) }
                guard toast.waitForExistence(timeout: 30) else {
                    XCTFail("\(name): the toast \(scene.id) shows\n\(app.debugDescription)")
                    app.terminate()
                    continue
                }
                attachToast(app, toast, "triangle-\(name)")
                assertLeadsWithWarning(app, toast, name)
                app.terminate()
            }
        }
    }

    // MARK: Helpers

    /// The toast's leading symbol is the triangle labeled "Warning": the toast that combines its
    /// lines reads "Warning, …"; one with a button holds it as its own element; the app's one-line
    /// toast puts it beside the text. No element reads the symbol's name.
    @MainActor
    private func assertLeadsWithWarning(_ app: XCUIApplication, _ toast: XCUIElement, _ name: String) {
        let warning = NSPredicate(format: "label == %@ OR label BEGINSWITH %@", "Warning", "Warning,")
        let reads = toast.label.hasPrefix("Warning") || toast.descendants(matching: .any).matching(warning).firstMatch.exists
            || app.images.matching(warning).firstMatch.exists
        XCTAssertTrue(reads, "\(name): the toast leads with the triangle, read as Warning (toast: \(toast.label))\n\(app.debugDescription)")
        let named = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "exclamation")).firstMatch
        XCTAssertFalse(named.exists, "\(name): VoiceOver never reads the symbol's name")
    }

    /// The screen, and a full-width band of it around the toast (the toast in place, for the PR).
    @MainActor
    private func attachToast(_ app: XCUIApplication, _ toast: XCUIElement, _ name: String) {
        // Past the toast's entrance (snappy, 0.35 s), well inside its 6 s.
        Thread.sleep(forTimeInterval: 0.6)
        let frame = toast.frame
        let window = app.windows.firstMatch.frame
        let shot = app.screenshot()
        let screen = XCTAttachment(screenshot: shot)
        screen.name = "\(name)-screen"
        screen.lifetime = .keepAlways
        add(screen)
        guard let image = shot.image.cgImage, !frame.isEmpty, window.width > 0 else { return }
        let scale = CGFloat(image.width) / window.width
        let top = max(0, frame.minY - 16)
        let band = CGRect(x: 0, y: top * scale, width: CGFloat(image.width), height: (min(window.maxY, frame.maxY + 16) - top) * scale).integral
        guard let cropped = image.cropping(to: band) else { return }
        let crop = XCTAttachment(image: UIImage(cgImage: cropped))
        crop.name = "\(name)-toast"
        crop.lifetime = .keepAlways
        add(crop)
    }

    @MainActor
    private func attachText(_ name: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor private func launch(_ demo: String, dark: Bool, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-cmux-mobile-demo", demo] + extra
        app.launch()
        return app
    }

    @MainActor
    private func closeNotice(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["closed.notice"].firstMatch
    }

    /// A line on screen: a static text, or the toast that combines its lines into one element.
    @MainActor
    private func text(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// The strip's selected chip's tab id.
    @MainActor
    private func selectedTab(_ app: XCUIApplication) -> String? {
        chips(app).first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    @MainActor
    private func chipExists(_ app: XCUIApplication, _ id: String) -> Bool {
        chips(app).contains { $0.identifier == "tabs.strip.chip.\(id)" }
    }

    @MainActor
    private func chips(_ app: XCUIApplication) -> [XCUIElementSnapshot] {
        guard let root = try? app.descendants(matching: .any)["tabs.strip"].firstMatch.snapshot() else { return [] }
        var found: [XCUIElementSnapshot] = []
        func walk(_ node: XCUIElementSnapshot) {
            if node.identifier.hasPrefix("tabs.strip.chip.") { found.append(node) }
            node.children.forEach(walk)
        }
        walk(root)
        return found
    }

    @MainActor
    private func waitFor(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return condition()
    }

    @MainActor
    private func waitGone(_ element: XCUIElement, _ seconds: TimeInterval) -> Bool {
        waitFor(seconds) { !element.exists }
    }

    @MainActor
    private func waitForKeyboard(_ app: XCUIApplication, shown: Bool, _ message: String) {
        XCTAssertTrue(waitFor(3) { (app.keyboards.count > 0) == shown }, message)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
