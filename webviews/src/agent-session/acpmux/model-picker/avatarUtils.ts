// Non-component helpers for the 3-column model picker's avatar and column scroll fades.
// Kept in a `.ts` module so React Fast Refresh (check:refresh-exports) sees only components in Avatar.tsx.
import type { ChatAccount } from "../chatAccounts";

/// What the avatar draws: an account's initial on its own fill, a key for an API key, or a person for
/// the harness's own login.
export type Face = { id: string; name: string; glyph?: "key" | "person" };

export function faceOf(account: ChatAccount | undefined, fallback: string): Face {
  if (!account) return { id: fallback, name: fallback, glyph: "person" };
  return { id: account.id, name: account.name, ...(account.kind === "direct-api-key" ? { glyph: "key" } : {}) };
}

/// Marks a scrolling column with `data-fade-top`/`data-fade-bottom` for edges with more rows past them,
/// so CSS fades that edge.
export function markFades(list: HTMLElement) {
  const more = list.scrollHeight - list.clientHeight > 1;
  list.toggleAttribute("data-fade-top", more && list.scrollTop > 1);
  list.toggleAttribute("data-fade-bottom", more && list.scrollTop + list.clientHeight < list.scrollHeight - 1);
}
