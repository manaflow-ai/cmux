import CmuxNextTabs
import Observation
import os
import Testing

@MainActor
struct TabStripSelectedPresenceTests {
    @Test func selectedPresenceTracksSelectionAndDoesNotWakeOnBackgroundTabMutations() {
        var first = TabItem(id: TabID("t0"), title: "Selected")
        first.presence = TabPresence(colorKey: "agent-a", summary: "Agent A")
        var tabs = [first]
        for i in 1...40 {
            tabs.append(TabItem(id: TabID("t\(i)"), title: "Background \(i)"))
        }
        let model = TabStripModel(tabs: tabs, selectedID: TabID("t0"))
        #expect(model.selectedPresence == first.presence)

        // Compare observation wakes: reading `selectedPresence` ignores background tab edits,
        // whereas walking `model.tabs` wakes on every single edit.
        let scopedWakes = OSAllocatedUnfairLock(initialState: 0)
        let scanWakes = OSAllocatedUnfairLock(initialState: 0)
        for step in 1...40 {
            withObservationTracking { _ = model.selectedPresence } onChange: {
                scopedWakes.withLock { $0 += 1 }
            }
            withObservationTracking { _ = model.tabs.first { $0.id == model.selectedID }?.presence } onChange: {
                scanWakes.withLock { $0 += 1 }
            }
            model.tabs[step].title = "Updated \(step)"
            model.tabs[step].isUnread = true
        }
        #expect(scopedWakes.withLock { $0 } == 0)
        #expect(scanWakes.withLock { $0 } == 40)

        // Updating the selected tab's presence wakes `selectedPresence` immediately.
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = model.selectedPresence } onChange: {
            changed.withLock { $0 = true }
        }
        let updatedPresence = TabPresence(colorKey: "agent-b", summary: "Agent B", drive: .browser)
        model.tabs[0].presence = updatedPresence
        #expect(changed.withLock { $0 })
        #expect(model.selectedPresence == updatedPresence)

        // Switching to a tab with nil presence clears `selectedPresence` and wakes observers.
        let switched = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = model.selectedPresence } onChange: {
            switched.withLock { $0 = true }
        }
        model.selectedID = TabID("t1")
        #expect(switched.withLock { $0 })
        #expect(model.selectedPresence == nil)
    }
}
