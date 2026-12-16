public import Foundation

private enum ForegroundProgramTyping {
    static func type(on connection: DaemonConnection, surface: SurfaceID, text: String) async throws {
        let process = try await connection.request(TerminalProcessInfoRequest(surface: surface), timeout: .seconds(1))
        guard process.runningProgram != nil, let program = process.foregroundExecutable else {
            throw DaemonError.command(cmd: SendInputRequest.command, message: "only a shell runs in the foreground", code: "foreground.shell")
        }
        try await connection.send(surface, text: text, paste: true, expectForeground: program)
        try await connection.send(surface, text: "\r", expectForeground: program)
    }
}

extension DaemonConnection {
    public func typeToForegroundProgram(_ surface: SurfaceID, text: String) async throws { try await ForegroundProgramTyping.type(on: self, surface: surface, text: text) }
}
