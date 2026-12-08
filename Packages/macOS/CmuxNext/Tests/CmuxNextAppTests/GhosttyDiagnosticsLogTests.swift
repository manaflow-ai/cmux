@testable import CmuxNextApp
import CmuxNextSettings
@testable import CmuxNextTerminal
import Foundation
import Testing

/// The Ghostty config lines cmux does not apply go to the app log and to `cmux ghostty diagnostics`,
/// never to Settings (2026-12-08: "what is the point of this?" about the Settings card): the model
/// logs each distinct list once per config change, and the palette's Show Ghostty Config
/// Diagnostics writes the socket report it opens.
@MainActor struct GhosttyDiagnosticsLogTests {
    private static let quickTerminal = GhosttyConfigDiagnostic(
        kind: .keybindAction, name: "toggle_quick_terminal", file: "/tmp/ghostty/config", line: 2, support: GhosttyUnsupported(.later))
    private static let decoration = GhosttyConfigDiagnostic(
        kind: .key, name: "window-decoration", file: "/tmp/ghostty/config", line: 4,
        support: GhosttyUnsupported(.superseded, replacement: "window.titlebar"))
    private static let invalid = GhosttyConfigDiagnostic(kind: .invalid, name: "bogus: unknown field")

    @Test func eachDistinctListIsLoggedOnceAndColorOverridesStayCurrent() async {
        let state = State()
        state.snapshot = GhosttyConfigDiagnosticsSnapshot(diagnostics: [Self.quickTerminal],
                                                          colorOverrides: [GhosttyColorOverride(key: "background", file: "/tmp/ghostty/config", line: 1)])
        let model = GhosttyDiagnosticsModel(read: { state.snapshot }, log: { state.logs.append($0) }, notifications: NotificationCenter())
        await model.pending?.value
        #expect(state.logs == [[Self.quickTerminal]])
        #expect(model.colorOverrides.map(\.key) == ["background"])

        model.refresh() // a reload that changed nothing here logs nothing
        await model.pending?.value
        #expect(state.logs.count == 1)

        state.snapshot = GhosttyConfigDiagnosticsSnapshot(diagnostics: [Self.decoration, Self.quickTerminal])
        model.refresh()
        await model.pending?.value
        #expect(state.logs.last == [Self.decoration, Self.quickTerminal])
        #expect(model.colorOverrides.isEmpty)
    }

    @Test func aConfigChangeNotificationReadsAgain() {
        let state = State()
        let center = NotificationCenter()
        let model = GhosttyDiagnosticsModel(read: { state.reads += 1; return nil }, log: { _ in }, notifications: center)
        #expect(state.reads == 1)
        center.post(name: GhosttyRuntime.configDidChange, object: nil) // delivered on the main queue, here at once
        #expect(state.reads == 2)
        withExtendedLifetime(model) {}
    }

    @Test func eachLogLineSaysWhereWhatAndWhy() {
        let home = NSHomeDirectory()
        let inHome = GhosttyConfigDiagnostic(kind: .keybindAction, name: "toggle_quick_terminal",
                                             file: home + "/.config/ghostty/config", line: 2, support: GhosttyUnsupported(.later))
        #expect(GhosttyDiagnosticsModel.lines([inHome, Self.decoration, Self.invalid]) == [
            "~/.config/ghostty/config:2 keybind-action toggle_quick_terminal later",
            "/tmp/ghostty/config:4 key window-decoration superseded, use window.titlebar",
            "invalid bogus: unknown field",
        ])
    }

    @Test func showDiagnosticsWritesTheSocketReport() async throws {
        let control = GhosttyDiagnosticsControl(snapshot: {
            GhosttyConfigDiagnosticsSnapshot(diagnostics: [Self.quickTerminal], files: ["/tmp/ghostty/config"])
        })
        let url = FileManager.default.temporaryDirectory.appending(path: "ghostty-diagnostics-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let written = try await SettingsHandlers.writeGhosttyDiagnostics(control: control, to: url)
        let report = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: written))
        #expect(report == (await control.report()))
        let text = try String(contentsOf: written, encoding: .utf8)
        #expect(text.contains("\"name\" : \"toggle_quick_terminal\""))
        #expect(text.contains("\"reason\" : \"later\""))
    }

    @MainActor private final class State {
        var snapshot: GhosttyConfigDiagnosticsSnapshot?
        var logs: [[GhosttyConfigDiagnostic]] = []
        var reads = 0
    }
}
