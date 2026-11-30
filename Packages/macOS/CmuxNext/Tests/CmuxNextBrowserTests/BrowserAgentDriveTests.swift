import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// RFD 0125 D7.5: while an agent drives a browser pane, the pane shows the D1 ring on the profile button, a 2 pt
/// border in the agent's color and a Stop control (each gallery variant a subset, Stop always); Stop asks the host
/// to end that agent's control.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserAgentDriveTests {
    private func chrome() -> (BrowserChromeView, NSWindow) {
        let engine = MockBrowserEngine()
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        let chrome = BrowserChromeView(tab: tab)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        chrome.frame = window.contentView!.bounds
        window.contentView!.addSubview(chrome)
        chrome.toolbarButtons.profileBadge = BrowserProfileBadge(monogram: "W", color: nil, name: "Work")
        chrome.layoutSubtreeIfNeeded()
        return (chrome, window)
    }

    /// A fixed color: a dynamic system color can resolve another way in the chrome's theme scope.
    static let pink = NSColor(srgbRed: 1, green: 0.2, blue: 0.6, alpha: 1)

    private func drive(_ marks: BrowserAgentDrive.Marks) -> BrowserAgentDrive {
        BrowserAgentDrive(session: "s-1", label: "Codex", color: Self.pink, marks: marks)
    }

    @Test func eachVariantShowsItsMarksAndStop() {
        let (chrome, window) = chrome()
        defer { window.close() }
        let pink = Self.pink.cgColor
        for marks in BrowserAgentDrive.Marks.allCases {
            chrome.agentMarks.drive = drive(marks)
            #expect(((chrome.contentContainer.layer?.borderWidth ?? 0) > 0) == marks.showsBorder, "\(marks)")
            if marks.showsBorder { #expect(chrome.contentContainer.layer?.borderColor == pink) }
            #expect((chrome.toolbarButtons.shownAgentRing != nil) == marks.showsRing, "\(marks)")
            #expect(chrome.agentMarks.stopButton != nil, "\(marks): Stop shows in every variant")
            #expect(chrome.agentMarks.stopButton?.toolTip == Strings.agentDriveStopHelp("Codex"))
        }
        chrome.agentMarks.drive = nil
        #expect(chrome.contentContainer.layer?.borderWidth == 0)
        #expect(chrome.toolbarButtons.shownAgentRing == nil)
        #expect(chrome.agentMarks.stopButton == nil)
    }

    /// The agent's border wins over focus mode's gray; when the agent goes, focus mode's outline stays.
    @Test func agentBorderOverFocusMode() {
        let (chrome, window) = chrome()
        defer { window.close() }
        chrome.showsFocusModeIndicator = true
        chrome.agentMarks.drive = drive(.ringBorderStop)
        #expect(chrome.contentContainer.layer?.borderColor == Self.pink.cgColor)
        chrome.agentMarks.drive = nil
        #expect((chrome.contentContainer.layer?.borderWidth ?? 0) > 0)
        #expect(chrome.contentContainer.layer?.borderColor != Self.pink.cgColor)
    }

    @Test func stopAsksTheHostForThatSession() {
        let (chrome, window) = chrome()
        defer { window.close() }
        var stopped: [String] = []
        chrome.agentMarks.onStop = { stopped.append($0) }
        chrome.agentMarks.drive = drive(.borderStop)
        chrome.agentMarks.stopButton?.performClick(nil)
        #expect(stopped == ["s-1"])
    }

    /// The pane's tab state carries the drive across tab switches, as focus mode's outline does.
    @Test func tabStateAppliesOnBind() {
        let state = BrowserChromeTabState()
        state.agentDrive = drive(.ringStop)
        #expect(state.agentDrive?.marks == .ringStop)
    }
}
