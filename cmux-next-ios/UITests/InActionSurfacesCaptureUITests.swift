import UIKit
import UniformTypeIdentifiers
import XCTest

/// In-action states report, lane `surfaces`: a workspace's terminal, its streamed browser, address
/// field and on-iPhone browser page, Screen Sharing, file previews and diffs, and the design system's
/// shared components, each on the real screen with the failure happening underneath (see
/// `InActionStateCapture.swift`).
///
/// - Terminals attach through the production `DaemonTerminalSession` to an in-process Mac
///   (`-cmux-mobile-mock-mac-terminals`, `MockMacTerminals`), faulted with `terminal.*`.
/// - Browser and simulator tabs stream through the production `StreamedBrowserModel` from an
///   in-process Mac (`MockBrowserFaults` in CmuxMobileShell), faulted with `browser.*`/`simulator.*`.
/// - Screen Sharing's hub is faked in-process (`ScreenSharingMockFaults`), faulted with `screenSharing.*`.
/// - File previews read `MockArtifactSource`, faulted with `artifacts.*`.
/// - Connection toasts run the mock account on the real live coordinator (`live=...`, `MockLive`).
final class InActionSurfacesCaptureUITests: InActionCaptureCase {
    static let list = ["-cmux-mobile-tab", "workspaces"]
    static func macTerminals(_ link: String) -> [String] { list + ["-cmux-mobile-mock-mac-terminals", link] }
    static let screenSharing = ["-cmux-mobile-settings-page", "screenSharing", "-devswitch.features.screenSharing", "on"]

    // MARK: Reach helpers

    @MainActor
    static func open(_ app: XCUIApplication, _ workspace: String) -> String? {
        C.steps([
            { C.wait(app.buttons["workspace.row.ws-cmux"], "workspace rows", timeout: 30) },
            {
                let row = app.buttons["workspace.row.\(workspace)"]
                for _ in 0..<4 where !row.exists || !row.isHittable { _ = C.scrollDown(app) }
                return C.tap(row, "\(workspace) row")
            },
            { C.pause(1.5); return nil },
        ])
    }

    @MainActor
    static func pageMenu(_ app: XCUIApplication, _ item: String) -> String? {
        C.steps([
            {
                // Web pages have a Page Menu glyph; a terminal's or agent's page opens its menu from the
                // toolbar's title pill (Toolbar.titleLabel: label "title" or "title, subtitle").
                let glyph = app.buttons["Page Menu"].firstMatch
                if glyph.waitForExistence(timeout: 3), glyph.isHittable { glyph.tap(); return nil }
                let width = app.windows.firstMatch.frame.width
                let pill = app.buttons.allElementsBoundByIndex.first { b in
                    let f = b.frame
                    return f.midY < 130 && f.width > 60 && abs(f.midX - width / 2) < 50
                }
                guard let pill else { return "no page title pill" }
                pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                return nil
            },
            { C.pause(0.8); return C.tap(C.label(app, contains: item), item) },
        ])
    }

