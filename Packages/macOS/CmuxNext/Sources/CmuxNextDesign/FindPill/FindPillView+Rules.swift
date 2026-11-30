import AppKit

/// The find pill's requests to cmux-design-core's `overlay.findForwardsArrow` and
/// `overlay.findStepsEnabled`.
extension FindPillView {
    nonisolated struct ArrowRequest: Encodable {
        let keyCode: UInt16
        let flags: [String]
        let hasMarkedText: Bool
    }

    /// `flags` as the op's names; a device-independent flag without one reads `"other"` (never forwarded).
    static func flagNames(_ flags: NSEvent.ModifierFlags) -> [String] {
        var rest = flags.intersection(.deviceIndependentFlagsMask)
        var names: [String] = []
        for (flag, name) in [(NSEvent.ModifierFlags.shift, "shift"), (.option, "option"), (.command, "command"),
                             (.control, "control"), (.numericPad, "numericPad"), (.function, "function"),
                             (.capsLock, "capsLock")] where rest.contains(flag) {
            names.append(name)
            rest.remove(flag)
        }
        if !rest.isEmpty { names.append("other") }
        return names
    }

    nonisolated struct StepsRequest: Encodable {
        let text: String
        let noMatches: Bool
        let canStep: Bool?
    }
}
