/// A key the card itself answers (Esc, ⌘↩), drawn as a keycap in its button: `keys` as shown (none:
/// the button draws no keycap, not even its app shortcut), `aria` in `aria-keyshortcuts` form.
export type CardKey = { keys: string[]; aria: string };

// One keycap per key, as Claude desktop draws "Esc" and "⌘ ↩" (Unified C2, Lucas 2026-11-29: no Y, A
// or N). Always allow draws none; its ⌥⌘2 still answers and is in its aria-keyshortcuts.
export const DENY_KEY: CardKey = { keys: ["Esc"], aria: "Escape" };
export const ALLOW_KEY: CardKey = { keys: ["⌘", "↩"], aria: "Meta+Enter" };
export const ALWAYS_KEY: CardKey = { keys: [], aria: "" };
