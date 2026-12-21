import Foundation

/// An executable cmux observed running a `rovodev` session.
///
/// Rovo Dev CLI is the `rovodev` subcommand of `acli`, so it runs as
/// `acli rovodev run`. Rovo CLI, which replaces it, is a standalone `rovo`
/// executable that runs as `rovo run` and has no `rovodev` command.
struct RovoDevExecutableName: Sendable {
    /// Rovo CLI's executable name.
    static let rovoCLI = "rovo"

    /// The executable path or name as observed.
    let value: String

    init(_ value: String) {
        self.value = value
    }

    /// Whether this is Rovo CLI's `rovo` executable.
    var isRovoCLI: Bool {
        URL(fileURLWithPath: value).lastPathComponent.lowercased() == Self.rovoCLI
    }

    /// The arguments after the executable that start an interactive session.
    var runArguments: [String] {
        isRovoCLI ? ["run"] : ["rovodev", "run"]
    }
}