    /// The workspace's tab grid, then the card of the tab named `title`.
    @MainActor
    static func tab(_ app: XCUIApplication, _ title: String) -> String? {
        C.steps([
            { C.tap(app.buttons["Tabs"].firstMatch, "Tabs") },
            { C.pause(1.0); return nil },
            { C.tap(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ AND label ENDSWITH ', tab'", title)).firstMatch, "\(title) card") },
            { C.pause(1.0); return nil },
        ])
    }

    @MainActor
    static func type(_ app: XCUIApplication, into id: String, _ text: String) -> String? {
        let field = app.textViews[id].exists ? app.textViews[id] : C.any(app, id)
        guard field.waitForExistence(timeout: 20) else { return "no \(id)" }
        field.tap()
        guard app.keyboards.firstMatch.waitForExistence(timeout: 8) else { return "no keyboard for \(id)" }
        app.typeText(text)
        return nil
    }

    /// A copied image pasted into the focused terminal composer (the edit menu's Paste).
    @MainActor
    static func pasteImage(_ app: XCUIApplication) -> String? {
        let field = app.textViews["terminal.composer.field"]
        guard field.waitForExistence(timeout: 20) else { return "no composer field" }
        field.tap()
        guard app.keyboards.firstMatch.waitForExistence(timeout: 8) else { return "no keyboard" }
        UIPasteboard.general.image = Self.sampleImage()
        return C.steps([
            { field.tap(); return C.tap(app.menuItems["Paste"], "Paste", timeout: 6) },
            { C.wait(C.any(app, "terminal.attachment"), "pasted image tile", timeout: 6) },
        ])
    }

    static func sampleImage() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 120, height: 80)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        }
    }

    /// The Files and Links sheet of `ws-ios`'s scripted terminal, once its intro listed the files.
    @MainActor
    static func filesAndLinks(_ app: XCUIApplication, row: String?) -> String? {
        C.steps([
            { Self.open(app, "ws-ios") },
            { C.pause(9); return nil },
            { Self.pageMenu(app, "Files and Links") },
            {
                guard let row else { return nil }
                // The sheet's rows (NavigationLinks) by their name; rows further down scroll up first.
                C.pause(1)
                let name = app.staticTexts.matching(NSPredicate(format: "label == %@", row)).firstMatch
                for _ in 0..<8 where !(name.exists && name.isHittable && name.frame.maxY < app.windows.firstMatch.frame.height - 60) {
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
                        .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)))
                    C.pause(0.4)
                }
                return C.tap(name, "\(row) row", timeout: 5)
            },
        ])
    }

    /// Settings › Screen Sharing: a Mac's row once the list came (5 s), tapped.
    @MainActor
    static func tapMac(_ app: XCUIApplication, _ name: String) -> String? {
        C.tap(C.any(app, "screenSharing.mac.\(name)"), "\(name) row", timeout: 20)
    }

    // MARK: Terminal

    @MainActor
    func testTerminalConnection() {
        run([
            Scene(id: "terminal-skeleton", args: Self.macTerminals("silent"), reach: { app in Self.open(app, "ws-design") },
                  expectID: "terminal.connecting", hold: 1),
            Scene(id: "terminal-kept-frame", args: Self.macTerminals("answers"), reach: { app in
                C.steps([
                    { Self.open(app, "ws-ios") },
                    { C.wait(C.any(app, "terminal.hostGridNote"), "attached terminal", timeout: 25) },
                    {
                        // The page keeps its frame when the app goes to the background; the next launch's link is silent.
                        XCUIDevice.shared.press(.home)
                        C.pause(2)
                        app.terminate()
                        if let i = app.launchArguments.firstIndex(of: "silent") ?? app.launchArguments.firstIndex(of: "answers") {
                            app.launchArguments[i] = "silent"
                        }
                        app.launch()
                        return Self.open(app, "ws-ios")
                    },
                ])
            }, expectID: "terminal.connecting", hold: 1),
            Scene(id: "terminal-connecting-line", args: Self.macTerminals("answers"), faults: "terminal.attach=hang",
                  reach: { app in Self.open(app, "ws-ios") }, expect: "Connecting to Demo Mac", timeout: 20, hold: 0.6),
            Scene(id: "terminal-reconnecting-line", args: Self.macTerminals("answers"), faults: "terminal.drop=5",
                  reach: { app in Self.open(app, "ws-ios") }, expect: "Reconnecting to Demo Mac", timeout: 45, hold: 0.6),
            Scene(id: "terminal-offline-line", args: Self.macTerminals("offline"),
                  reach: { app in Self.open(app, "ws-ios") }, expect: "Demo Mac is offline", timeout: 20),
            Scene(id: "terminal-failed-line", args: Self.macTerminals("answers"), faults: "terminal.attach=fail",
                  reach: { app in Self.open(app, "ws-ios") }, expect: "Can't reach this terminal", timeout: 45),
            Scene(id: "terminal-process-exited", args: Self.macTerminals("answers"), faults: "terminal.shell=ended",
                  reach: { app in Self.open(app, "ws-ios") }, expect: "Process exited", timeout: 20),
            Scene(id: "terminal-grid-card-connecting", args: Self.macTerminals("answers"), faults: "terminal.attach=hang", reach: { app in
                C.steps([{ Self.open(app, "ws-ios") }, { C.pause(1); return C.tap(app.buttons["Tabs"].firstMatch, "Tabs") }])
            }, expect: "xcodebuild", timeout: 10, hold: 1.5),
            Scene(id: "page-notice", args: Self.macTerminals("answers"), faults: "terminal.attach=hang",
                  reach: { app in Self.open(app, "ws-ios") }, expectID: "terminal.connectionLine", timeout: 20, hold: 0.6),
        ])
    }

    @MainActor
    func testTerminalComposer() {
        run([
            Scene(id: "terminal-keys-not-sent", args: Self.macTerminals("answers"), faults: "terminal.attach=hang", reach: { app in
                C.steps([{ Self.open(app, "ws-ios") }, { Self.type(app, into: "terminal.composer.field", "ls") },
                         { C.tap(app.buttons["terminal.composer.send"], "Send") }])
            }, expect: "were not sent", timeout: 30),
            Scene(id: "terminal-message-not-sent", args: Self.macTerminals("answers"), faults: "terminal.send=refuse", reach: { app in
                C.steps([{ Self.open(app, "ws-ios") }, { C.wait(C.any(app, "terminal.hostGridNote"), "attached", timeout: 25) },
                         { Self.type(app, into: "terminal.composer.field", "ls") }, { C.tap(app.buttons["terminal.composer.send"], "Send") }])
            }, expect: "Your message was not sent", timeout: 20),
            Scene(id: "terminal-composer-offline-refused", args: Self.macTerminals("offline"), reach: { app in
                C.steps([{ Self.open(app, "ws-ios") }, { Self.type(app, into: "terminal.composer.field", "ls") },
                         { C.tap(app.buttons["terminal.composer.send"], "Send") }])
            }, expect: "Not sent: Demo Mac is offline", timeout: 15),
            Scene(id: "terminal-attachment-needs-mac", args: Self.list, reach: { app in
                C.steps([{ Self.open(app, "ws-ios") }, { Self.pasteImage(app) }, { C.tap(app.buttons["terminal.composer.send"], "Send") }])
            }, expect: "Connect to the Mac to send attachments", timeout: 15),
            Scene(id: "terminal-composer-send-failed", args: Self.list, reach: { app in
                C.steps([{ Self.open(app, "ws-ios") }, { Self.pasteImage(app) }, { C.tap(app.buttons["terminal.composer.send"], "Send") }])
            }, expect: "Send failed", timeout: 15),
            Scene(id: "terminal-attachment-send-failed", args: Self.macTerminals("answers"), faults: "terminal.upload=fail", reach: { app in
                C.steps([{ Self.open(app, "ws-ios") }, { Self.pasteImage(app) }, { C.tap(app.buttons["terminal.composer.send"], "Send") }])
            }, expect: "Couldn't send", timeout: 15),
            Scene(id: "terminal-composer-sending", args: Self.macTerminals("answers"), faults: "terminal.upload=hang", reach: { app in
                C.steps([{ Self.open(app, "ws-ios") }, { Self.pasteImage(app) }, { C.tap(app.buttons["terminal.composer.send"], "Send") }])
            }, expect: "Sending", timeout: 15, hold: 0.6),
            Scene(id: "terminal-attachment-unreadable", args: Self.list, reach: { app in
                C.steps([
                    { Self.open(app, "ws-ios") },
                    {
                        let field = app.textViews["terminal.composer.field"]
                        guard field.waitForExistence(timeout: 20) else { return "no composer" }
                        field.tap()
                        guard app.keyboards.firstMatch.waitForExistence(timeout: 8) else { return "no keyboard" }
                        // A file copied in Files whose bytes can't be read (it went away, or its provider fails).
                        let provider = NSItemProvider()
                        provider.suggestedName = "Broken.pdf"
                        for type in ["com.apple.DocumentManager.FINode.File", UTType.pdf.identifier] {
                            provider.registerFileRepresentation(forTypeIdentifier: type, fileOptions: [], visibility: .all) { completion in
                                completion(nil, false, NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError))
                                return nil
                            }
                        }
                        UIPasteboard.general.setItemProviders([provider], localOnly: false, expirationDate: nil)
                        field.tap()
                        return C.tap(app.menuItems["Paste"], "Paste", timeout: 6)
                    },
                ])
            }, expect: "Couldn't read", timeout: 15),
            Scene(id: "terminal-camera-unavailable", args: Self.list, reach: { app in
                C.steps([{ Self.open(app, "ws-ios") }, { C.tap(C.any(app, "terminal.composer.attach"), "attach") }])
            }, expect: "No camera on this device", timeout: 10),
        ])
    }

    @MainActor
    func testTerminalTools() {
        run([
            Scene(id: "terminal-find-no-results", args: Self.list, reach: { app in
                C.steps([{ Self.open(app, "ws-ios") }, { Self.pageMenu(app, "Find") },
                         { Self.type(app, into: "terminal.find.field", "zzqqxx") }])
            }, expect: "No Results", timeout: 10),
            Scene(id: "terminal-keybar-empty", args: Self.list + ["-terminal.keyBar.layout", "<data>eyJ2ZXJzaW9uIjoxLCJrZXlzIjpbXX0=</data>"],
                  reach: { app in C.steps([{ Self.open(app, "ws-ios") }, { C.tap(C.any(app, "terminal.key.customize"), "Customize keys") }]) },
                  expectID: "keyBar.customize.empty", timeout: 10),
            Scene(id: "terminal-artifacts-empty", args: Self.macTerminals("answers"), reach: { app in
                C.steps([{ Self.open(app, "ws-ios") }, { C.wait(C.any(app, "terminal.hostGridNote"), "attached", timeout: 25) },
                         { Self.pageMenu(app, "Files and Links") }])
            }, expect: "Nothing referenced", timeout: 10),
        ])
    }

    // MARK: Browser

    @MainActor
    func testStreamedBrowser() {
        let docs: @MainActor (XCUIApplication) -> String? = { app in C.steps([{ Self.open(app, "ws-cmux") }, { Self.tab(app, "docs") }]) }
        run([
            Scene(id: "browser-loading-session", args: Self.list, faults: "browser.open=hang", reach: docs,
                  expect: "Loading browser session", timeout: 15, hold: 0.6),
            Scene(id: "browser-reconnecting", args: Self.list, faults: "browser.stream=stall-once", reach: docs,
                  expect: "Reconnecting browser", timeout: 20, hold: 0.6),
            Scene(id: "browser-unavailable", args: Self.list, faults: "browser.open=no-host", reach: docs,
                  expect: "Browser tabs aren't available", timeout: 15),
            Scene(id: "browser-stopped-reopen", args: Self.list, faults: "browser.stream=replaced", reach: docs,
                  expect: "This page is open on another device", timeout: 20),
            Scene(id: "browser-stalled", args: Self.list, faults: "browser.stream=stalled", reach: docs,
                  expect: "This page stopped responding", timeout: 30),
            Scene(id: "browser-reopening", args: Self.list, faults: "browser.open=evict-during-open", reach: docs,
                  expect: "Reopening the page", timeout: 15, hold: 0.6),
            Scene(id: "browser-load-error", args: Self.list, faults: "browser.open=old-mac", reach: docs,
                  expect: "Update cmux on your Mac", timeout: 15),
            Scene(id: "browser-address-refused", args: Self.list, faults: "browser.refuse=file_not_shared", reach: docs,
                  expect: "isn't in a folder this Mac shares", timeout: 20),
            Scene(id: "address-suggestion-opening", args: Self.list + ["-cmux-mobile-mock-create-delay", "60"], reach: { app in
                C.steps([
                    { docs(app) },
                    { C.tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Address' OR label BEGINSWITH 'Show toolbar'")).firstMatch, "address bar") },
                    { C.pause(1); app.typeText("example.com"); return nil },
                    { C.tap(C.any(app, "address.openInNewTab"), "Open Address in New Tab") },
                    { C.pause(0.5); return nil },
                ])
            }, hold: 0.3),
        ])
    }

    @MainActor
    func testSimulatorAndNativeBrowser() {
        let sim: @MainActor (XCUIApplication) -> String? = { app in C.steps([{ Self.open(app, "ws-cmux") }, { Self.tab(app, "iPhone 17") }]) }
        let onPhone: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([{ Self.open(app, "ws-blog") }, { C.pause(1.5); return Self.pageMenu(app, "Open on iPhone") }])
        }
        run([
            Scene(id: "simulator-opening", args: Self.list, faults: "simulator.open=hang", reach: sim,
                  expect: "Opening the simulator", timeout: 15, hold: 0.6),
            Scene(id: "simulator-unavailable", args: Self.list, faults: "simulator.open=no-surface-host", reach: sim,
                  expect: "Simulators aren't available", timeout: 15),
            Scene(id: "simulator-waiting", args: Self.list, faults: "simulator.open=no-link", reach: sim,
                  expect: "Not connected to the Mac", timeout: 15),
            Scene(id: "browser-native-problem", args: Self.list + ["-cmuxMobile.browser.nativeTabs", ""], faults: "browser.localhost=down",
                  reach: onPhone, expectID: "browser.native.problem", timeout: 25, hold: 0.6),
            Scene(id: "native-browser-problem", args: Self.list + ["-cmuxMobile.browser.nativeTabs", ""], faults: "browser.localhost=bad",
                  reach: onPhone, expectID: "browser.native.problem", timeout: 25, hold: 0.6),
        ])
    }

    // MARK: Screen Sharing

    @MainActor
    func testScreenSharingList() {
        let ss = Self.screenSharing
        run([
            Scene(id: "ss-finding-macs", args: ss, faults: "screenSharing.discovery=finding", expectID: "screenSharing.finding", hold: 0.8),
            // No fault: mock mode's account has no hub token, so the real hub start fails.
            Scene(id: "ss-discovery-failed", args: ss, expectID: "screenSharing.failed", timeout: 25),
            Scene(id: "ss-no-macs", args: ss, faults: "screenSharing.discovery=empty", expectID: "screenSharing.empty", timeout: 20),
            Scene(id: "ss-mac-row-status", args: ss, faults: "screenSharing.discovery=unavailable", expect: "Blocked for this iPhone", timeout: 20),
            Scene(id: "ss-refusal-alert", args: ss, faults: "screenSharing.discovery=unavailable",
                  reach: { app in Self.tapMac(app, "Aziz's Mac Studio") }, expect: "isn't sharing its screen", timeout: 10),
            Scene(id: "ss-service-failed", args: ss, faults: "screenSharing.discovery=replaced",
                  expect: "Another connection of this iPhone took over", timeout: 15),
            Scene(id: "ss-mac-row-connecting", args: ss, faults: "screenSharing.discovery=found,screenSharing.request=hang",
                  reach: { app in Self.tapMac(app, "Aziz's MacBook Pro") }, hold: 1.2),
        ])
    }

    @MainActor
    func testScreenSharingViewer() {
        let ss = Self.screenSharing
        let mbp: @MainActor (XCUIApplication) -> String? = { app in Self.tapMac(app, "Aziz's MacBook Pro") }
        let found = "screenSharing.discovery=found,"
        run([
            Scene(id: "ss-viewer-connecting", args: ss, faults: found + "screenSharing.request=approved", reach: mbp,
                  expect: "Connecting to Aziz's MacBook Pro", timeout: 10, hold: 1),
            Scene(id: "ss-viewer-waiting-approval", args: ss, faults: found + "screenSharing.request=pending", reach: mbp,
                  expect: "Waiting for Aziz's MacBook Pro", timeout: 10),
            Scene(id: "ss-viewer-declined", args: ss, faults: found + "screenSharing.request=declined", reach: mbp,
                  expect: "declined", timeout: 10),
            Scene(id: "ss-viewer-refused", args: ss, faults: found + "screenSharing.request=refusedLate:host_offline", reach: mbp,
                  expect: "offline", timeout: 10),
            Scene(id: "ss-viewer-ended", args: ss, faults: found + "screenSharing.request=ended:host_stopped", reach: mbp,
                  expect: "Sharing ended", timeout: 10),
            Scene(id: "ss-session-connecting", args: ss, faults: found + "screenSharing.request=approved,screenSharing.stream=connecting",
                  reach: { app in C.steps([{ mbp(app) }, { C.wait(C.any(app, "screen.close"), "screen", timeout: 15) }]) },
                  expect: "Connecting to Aziz's MacBook Pro", timeout: 25, hold: 1),
            Scene(id: "ss-session-reconnecting-chip", args: ss, faults: found + "screenSharing.request=approved,screenSharing.stream=reconnecting",
                  reach: mbp, expectID: "screen.reconnecting", timeout: 30, hold: 1),
            Scene(id: "ss-session-failed", args: ss, faults: found + "screenSharing.request=approved,screenSharing.stream=failed",
                  reach: { app in
                      // The trackpad sheet would cover the failure card: Show Trackpad off first (this page's own setting).
                      C.steps([
                          {
                              let toggle = app.switches["Show Trackpad"].firstMatch
                              guard toggle.waitForExistence(timeout: 20) else { return "no Show Trackpad" }
                              let before = "\(toggle.value ?? "")"
                              for target in [toggle.switches.firstMatch, toggle] where "\(toggle.value ?? "")" == before {
                                  if target.exists { target.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap() }
                                  C.pause(0.6)
                              }
                              return nil
                          },
                          { mbp(app) },
                          {
                              // Still a trackpad under the card: tuck it away by its notch, as the page says.
                              _ = C.label(app, contains: "Could not connect").waitForExistence(timeout: 20)
                              app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.475))
                                  .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99)))
                              C.pause(1)
                              return nil
                          },
                      ])
                  }, expect: "Could not connect", timeout: 20),
            Scene(id: "ss-session-ended", args: ss, faults: found + "screenSharing.request=approved,screenSharing.stream=ended",
                  reach: mbp, expect: "Session ended", timeout: 20),
        ])
    }

    // MARK: Files, previews and diffs

    @MainActor
    func testArtifacts() {
        run([
            Scene(id: "artifact-loading", args: Self.list, faults: "artifacts.load=hang",
                  reach: { app in Self.filesAndLinks(app, row: "README.md") }, expectID: "artifact.loading", timeout: 10, hold: 1),
            Scene(id: "artifact-failed", args: Self.list, faults: "artifacts.load=fail",
                  reach: { app in Self.filesAndLinks(app, row: "README.md") }, expect: "Can't open this file", timeout: 10),
            Scene(id: "artifact-low-space", args: Self.list, faults: "artifacts.load=lowspace",
                  reach: { app in Self.filesAndLinks(app, row: "demo.mp4") }, expect: "Not enough free space", timeout: 10),
            Scene(id: "artifact-link-errors", args: Self.list, faults: "artifacts.load=link:not_found",
                  reach: { app in Self.filesAndLinks(app, row: "README.md") }, expect: "anymore", timeout: 10,
                  after: { app in
                      // The same card for a Mac that has no link now.
                      app.terminate()
                      app.launchEnvironment["CMUX_MOBILE_FAULTS"] = "artifacts.load=offline"
                      app.launch()
                      if Self.filesAndLinks(app, row: "README.md") == nil, C.label(app, contains: "Connect to").waitForExistence(timeout: 10) {
                          C.pause(0.4)
                          self.extraShot("artifact-link-errors", "offline")
                      }
                  }),
            Scene(id: "artifact-binary", args: Self.list,
                  reach: { app in Self.filesAndLinks(app, row: "cmux-mobile-host") }, expect: "Mach-O", timeout: 10),
            Scene(id: "artifact-no-preview", args: Self.list, faults: "artifacts.binary=quicklook",
                  reach: { app in Self.filesAndLinks(app, row: "cmux-mobile-host") }, expectID: "artifact.unpreviewable", timeout: 10),
            Scene(id: "artifact-not-image", args: Self.list, faults: "artifacts.image=garbage",
                  reach: { app in Self.filesAndLinks(app, row: "terminal.png") }, expect: "Not an image", timeout: 10),
            Scene(id: "artifact-file-gone", args: Self.list, faults: "chat.attachment=gone", reach: { app in
                C.steps([
                    { Self.open(app, "ws-cmux") },
                    {
                        let image = C.any(app, "attachment.sentImage")
                        for _ in 0..<8 where !(image.exists && image.isHittable) {
                            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
                        }
                        return C.tap(image, "sent image")
                    },
                ])
            }, expect: "Connect to your Mac to see", timeout: 15),
            Scene(id: "artifacts-browser-empty", args: Self.list, faults: "chat.history=empty",
                  reach: { app in C.steps([{ Self.open(app, "ws-infra") }, { Self.pageMenu(app, "Files and Artifacts") }]) },
                  expect: "Nothing referenced", timeout: 10),
            Scene(id: "diff-search-no-matches", args: Self.list, reach: { app in
                C.steps([
                    { Self.open(app, "ws-cmux") },
                    { C.pause(2); return Self.pageMenu(app, "Agent Edits") },
                    { C.tap(C.label(app, contains: "transport-report.html"), "transport-report.html") },
                    { C.tap(C.any(app, "diff.search"), "diff search") },
                    { C.pause(0.8); app.typeText("zqxjzz"); return nil },
                ])
            }, expect: "No matches", timeout: 10),
        ])
    }

    // MARK: Design system, on the screens that use it

    @MainActor
    func testDesignStates() {
        let setup = ["-cmuxMobile.setupComplete", "NO"]
        let toSetupMacs: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([
                { C.tap(app.buttons["setup.intro.continue"], "intro Continue", timeout: 20) },
                {
                    let skip = app.buttons["setup.intro.skip"]
                    if skip.waitForExistence(timeout: 2), skip.isHittable { skip.tap() }
                    for _ in 0..<4 where app.buttons["setup.intro.continue"].exists { app.buttons["setup.intro.continue"].tap(); C.pause(1) }
                    return nil
                },
                { if app.buttons["Manaflow"].waitForExistence(timeout: 10) { app.buttons["Manaflow"].tap() }; return nil },
            ])
        }
        var scenes: [Scene] = []
        for (state, text) in [("connecting", "Connecting to"), ("asking", "Allow this iPhone"), ("refused", "didn't allow"),
                              ("unreachable", "Can't reach"), ("signed-out", "Sign in again"), ("failed", "Couldn't connect")] {
            scenes.append(Scene(id: "connect-mac-approval-\(state)", args: setup + ["-cmux-mobile-setup-approval", state == "failed" ? "failed-retry" : state],
                                setupDone: false, reach: toSetupMacs, expect: text, timeout: 20, hold: 0.6))
        }
        scenes += [
            Scene(id: "connect-mac-waiting", args: Self.list, faults: "live=fresh,macs=none", expectID: "connect-mac.status", timeout: 30),
            Scene(id: "team-row-no-macs", args: Self.list + ["-cmux-mobile-sidebar-open"], faults: "live=fresh,macs=none",
                  expect: "No Macs", timeout: 30),
            Scene(id: "primary-capsule-loading", args: [], env: ["CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_CLEAR_AUTH": "1", "CMUX_MOBILE_MOCK_AUTH_DELAY": "120"],
                  signedIn: false, reach: { app in
                      C.steps([
                          { C.tap(C.label(app, contains: "Continue with email"), "Continue with email", timeout: 20) },
                          { C.showKeyboard(app, field: app.textFields.firstMatch, "Email field") },
                          { app.typeText("aziz@example.com"); return nil },
                          { C.tap(app.buttons["Continue"].firstMatch, "Continue") },
                          { C.pause(0.6); return nil },
                      ])
                  }, hold: 0),
            Scene(id: "failure-card", args: Self.list, faults: "chat.turn=fail", reach: { app in
                C.steps([
                    { Self.open(app, "ws-infra") },
                    {
                        C.pause(1.5)
                        let collapsed = C.any(app, "agentChat.composer.collapsed")
                        if collapsed.exists { collapsed.tap(); C.pause(0.5) }
                        return Self.type(app, into: "chat.composer.field", "check the runners")
                    },
                    { C.tap(app.buttons["Send"].firstMatch, "Send") },
                ])
            }, expect: "Agent stopped", timeout: 15),
        ]
        run(scenes)
    }

    @MainActor
    func testDesignToasts() {
        run([
            Scene(id: "banner-connecting", args: Self.list, faults: "live=on,link=hang", expect: "Connecting", timeout: 25),
            Scene(id: "banner-reconnecting", args: Self.list, faults: "live=on,link=drop", expect: "Reconnecting", timeout: 40),
            Scene(id: "banner-offline", args: Self.list, faults: "live=on,net=offline", expect: "Offline", timeout: 25),
            Scene(id: "banner-connection-failed", args: Self.list, faults: "live=on,link=fail", expect: "Offline", timeout: 30, hold: 0),
            Scene(id: "banner-mac-offline", args: Self.list, faults: "live=on,link=fail,macs=offline", expect: "Offline", timeout: 30),
            // The Connected pill lives about 1.5 s: keep the last screenshots around the moment Reconnecting goes.
            Scene(id: "banner-connected", args: Self.list, faults: "live=on,link=flap", reach: { [unowned self] app in
                C.steps([
                    { C.wait(C.label(app, contains: "Reconnecting"), "Reconnecting first", timeout: 60) },
                    {
                        let reconnecting = C.label(app, contains: "Reconnecting")
                        var ring: [XCUIScreenshot] = []
                        let deadline = Date().addingTimeInterval(45)
                        var gone = 0
                        var n = 0
                        while Date() < deadline, gone < 8 {
                            ring.append(XCUIScreen.main.screenshot())
                            if ring.count > 10 { ring.removeFirst() }
                            n += 1
                            if gone > 0 { gone += 1 } else if n % 3 == 0, !reconnecting.exists { gone = 1 }
                        }
                        let look = XCUIDevice.shared.appearance == .dark ? "dark" : "light"
                        for (i, shot) in ring.enumerated() {
                            let a = XCTAttachment(screenshot: shot)
                            a.lifetime = .keepAlways
                            a.name = "inaction~~banner-connected+t-\(i + 1)~~\(look)"
                            self.add(a)
                        }
                        return gone > 0 ? nil : "Reconnecting never went"
                    },
                ])
            }, hold: 0),
            Scene(id: "banner-signed-out", args: Self.list, faults: "live=on,link=unauthorized", expect: "signed out", timeout: 30),
            Scene(id: "banner-refresh-failed", args: ["-cmux-mobile-tab", "home"], faults: "live=on,chief=fail", expect: "Couldn't refresh", timeout: 60),
            Scene(id: "banner-failed-generic", args: Self.list, faults: "live=on,pair=denied", expect: "did not allow", timeout: 25),
            Scene(id: "banner-waiting-pairing", args: Self.list, faults: "live=on,pair=pending", reach: { app in
                      // The Mac asks at once, before the account's team is in, so the shell keeps quiet; coming back
                      // to Workspaces (Settings, then Workspaces) shows the ask (LiveCoordinator.showing -> askAgainOnOpen).
                      C.steps([{ C.pause(6); return nil }, { C.tap(app.buttons["Settings"].firstMatch, "Settings tab") },
                               { C.pause(1.5); return C.tap(app.buttons["Workspaces"].firstMatch, "Workspaces tab") }])
                  }, expect: "Approve this iPhone", timeout: 60),
            Scene(id: "banner-waiting-pairing-reset", args: Self.list, faults: "live=on,pair=reset", reach: { app in
                      // The Mac asks at once, before the account's team is in, so the shell keeps quiet; coming back
                      // to Workspaces (Settings, then Workspaces) shows the ask (LiveCoordinator.showing -> askAgainOnOpen).
                      C.steps([{ C.pause(6); return nil }, { C.tap(app.buttons["Settings"].firstMatch, "Settings tab") },
                               { C.pause(1.5); return C.tap(app.buttons["Workspaces"].firstMatch, "Workspaces tab") }])
                  }, expect: "again on", timeout: 60),
            Scene(id: "banner-updating", args: Self.list, faults: "maclist=hang", expect: "Updating", timeout: 25),
        ])
    }

    @MainActor
    func testDesignLists() {
        run([
            Scene(id: "skeleton-list", args: Self.list, faults: "live=fresh,svc=hang", expect: "Loading workspaces", timeout: 25, hold: 0.8),
            Scene(id: "shimmer", args: Self.list, faults: "live=fresh,svc=hang", expect: "Loading workspaces", timeout: 25, hold: 0.3,
                  after: { app in C.pause(0.8); self.extraShot("shimmer", "later") }),
            Scene(id: "empty-state", args: Self.list, faults: "live=fresh,svc=fail", expect: "Couldn't load workspaces", timeout: 30),
            Scene(id: "retry-button", args: Self.list, faults: "live=fresh,svc=fail", expect: "Couldn't load workspaces", timeout: 30,
                  after: { app in
                      let retry = app.buttons.matching(NSPredicate(format: "label == 'Retry' OR label == 'Try Again'")).firstMatch
                      guard retry.exists else { return }
                      retry.tap()
                      self.extraShot("retry-button", "spinning")
                  }),
            Scene(id: "pull-to-refresh", args: Self.list, env: ["CMUX_MOBILE_LIST_REFRESH_SECONDS": "60"], reach: { app in
                guard app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30) else { return "no rows" }
                let row = app.buttons["workspace.row.ws-cmux"]
                row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                    .press(forDuration: 0.05, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 9)))
                C.pause(1)
                return nil
            }, hold: 0),
            Scene(id: "quiet-status-gate", args: Self.list, faults: "maclist=hang",
                  reach: { app in C.steps([{ C.wait(app.buttons["workspace.row.ws-cmux"], "rows", timeout: 30) }, { C.pause(3); return nil }]) },
                  hold: 0, after: { app in
                      if C.label(app, contains: "Updating").waitForExistence(timeout: 20) {
                          C.pause(0.5)
                          self.extraShot("quiet-status-gate", "after-10s")
                      }
                  }),
            Scene(id: "toast", args: Self.list + ["-cmux-mobile-lose-next-create"], reach: { app in
                C.steps([{ C.wait(app.buttons["workspace.row.ws-cmux"], "rows", timeout: 30) }, { C.tap(C.any(app, "workspaces.new"), "New Workspace") }])
            }, expectID: "toast.detail", timeout: 25),
            Scene(id: "spinner-roles", args: Self.list, faults: "live=fresh,svc=hang", expect: "Loading workspaces", timeout: 25, hold: 0.5,
                  after: { app in
                      // Each role on a real screen: thinking (a working workspace's dots), connecting (a terminal's line),
                      // page (a file preview loading), button (sign-in's Continue).
                      func relaunch(_ args: [String], _ faults: String, _ env: [String: String] = [:]) {
                          app.terminate()
                          app.launchArguments = ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES",
                                                 "-cmuxMobile.settings.appearance", XCUIDevice.shared.appearance == .dark ? "dark" : "light"] + args
                          app.launchEnvironment = ["CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_FAULTS": faults].merging(env) { $1 }
                          app.launch()
                      }
                      relaunch(Self.list, "")
                      if C.label(app, contains: "is working").waitForExistence(timeout: 30) {
                          C.pause(0.5); self.extraShot("spinner-roles", "thinking")
                      }
                      relaunch(Self.macTerminals("answers"), "terminal.attach=hang")
                      if Self.open(app, "ws-ios") == nil, C.label(app, contains: "Connecting to Demo Mac").waitForExistence(timeout: 20) {
                          C.pause(0.5); self.extraShot("spinner-roles", "connecting")
                      }
                      relaunch(Self.list, "artifacts.load=hang")
                      if Self.filesAndLinks(app, row: "README.md") == nil, C.any(app, "artifact.loading").waitForExistence(timeout: 10) {
                          C.pause(0.8); self.extraShot("spinner-roles", "page")
                      }
                  }),
        ])
    }
}
