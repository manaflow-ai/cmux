import CmuxNextActions
import CmuxNextDesign
import CmuxNextSidebar
import Foundation
import Observation
import os
import Testing

/// Repeated no-op writes on `@Observable` collections must trigger 0 `withObservationTracking`
/// invalidations instead of waking every subscribed sidebar/menu/tab observer per call.
@MainActor @Suite struct QuietWriteObservationTests {
    private func countInvalidations(
        iterations: Int = 1_000,
        read: () -> Void,
        write: () -> Void
    ) -> (invalidations: Int, elapsedMicroseconds: Double) {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let clock = ContinuousClock()
        let start = clock.now
        for _ in 0..<iterations {
            withObservationTracking {
                read()
            } onChange: {
                count.withLock { $0 += 1 }
            }
            write()
        }
        let elapsed = start.duration(to: clock.now)
        let micros = Double(elapsed.components.seconds) * 1_000_000
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000
        return (count.withLock { $0 }, micros)
    }

    @Test func actionRegistryNoOpShortcutAndUnbindWritesTriggerZeroInvalidations() {
        let registry = ActionRegistry()
        let actionID: ActionID = "newTab"
        let shortcut = Shortcut("k", modifiers: [.command])
        let chord = ShortcutChord(Shortcut("b", modifiers: [.control]), Shortcut("c", modifiers: []))

        let removeNoOp = countInvalidations(
            read: {
                _ = registry.shortcutOverrides
                _ = registry.chordOverrides
                _ = registry.alternateShortcuts
            },
            write: { registry.removeShortcutOverride(for: actionID) }
        )
        #expect(removeNoOp.invalidations == 0)

        let unbindNoOp = countInvalidations(
            read: { _ = registry.actions },
            write: { registry.unbind(actionID) }
        )
        #expect(unbindNoOp.invalidations == 0)

        // Setting an override triggers an invalidation once; repeating the identical override triggers 0.
        let setFirst = countInvalidations(
            iterations: 1,
            read: { _ = registry.shortcutOverrides },
            write: { registry.setShortcutOverride(shortcut, for: actionID) }
        )
        #expect(setFirst.invalidations == 1)

        let setRepeat = countInvalidations(
            read: {
                _ = registry.shortcutOverrides
                _ = registry.chordOverrides
                _ = registry.alternateShortcuts
            },
            write: { registry.setShortcutOverride(shortcut, for: actionID) }
        )
        #expect(setRepeat.invalidations == 0)

        // Switching to a chord invalidates once; repeating the identical chord triggers 0.
        let chordFirst = countInvalidations(
            iterations: 1,
            read: { _ = registry.chordOverrides },
            write: { registry.setChordOverride(chord, for: actionID) }
        )
        #expect(chordFirst.invalidations == 1)

        let chordRepeat = countInvalidations(
            read: {
                _ = registry.shortcutOverrides
                _ = registry.chordOverrides
                _ = registry.alternateShortcuts
            },
            write: { registry.setChordOverride(chord, for: actionID) }
        )
        #expect(chordRepeat.invalidations == 0)

        // Removing the present override invalidates once; subsequent removals trigger 0.
        let removePresent = countInvalidations(
            iterations: 1,
            read: { _ = registry.chordOverrides },
            write: { registry.removeShortcutOverride(for: actionID) }
        )
        #expect(removePresent.invalidations == 1)

        print(String(
            format: "quiet-write bench ActionRegistry: removeNoOp=%d/1000 (%.1fus) setRepeat=%d/1000 (%.1fus) chordRepeat=%d/1000 (%.1fus)",
            removeNoOp.invalidations, removeNoOp.elapsedMicroseconds,
            setRepeat.invalidations, setRepeat.elapsedMicroseconds,
            chordRepeat.invalidations, chordRepeat.elapsedMicroseconds
        ))
    }

    @Test func closingWorkspacesNoOpEndTriggersZeroInvalidations() {
        let closing = ClosingWorkspaces()
        let noOp = countInvalidations(
            read: { _ = closing.ids },
            write: { closing.end("ws-missing", refused: false, in: nil) }
        )
        #expect(noOp.invalidations == 0)

        #expect(closing.begin("ws-1", among: ["ws-1", "ws-2"]))
        let realEnd = countInvalidations(
            iterations: 1,
            read: { _ = closing.ids },
            write: { closing.end("ws-1", refused: false, in: nil) }
        )
        #expect(realEnd.invalidations == 1)

        let repeatEnd = countInvalidations(
            read: { _ = closing.ids },
            write: { closing.end("ws-1", refused: false, in: nil) }
        )
        #expect(repeatEnd.invalidations == 0)

        print(String(
            format: "quiet-write bench ClosingWorkspaces: endNoOp=%d/1000 (%.1fus)",
            noOp.invalidations, noOp.elapsedMicroseconds
        ))
    }

    @Test func designSettingsNoOpNilOverrideTriggersZeroInvalidations() {
        let settings = DesignSettings()
        let noOp = countInvalidations(
            read: { _ = settings.pageMetrics },
            write: { settings.setOverride(.composerPadding, nil) }
        )
        #expect(noOp.invalidations == 0)

        let setReal = countInvalidations(
            iterations: 1,
            read: { _ = settings.pageMetrics },
            write: { settings.setOverride(.composerPadding, 12) }
        )
        #expect(setReal.invalidations == 1)

        let clearReal = countInvalidations(
            iterations: 1,
            read: { _ = settings.pageMetrics },
            write: { settings.setOverride(.composerPadding, nil) }
        )
        #expect(clearReal.invalidations == 1)

        print(String(
            format: "quiet-write bench DesignSettings: clearNilNoOp=%d/1000 (%.1fus)",
            noOp.invalidations, noOp.elapsedMicroseconds
        ))
    }
}
