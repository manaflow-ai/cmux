import AppKit
@testable import CmuxNextOnboarding
import Foundation
import Testing

/// The Dock and menu bar during Theater Window onboarding: never hidden or auto-hidden while the
/// stage is in front, while any legacy hidden options from an older build are stripped cleanly.
struct ImmersiveStagePresentationTests {
    typealias Options = NSApplication.PresentationOptions

    @Test func theaterWindowNeverHidesDockOrMenuBar() {
        #expect(StagePresentation.stage.isEmpty)
        #expect(!StagePresentation.stage.contains(.hideDock))
        #expect(!StagePresentation.stage.contains(.autoHideDock))
        #expect(!StagePresentation.stage.contains(.hideMenuBar))
        #expect(!StagePresentation.stage.contains(.autoHideMenuBar))
        let mine: Options = [.disableHideApplication]
        #expect(StagePresentation.target(stageInFront: true, saved: mine, current: []) == mine)
        #expect(StagePresentation.target(stageInFront: true, saved: [], current: []) == [])
    }

    @Test func handoffFinishAndSkipStripLegacyHiddenOptionsAndRestoreSavedOptions() {
        let mine: Options = [.disableHideApplication]
        let legacy: Options = [.autoHideDock, .autoHideMenuBar]
        #expect(StagePresentation.target(stageInFront: false, saved: mine, current: legacy) == mine)
        #expect(StagePresentation.target(stageInFront: false, saved: nil, current: legacy) == [])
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
