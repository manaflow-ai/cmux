import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// CMUX-2265: Cmd-Z takes back the person's own steps; a step an agent made (a run that is not the person's) goes on
/// its own stack, so the person's next Cmd-Z never undoes it, and that stack undoes and redoes it.
@MainActor
@Suite(.serialized, .closesItsWindows)
struct ToastUndoStepAgentStackTests {
    private static func window() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless],
                 backing: .buffered, defer: true)
    }

    private func asAgent<T>(_ body: () throws -> T) rethrows -> T {
        let person = CmuxToastCenter.shared.causeOfUntagged
        CmuxToastCenter.shared.causeOfUntagged = { .background }
        defer { CmuxToastCenter.shared.causeOfUntagged = person }
        return try body()
    }

    @Test func anAgentsStepIsNotOnTheWindowsStack() throws {
        let window = Self.window()
        defer { window.closeAfterTest(); ToastUndoStep.agentSteps.removeAllActions() }
        let manager = try #require(window.undoManager)
        var pins: [String] = []
        func pin(_ state: String, back: String) {
            pins.append(state)
            ToastUndoStep.attach(title: "Pin", filling: nil, undoManager: manager, handle: nil) { pin(back, back: state) }
        }
        pin("mine", back: "unpinned")
        asAgent { pin("agent's", back: "mine") }
        #expect(manager.undoActionName == "Pin")
        manager.undo()
        #expect(pins == ["mine", "agent's", "unpinned"], "the person's Cmd-Z took back their own pin, not the agent's")
        #expect(ToastUndoStep.undoAgentStep())
        #expect(pins.last == "mine", "the agent's stack took back the agent's pin")
        #expect(ToastUndoStep.agentSteps.canRedo, "and keeps its redo")
        #expect(!ToastUndoStep.undoAgentStep(), "nothing left to take back")
    }

    @Test func anAgentsPendingStepWaitsOnTheAgentStack() throws {
        let window = Self.window()
        defer { window.closeAfterTest(); ToastUndoStep.agentSteps.removeAllActions() }
        let manager = try #require(window.undoManager)
        var undone = false
        let step = asAgent { ToastUndoStep.pending(title: "Move", undoManager: manager, handle: nil) }
        step.fillPending(title: "Move") { undone = true }
        #expect(!manager.canUndo)
        #expect(ToastUndoStep.undoAgentStep())
        #expect(undone)
    }

    /// An agent making changes for hours keeps at most ``ToastUndoStep/agentLimit`` steps: older ones and their
    /// inverses are let go, so memory stays flat.
    @Test func theAgentStackKeepsItsNewestStepsOnly() throws {
        let window = Self.window()
        defer { window.closeAfterTest(); ToastUndoStep.agentSteps.removeAllActions() }
        let manager = try #require(window.undoManager)
        var undone: [Int] = []
        asAgent {
            for index in 0..<(ToastUndoStep.agentLimit + 20) {
                ToastUndoStep.attach(title: "Pin", filling: nil, undoManager: manager, handle: nil) { undone.append(index) }
            }
        }
        var count = 0
        while ToastUndoStep.undoAgentStep() { count += 1 }
        #expect(count == ToastUndoStep.agentLimit)
        #expect(undone.first == ToastUndoStep.agentLimit + 19, "the newest first")
        #expect(undone.min() == 20, "the 20 oldest were let go")
    }
}
