import UIKit
import XCTest

/// Linux on this iPhone (DevSwitch `onboarding.ondeviceLinux`): setup's page right before Connect your Mac is a
/// real cmux workspace with a terminal tab on the guest's console. Linux boots in it (v86 in WebKit), a command
/// typed in the composer runs in it, the agent tab is a chat, and the page moves on to Connect your Mac. Runs on
/// the DEBUG mock account (the agent's model is then out of reach, which is its error state); each state is
/// captured in light and dark.
final class OnDeviceLinuxUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
        super.tearDown()
    }

    @MainActor
    func testLinuxBootsInATerminalTabAndRunsACommand() throws {
        for look in ["dark", "light"] {
            let app = launch(look)
            defer { app.terminate() }
            XCTAssertTrue(app.descendants(matching: .any)["ondevice-linux.screen"].waitForExistence(timeout: 30),
                          "\(look): Linux on this iPhone opens\n\(app.debugDescription)")
            capture("loading", look)
            // The tab strip names the terminal's program; the composer sends to the guest's shell.
            let composer = app.textViews["terminal.composer.field"].firstMatch
            XCTAssertTrue(composer.waitForExistence(timeout: 30), "\(look): the terminal's composer\n\(app.debugDescription)")
            // Booting: the kernel's log streams in, then the bootstrap clears it for the welcome and prompt.
            if waitForScreen(app, containing: "Linux version", timeout: 60) { capture("booting", look) }
            XCTAssertTrue(waitForScreen(app, containing: "Linux on this iPhone", timeout: 180),
                          "\(look): the shell's welcome (screen: \(screen(app)))")
            // Setup's own bar: what the page is and the way on, under the workspace.
            XCTAssertTrue(app.buttons["setup.linux.next"].isHittable, "\(look): Connect Mac shows\n\(app.debugDescription)")
            // In the bar's row, not pushed under the page (a top inset once drew it there). The chip
            // runs partly under the bar's Tabs, so XCUITest never calls it hittable: its frame says it.
            let agentChip = app.buttons["tabs.strip.chip.ondevice-linux-agent"]
            let bar = app.navigationBars.firstMatch.frame
            XCTAssertTrue(agentChip.exists && agentChip.frame.midY > bar.minY && agentChip.frame.midY < bar.maxY,
                          "\(look): the tab strip shows in the bar's row\n\(app.debugDescription)")
            capture("ready", look)
            composer.tap()
            composer.typeText("uname -sr; echo \"answer: $((6*7))\"; ls /bin | wc -l")
            app.buttons["terminal.composer.send"].tap()
            XCTAssertTrue(waitForScreen(app, containing: "answer: 42", timeout: 60),
                          "\(look): the command ran in the guest (screen: \(screen(app)))")
            XCTAssertTrue(screen(app).contains("Linux 6.8"), "\(look): uname names the guest's kernel")
            capture("command", look)
            // The bar steps aside for the keyboard and comes back with it down; Connect Mac moves on
            // to Connect your Mac, setup's next page.
            XCTAssertFalse(app.buttons["setup.linux.next"].exists, "\(look): the bar gives the keyboard its room")
            app.buttons["terminal.key.keyboard"].tap()
            let next = app.buttons["setup.linux.next"]
            XCTAssertTrue(next.waitForExistence(timeout: 10), "\(look): Connect Mac is back\n\(app.debugDescription)")
            next.tap()
            XCTAssertTrue(app.buttons["setup.pair-mac.cta"].waitForExistence(timeout: 15),
                          "\(look): Connect your Mac follows\n\(app.debugDescription)")
            capture("connect-mac", look)
        }
    }

    @MainActor
    func testTheAgentTabIsAChatThatSaysWhyItCannotReachAModel() throws {
        for look in ["dark", "light"] {
            let app = launch(look)
            defer { app.terminate() }
            XCTAssertTrue(app.descendants(matching: .any)["ondevice-linux.screen"].waitForExistence(timeout: 30))
            openTab(app, "ondevice-linux-agent")
            XCTAssertTrue(app.staticTexts["What should Agent do?"].waitForExistence(timeout: 20),
                          "\(look): the agent tab opens as a new chat\n\(app.debugDescription)")
            capture("agent-empty", look)
            sendToAgent(app, "List the files in my home folder.")
            // The mock account has no Cloud session: the chat's failed card says so, with Retry.
            XCTAssertTrue(app.buttons["Retry"].waitForExistence(timeout: 60), "\(look): the failed turn offers Retry\n\(app.debugDescription)")
            capture("agent-error", look)
        }
    }

    /// The agent's whole path with a stand-in router (`LinuxAgentRehearsal`: its words are scripted, its tool
    /// calls are not): it runs commands and writes a file in the guest, and the person's shell then runs that
    /// file, which proves the agent worked in the same machine the terminal shows.
    @MainActor
    func testTheAgentRunsCommandsInTheSameLinux() throws {
        for look in ["dark", "light"] {
            let app = launch(look, extra: ["-cmux-mobile-ondevice-linux-rehearsal"])
            defer { app.terminate() }
            XCTAssertTrue(app.descendants(matching: .any)["ondevice-linux.screen"].waitForExistence(timeout: 30))
            XCTAssertTrue(waitForScreen(app, containing: "Linux on this iPhone", timeout: 180),
                          "\(look): the shell's welcome (screen: \(screen(app)))")
            openTab(app, "ondevice-linux-agent")
            XCTAssertTrue(app.staticTexts["What should Agent do?"].waitForExistence(timeout: 20))
            sendToAgent(app, "Look around, then write and run a Fibonacci script in Lua.")
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'first ten Fibonacci'")).firstMatch
                .waitForExistence(timeout: 120), "\(look): the turn ends\n\(app.debugDescription)")
            capture("agent-done", look)
            // The chat folds a finished turn's tool calls into "Worked for…"; open it to see each card.
            let worked = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Worked for'")).firstMatch
            XCTAssertTrue(worked.waitForExistence(timeout: 10), "\(look): the turn's tool calls\n\(app.debugDescription)")
            worked.tap()
            let firstCommand = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'uname -sr'")).firstMatch
            XCTAssertTrue(firstCommand.waitForExistence(timeout: 10), "\(look): the first command's card\n\(app.debugDescription)")
            capture("agent-tools", look)
            // The person's shell sees the agent's file: the same machine.
            openTab(app, "ondevice-linux-sh")
            let composer = app.textViews["terminal.composer.field"].firstMatch
            XCTAssertTrue(composer.waitForExistence(timeout: 30))
            composer.tap()
            composer.typeText("lua /root/fib.lua | tr ' ' +")
            app.buttons["terminal.composer.send"].tap()
            XCTAssertTrue(waitForScreen(app, containing: "34+55+", timeout: 60),
                          "\(look): the agent's file runs in the person's shell (screen: \(screen(app)))")
            capture("agent-file-in-shell", look)
        }
    }

    /// A boot that fails (here: WebAssembly off, as Lockdown Mode does) says why in the terminal tab's own
    /// failed state.
    @MainActor
    func testAFailedBootSaysWhy() throws {
        for look in ["dark", "light"] {
            let app = launch(look, extra: ["-cmux-mobile-ondevice-linux-fail", "webassembly_unavailable"])
            defer { app.terminate() }
            XCTAssertTrue(app.descendants(matching: .any)["ondevice-linux.screen"].waitForExistence(timeout: 30))
            let why = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Lockdown Mode'")).firstMatch
            // The reason is on the failed page, or in the terminal's last lines when the page keeps the terminal.
            XCTAssertTrue(why.waitForExistence(timeout: 30) || waitForScreen(app, containing: "Lockdown Mode", timeout: 5),
                          "\(look): the failed boot names the reason\n\(app.debugDescription)")
            capture("failed", look)
        }
    }

    /// A paired phone (every review.sh build) has no Connect your Mac page: Settings > Developer > Switches
    /// opens it.
    @MainActor
    func testDeveloperSwitchesOpensIt() throws {
        XCUIDevice.shared.appearance = .dark
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmux-mobile-settings-page", "devSwitches", "-cmux-mobile-terminal-text-probe"]
        app.launch()
        app.passFirstRunSetup()
        defer { app.terminate() }
        let open = app.buttons["settings.devswitch.openOndeviceLinux"]
        for _ in 0..<6 where !(open.exists && open.isHittable) { app.swipeUp() }
        XCTAssertTrue(open.waitForExistence(timeout: 20), "the Switches page's entry\n\(app.debugDescription)")
        capture("settings-entry", "dark")
        open.tap()
        XCTAssertTrue(app.descendants(matching: .any)["ondevice-linux.screen"].waitForExistence(timeout: 30),
                      "Linux opens over Settings\n\(app.debugDescription)")
        XCTAssertTrue(waitForScreen(app, containing: "Linux on this iPhone", timeout: 180), "it boots (screen: \(screen(app)))")
        app.buttons["ondevice-linux.done"].tap()
        XCTAssertTrue(open.waitForExistence(timeout: 10), "Done goes back to Settings")
    }

    /// Taps a tab's chip where it shows (a narrow strip clips chips, and its New Tab button overlaps one).
    @MainActor
    private func openTab(_ app: XCUIApplication, _ id: String) {
        let chip = app.buttons["tabs.strip.chip.\(id)"]
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "the \(id) tab's chip\n\(app.debugDescription)")
        // The middle of the chip's visible part: inside the strip, and before the New Tab button.
        var visible = chip.frame.intersection(app.descendants(matching: .any)["tabs.strip"].frame)
        let newTab = app.buttons["tabs.strip.new"]
        if newTab.exists, newTab.frame.minX > visible.minX { visible.size.width = min(visible.width, newTab.frame.minX - visible.minX) }
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: visible.midX, dy: visible.midY)).tap()
    }

    /// Types into the agent chat's composer (its field, or the collapsed capsule that opens it) and sends.
    @MainActor
    private func sendToAgent(_ app: XCUIApplication, _ text: String) {
        let field = app.textViews["chat.composer.field"].firstMatch
        if field.waitForExistence(timeout: 5), field.isHittable {
            field.tap()
        } else {
            let capsule = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
            XCTAssertTrue(capsule.waitForExistence(timeout: 10), "no agent composer\n\(app.debugDescription)")
            capsule.tap()
        }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the agent composer's field")
        field.typeText(text)
        let send = app.buttons["Send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5), "the agent composer's Send")
        send.tap()
    }

    /// The terminal's rows as text (DEBUG `-cmux-mobile-terminal-text-probe`, TerminalTextProbe).
    @MainActor
    private func screen(_ app: XCUIApplication) -> String {
        let probe = app.descendants(matching: .any)["debug.terminal.screenText"]
        return probe.exists ? (probe.value as? String ?? probe.label) : ""
    }

    @MainActor
    private func waitForScreen(_ app: XCUIApplication, containing text: String, timeout: TimeInterval) -> Bool {
        let probe = app.descendants(matching: .any)["debug.terminal.screenText"]
        let shows = NSPredicate { _, _ in
            guard probe.exists else { return false }
            return ((probe.value as? String) ?? probe.label).contains(text)
        }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: shows, object: nil)], timeout: timeout) == .completed
    }

    @MainActor
    private func launch(_ look: String, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                // A first run, on setup's Linux page (the page before Connect your Mac).
                                "-cmuxMobile.setupComplete", "NO", "-cmux-mobile-setup-step", "linux",
                                "-cmuxMobile.settings.appearance", look,
                                "-devswitch.onboarding.ondeviceLinux", "on",
                                "-cmux-mobile-terminal-text-probe"] + extra
        app.launch()
        return app
    }

    @MainActor
    private func capture(_ name: String, _ look: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "ondevice-linux-\(look)-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
