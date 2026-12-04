import Foundation

extension CloudMoveCLI {
    /// `cmux link project stop --at REMOTE` (Rust `moves::cli::Call::ProjectStop`): ends the folder server this Mac
    /// started for a push to `remote`, so a move that failed before its chat moved leaves none serving the machine.
    /// Whether the stop answered (exit 0); a stop that did not leaves things as before.
    @discardableResult public func projectStop(remote: String) async -> Bool {
        (try? await output(["verb": "project-stop", "remote": remote]))?.status == 0
    }
}
