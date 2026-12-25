/// Throwaway probe, never merged.
enum ProbeB {
    static let on = CommandLine.arguments.contains { ["CmuxNextControlTest", "CmuxNextControlTes"].contains($0) }
}
