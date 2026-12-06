public import AppKit
public import CmuxNextActions

extension ShortcutHintModifierPolicy {
    /// The key a hint chip shows for `action` (with `argument`, a digit for Select Tab 1…9) while `held` is held:
    /// the latest single-key chord in `table` whose modifiers include the held set and that `wins` its keys here.
    /// A plain Command hold falls back to the Control key, so one hold shows every number: the sidebar's ⌘1…9 and
    /// the tab strip's ⌃1…9 (Lawrence 2026-12-04: "holding cmd should show ctrl hints"). A key under the held
    /// set always wins, so the titlebar's Back / Forward keep ⌥⌘, / ⌥⌘. under ⌘.
    public static func hintKey(for action: ActionID, argument: String?, held: NSEvent.ModifierFlags,
                               in table: KeyBindingTable, wins: (KeyBinding) -> Bool) -> Shortcut? {
        for modifiers: NSEvent.ModifierFlags in held == .command ? [held, .control] : [held] {
            for entry in table.entries.reversed() where entry.command == action && entry.keys.count == 1 && entry.argument == argument {
                guard let key = entry.keys.first, key.modifiers.contains(modifiers),
                      !key.modifiers.isDisjoint(with: [.command, .control]), wins(entry) else { continue }
                return key
            }
        }
        return nil
    }
}
