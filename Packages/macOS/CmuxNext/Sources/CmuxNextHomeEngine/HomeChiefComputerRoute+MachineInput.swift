import Foundation

/// The person's input on a Cloud machine, by the steps of `cmux cloud computer` (cloud_tools.rs
/// DESKTOP_PRELUDE and desktop_step), run through the machine's exec while they hold control. The
/// capture scope stays on desktop afterwards: this runs beside the screen reads, and putting it back
/// could change it under one of them. The prelude and the steps are Rust's (cmux-home-rules
/// `chief_settings.computerMachineInput`).
extension HomeChiefComputerRoute {
    /// The shell for `input`; nil for an input with nothing to do on the machine (a bare pointer move), and
    /// without the rules (nothing runs).
    public static func machineInputCommand(_ input: HomeChiefComputerInput) -> String? {
        nonisolated struct Request: Encodable { let input: HomeChiefComputerInput }
        let command: String?? = try? ChiefHomeRules.rule("chief_settings.computerMachineInput", Request(input: input))
        return command ?? nil
    }
}
