import AppKit
@testable import CmuxNextTerminal
import CmuxNextWakeupsTestSupport
import Testing

/// A new terminal builds no Restart or Retry button or dimensions chip: a rounded NSButton's bezel is
/// sized and laid out through SwiftUI, measured in every split's first frame
/// (app-eff/split-close-cost). Each is built the first time it shows, and then shows as before.
@MainActor @Suite struct TerminalHostLazyOverlaysTests {
    static func buttons(in host: NSView) -> [NSButton] {
        host.subviews.flatMap { view in (view as? NSButton).map { [$0] } ?? buttons(in: view) }
    }

    @Test func aNewTerminalHasNoButtons() {
        let host = TerminalHostView()
        host.showStatus(.connected)
        host.onRestart = {}
        host.showSizedFor(nil)
        #expect(Self.buttons(in: host).isEmpty)
        #expect(host.sizedForText == nil)
    }

    @Test func restartShowsOnceTheShellEndedWithAnAction() {
        let host = TerminalHostView()
        host.showStatus(.exited)
        #expect(Self.buttons(in: host).isEmpty, "no action: no button")
        var restarted = false
        host.onRestart = { restarted = true }
        let restart = Self.buttons(in: host).compactMap { $0 as? TerminalRestartButton }
        #expect(restart.count == 1)
        #expect(restart.first?.isHidden == false)
        restart.first?.onRestart?()
        #expect(restarted)
        host.showStatus(.connected)
        #expect(restart.first?.isHidden == true)
        host.onRestart = nil
        host.showStatus(.exited)
        #expect(restart.first?.isHidden == true, "the action went away")
    }

    /// A failed attach shows no Retry button (Leo, 2026-11-22: a vacuous "try again" is just done): the view
    /// re-attaches by itself while it shows.
    @Test func aFailedAttachShowsNoRetryButton() async throws {
        let clock = ManualClock()
        let host = TerminalHostView(clock: clock)
        host.showStatus(.disconnected(.connectionLost, reconnecting: true))
        host.showStatus(.disconnected(.turnedOffByOrganization, reconnecting: false))
        #expect(Self.buttons(in: host).isEmpty)
        host.showStatus(.connected)
        host.showStatus(.disconnected(.attachFailed, reconnecting: false))
        clock.advance(by: .seconds(TerminalStatusBanner.disconnectedRevealDelay))
        for _ in 0..<200 where host.statusLabelWaits { await Task.yield() }
        #expect(Self.buttons(in: host).isEmpty)
    }

    /// The dimensions chip is one view, itself the button (no NSButton bezel to size), built the first
    /// time a notice shows and kept: it reads the grid and says the long form in its tooltip.
    @Test func sizedForBuildsTheChipWhenItShows() {
        let host = TerminalHostView()
        let notice = TerminalSizedFor(deviceName: "Maya's iPhone", deviceKind: "iphone", sameDevice: false,
                                      grid: TerminalGridSize(columns: 54, rows: 44), symbol: "iphone")
        host.showSizedFor(notice)
        #expect(host.sizedForText == "Sized for Maya's iPhone · 54×44")
        #expect(host.sizedForDimensions == "54×44")
        #expect(Self.buttons(in: host).isEmpty, "the chip is no NSButton")
        let chip = host.connectedDevicesAnchor
        #expect(chip?.toolTip == "Sized for Maya's iPhone · 54×44")
        #expect(chip?.accessibilityRole() == .button)
        host.showSizedFor(nil)
        #expect(host.sizedForText == nil)
        #expect(host.connectedDevicesAnchor == nil)
        host.showSizedFor(notice)
        #expect(host.connectedDevicesAnchor === chip, "built once")
    }
}

/// The Fix chip (design/terminal-fix-chip-gallery.html A): a failed command offers Fix while the App gave an action;
/// success, Ctrl-C, Return, the close button and Fix itself hide it, and it is built once, the first time it shows.
@MainActor @Suite struct TerminalFixChipTests {
    static func failed(_ code: Int?) -> TerminalCommandResult { TerminalCommandResult(exitCode: code, duration: .seconds(1)) }

    @Test func aFailureOffersFixOnlyWithAnAction() {
        let host = TerminalHostView()
        host.commandFinished(Self.failed(101))
        #expect(host.fixChipText == nil, "no action, no chip")
        #expect(TerminalHostLazyOverlaysTests.buttons(in: host).isEmpty)
        var fixed = 0
        host.onFixCommand = { fixed += 1 }
        host.commandFinished(Self.failed(101))
        #expect(host.fixChipText == "Exit 101")
        host.commandFinished(Self.failed(0))
        #expect(host.fixChipText == nil, "a success hides it")
        host.commandFinished(Self.failed(130))
        #expect(host.fixChipText == nil, "Ctrl-C is the person's choice")
        host.commandFinished(Self.failed(nil))
        #expect(host.fixChipText == nil, "no status is not a failure")
        host.commandFinished(Self.failed(2))
        let fix = TerminalHostLazyOverlaysTests.buttons(in: host).first { $0.title == "Fix" }
        fix?.performClick(nil)
        #expect(fixed == 1)
        #expect(host.fixChipText == nil, "Fix hides it")
        #expect(TerminalHostLazyOverlaysTests.buttons(in: host).count == 2, "built once: Fix and close")
    }

    @Test func returnAndTheCloseButtonHideIt() {
        let host = TerminalHostView()
        host.onFixCommand = {}
        host.commandFinished(Self.failed(1))
        #expect(host.offersFix)
        host.commandSubmitted()
        #expect(!host.offersFix)
        host.commandFinished(Self.failed(1))
        let close = TerminalHostLazyOverlaysTests.buttons(in: host).first { $0.title.isEmpty }
        close?.performClick(nil)
        #expect(!host.offersFix)
        host.commandFinished(Self.failed(1))
        host.onFixCommand = nil
        #expect(!host.offersFix, "taking the action away hides it")
    }
}
