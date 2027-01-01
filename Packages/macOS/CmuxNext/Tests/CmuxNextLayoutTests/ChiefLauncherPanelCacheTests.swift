import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Foundation
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct ChiefLauncherPanelCacheTests {
    @Test func deduplicatesFrameSavesAndDetectsExternalDefaultsDrift() throws {
        _ = NSApplication.shared
        let suite = "ChiefLauncherPanelCacheTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        let frames = FloatingChatFrames(defaults: defaults, storageKey: ChiefLauncherPanel.framesKey)
        let panel = ChiefLauncherPanel(frames: frames)
        defer {
            panel.dismiss()
            panel.close()
        }

        let rectA = CGRect(x: 120, y: 180, width: 520, height: 420)
        panel.saveFrame(rectA, onDisplay: "display-1")
        #expect(panel.frameSaveCount == 1)
        #expect(frames.frame(onDisplay: "display-1") == rectA)

        // Repeated saves with identical display and rect skip redundant UserDefaults writes.
        panel.saveFrame(rectA, onDisplay: "display-1")
        panel.saveFrame(rectA, onDisplay: "display-1")
        #expect(panel.frameSaveCount == 1)

        // Moving to a new rect or display writes immediately.
        let rectB = CGRect(x: 220, y: 180, width: 520, height: 420)
        panel.saveFrame(rectB, onDisplay: "display-1")
        #expect(panel.frameSaveCount == 2)

        panel.saveFrame(rectB, onDisplay: "display-2")
        #expect(panel.frameSaveCount == 3)

        // External UserDefaults reset is detected via live read and re-persisted.
        defaults.removeObject(forKey: ChiefLauncherPanel.framesKey)
        panel.saveFrame(rectB, onDisplay: "display-2")
        #expect(panel.frameSaveCount == 4)
        #expect(frames.frame(onDisplay: "display-2") == rectB)
    }

    @Test func skipsRedundantFirstResponderChangeCallbacks() {
        _ = NSApplication.shared
        let frames = FloatingChatFrames(defaults: .standard, storageKey: "ChiefLauncherPanelCacheTests.unused")
        let panel = ChiefLauncherPanel(frames: frames)
        defer { panel.close() }

        var callbacks = 0
        panel.onFirstResponderChange = { callbacks += 1 }
        _ = panel.makeFirstResponder(nil)
        let baseline = callbacks
        _ = panel.makeFirstResponder(nil)
        #expect(callbacks == baseline)
    }
}
