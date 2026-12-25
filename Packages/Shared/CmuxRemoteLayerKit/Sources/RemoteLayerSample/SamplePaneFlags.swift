/// The flags one pane of the sample was opened with. One process serves every pane: the process's own launch
/// arguments belong to the pane it was launched for (its first), so a flag that launch carried (`--opaque-canvas`)
/// must not reach a later pane that cmux opened without it. Every pane has its open's own arguments.
///
/// ```swift
/// let flags = SamplePaneFlags(pane: 2, open: ["--glass"], launched: ["sample", "--opaque-canvas"])
/// flags.has("--glass")         // true
/// flags.has("--opaque-canvas") // false
/// ```
struct SamplePaneFlags {
    private let flags: [String]

    /// - Parameters:
    ///   - pane: the pane's number in this process, from 1.
    ///   - open: the arguments cmux sent with this pane's open.
    ///   - launched: the process's launch arguments.
    init(pane: Int, open: [String], launched: [String]) {
        flags = open + (pane == 1 ? launched : [])
    }

    func has(_ flag: String) -> Bool { flags.contains(flag) }
}
