import AppKit
@testable import CmuxNextOnboarding
import Foundation
import Testing

/// The Dock and menu bar during onboarding: auto-hidden while the stage is in front so AppKit keeps
/// `NSWindow.performMiniaturize` and the yellow minimize traffic light enabled (`.hideDock` greys it out),
/// while the person's own options come back at every hand-off, on finish and on skip, and are never saved as hidden.
struct ImmersiveStagePresentationTests {
    typealias Options = NSApplication.PresentationOptions

    @Test func stageAutoHidesDockAndMenuBarWithoutDisablingMinimize() {
        #expect(StagePresentation.stage == [.autoHideDock, .autoHideMenuBar])
        #expect(!StagePresentation.stage.contains(.hideDock), ".hideDock disables the yellow minimize traffic light in AppKit")
        let shown = StagePresentation.target(stageInFront: true, saved: [], current: [])
        #expect(shown == StagePresentation.stage)
    }

    @Test func handoffFinishAndSkipGiveThePersonTheirOptionsBack() {
        let mine: Options = [.disableHideApplication]
        // Hand-off (System Settings, a browser, a prompt), or the app is no longer in front.
        #expect(StagePresentation.target(stageInFront: false, saved: mine, current: StagePresentation.stage) == mine)
        // Finish and skip restore the saved options; with none saved, whatever onboarding set is stripped.
        #expect(StagePresentation.target(stageInFront: false, saved: nil, current: StagePresentation.stage) == [])
        #expect(StagePresentation.target(stageInFront: false, saved: nil, current: [.hideDock, .hideMenuBar, .disableHideApplication]) == mine)
    }

    @Test func hiddenOptionsAreNeverSavedAsThePersons() {
        // A relaunch mid-onboarding, or an older build's auto-hide still set, must not be saved and restored as theirs.
        let current: Options = [.hideDock, .hideMenuBar, .autoHideDock, .autoHideMenuBar, .disableHideApplication]
        #expect(StagePresentation.personal(from: current) == [.disableHideApplication])
        #expect(StagePresentation.personal(from: StagePresentation.stage).isEmpty)
        let fullScreenCurrent: Options = [.fullScreen, .autoHideDock, .autoHideMenuBar]
        #expect(StagePresentation.personal(from: fullScreenCurrent).isEmpty)
        #expect(StagePresentation.target(stageInFront: true, saved: [], current: fullScreenCurrent) == fullScreenCurrent)
        #expect(StagePresentation.target(stageInFront: false, saved: [], current: fullScreenCurrent) == fullScreenCurrent)
    }

    /// Every place onboarding sets the Dock and menu bar goes through `StagePresentation`, so a new path can't
    /// hide them with options that never come back.
    @Test func onboardingSetsTheDockOnlyThroughStagePresentation() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/CmuxNextOnboarding")
        let pattern = try Regex(#"\.(auto)?[hH]ide(Dock|MenuBar)\b"#)
        var offenders: [String] = []
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift", url.lastPathComponent != "StagePresentation.swift" else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") && line.contains(pattern) {
                offenders.append("\(url.lastPathComponent):\(index + 1)")
            }
        }
        #expect(offenders.isEmpty, "set the Dock and menu bar through StagePresentation: \(offenders)")
    }
}
