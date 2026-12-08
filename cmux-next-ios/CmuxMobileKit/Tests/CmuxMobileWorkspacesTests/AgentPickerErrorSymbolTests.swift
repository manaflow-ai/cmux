#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// I37 (Aziz, 2026-12-03): every agent picker error shows one symbol ("keep one icon for all
/// picker errors"), and New Agent Chat's loading is the plain spinner with no words pressed
/// against it ("just use a normal native spinner"). These fail if a second error symbol or the
/// labeled spinner comes back.
@Suite struct AgentPickerErrorSymbolTests {
    static var workspaces: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CmuxMobileWorkspaces")
    }

    static func source(_ name: String) throws -> String {
        try String(contentsOf: workspaces.appendingPathComponent(name), encoding: .utf8)
    }

    @Test func everyPickerErrorShowsTheOneSymbol() throws {
        #expect(TaskComposerPhase.pickerErrorSymbol == "exclamationmark.triangle")
        let composer = try Self.source("TaskComposerScreen.swift")
        let chooser = try Self.source("AgentChooser.swift")
        // New Task's agent pill: "Couldn't load agents" and "No agents".
        #expect(composer.components(separatedBy: "Image(systemName: TaskComposerPhase.pickerErrorSymbol)").count - 1 == 2)
        // New Agent Chat: "Couldn't load the agents".
        #expect(chooser.contains("Label(\"Couldn't load the agents\", systemImage: TaskComposerPhase.pickerErrorSymbol)"))
        for retired in ["person.crop.circle.badge.exclamationmark", "\"exclamationmark.circle\""] {
            #expect(!composer.contains(retired), "\(retired)")
            #expect(!chooser.contains(retired), "\(retired)")
        }
    }

    @Test func newAgentChatLoadsWithThePlainSpinner() throws {
        let chooser = try Self.source("AgentChooser.swift")
        #expect(!chooser.contains("CmuxSpinner(label:"))
        #expect(chooser.contains("CmuxSpinner().controlSize(.large)"))
    }

    /// New Task's agent pill: the spinner is drawn at the size of its 14 pt frame (small), so it
    /// keeps the pill's gap to "Agents"; the regular 20 pt spinner overflowed into the name.
    @Test func theAgentPillSpinnerFitsItsFrame() throws {
        let composer = try Self.source("TaskComposerScreen.swift")
        #expect(composer.contains("CmuxSpinner().controlSize(.small)\n                        .frame(width: 14, height: 14)"))
        #expect(!composer.contains("CmuxSpinner()\n                        .frame(width: 14, height: 14)"))
    }
}
#endif
