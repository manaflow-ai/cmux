import Foundation
import Testing
@testable import CmuxNextDaemon

/// `set-terminal-keep`, `set-terminal-tail-pin`, `terminal-last-command` and `terminal-resume-command` on the wire:
/// each names its terminal by exactly one of two fields (the schema's one-of), now a generated `Target` enum
/// (swift_app/bindings.json `one_of`). These hold the JSON line and the gate the same as the hand-written types.
struct GeneratedOneOfTargetWireTests {
    private func line(_ request: some DaemonRequest) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: WireCoding.encodeRequest(request, id: 1))
    }

    private func envelope(_ command: String, _ fields: [String: JSONValue]) -> JSONValue {
        .object(fields.merging(["id": .number(1), "cmd": .string(command)]) { $1 })
    }

    private let surface = SurfaceID(rawValue: 7)
    private let terminal = TerminalID(rawValue: "0123456789abcdef0123456789abcdef")

    @Test func keepSendsTheOneTargetFieldAndTheFlag() throws {
        #expect(try line(SetTerminalKeepRequest(.surface(surface), keep: true)) ==
            envelope("set-terminal-keep", ["surface": .number(7), "keep": .bool(true)]))
        #expect(try line(SetTerminalKeepRequest(.terminal(terminal), keep: false)) ==
            envelope("set-terminal-keep", ["terminal_id": .string(terminal.rawValue), "keep": .bool(false)]))
        #expect(SetTerminalKeepRequest.requiredCapability == DaemonCapability.terminalReap.rawValue)
    }

    @Test func tailPinNamesAResourceByTheTerminalField() throws {
        let resource = ResourceID(rawValue: "term_0123456789abcdef0123456789abcdef")
        #expect(try line(SetTerminalTailPinRequest(.surface(surface), pinned: true)) ==
            envelope("set-terminal-tail-pin", ["surface": .number(7), "pinned": .bool(true)]))
        #expect(try line(SetTerminalTailPinRequest(.terminal(resource), pinned: false)) ==
            envelope("set-terminal-tail-pin", ["terminal": .string(resource.rawValue), "pinned": .bool(false)]))
        #expect(SetTerminalTailPinRequest.requiredCapability == DaemonCapability.terminalTailPin.rawValue)
    }

    @Test func lastAndResumeCommandShareTheKeepTarget() throws {
        let target: SetTerminalKeepRequest.Target = .terminal(terminal)
        #expect(try line(TerminalLastCommandRequest(target)) ==
            envelope("terminal-last-command", ["terminal_id": .string(terminal.rawValue)]))
        #expect(try line(TerminalResumeCommandRequest(.surface(surface), change: .set("make"))) ==
            envelope("terminal-resume-command", ["surface": .number(7), "command": .string("make")]))
        #expect(TerminalLastCommandRequest.requiredCapability == DaemonCapability.terminalLastCommand.rawValue)
        #expect(TerminalResumeCommandRequest.requiredCapability == DaemonCapability.resumeCommand.rawValue)
    }
}
