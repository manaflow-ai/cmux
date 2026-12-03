// A person's gesture that moves a chat between machines (a sidebar drop, a shortcut) says why when
// it cannot run, in the window's refusal notice, instead of rows that snap back with no word (Leo
// 2026-12-03, about moving a chat to Cloud and back: "Make sure we have the proper entry routes and
// they're all blazingly fast and reliable"). Every other disabled action's shortcut run stays
// silent (`DisabledActionRunIsSilentTests`); the menus and palette show such rows disabled with the
// reason, so they never run them, and a caller (palette, CLI, MCP) gets the reason as before.
extension ActionRegistry {
    /// The chat moves between machines (Move to Cloud, Bring Back Local, Move to Another Machine, Transfer
    /// Local): the default ``loudRefusals``, the actions a sidebar drop and the move shortcuts run.
    public static let chatMoves: Set<ActionID> = ["cloudMove", "cloudBringBack", "cloudMoveToMachine", "cloudTransferLocal"]

    /// Whether a refused run of `id` (disabled, its feature turned off, refused for its target) says why.
    public func refusesAloud(_ id: ActionID) -> Bool { loudRefusals.contains(canonicalID(for: id)) }

    /// Refuses a run of `id` that cannot run, loudly with `reason` when `id` says why; always false.
    /// `reason` is read only for such an action: a silent refusal costs no lookup.
    func refuseAloud(_ id: ActionID, _ reason: @autoclosure () -> String?) -> Bool {
        if refusesAloud(id), let reason = reason() { refuse(reason) }
        return false
    }
}
