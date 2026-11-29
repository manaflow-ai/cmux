import type { SenderIconBadge } from "./senderIconLook";

/// The type label is already established by a list heading or a harness mark. Keep it out of
/// every row so the mark carries the identity instead of repeating "Subagent".
export function isRepeatedAgentKind(kind: string | undefined): boolean {
  return !!kind && /^(?:sub[ -]?agent|sub[ -]?session|agent)$/iu.test(kind.trim());
}

/// A subagent's own mark when no harness is known: never the chat bubble (`agent.session`) its
/// parent chat and every session list draw (Leo, 2026-10-28: "Shouldn't the subagent icon be
/// different?").
export const SUBAGENT_FALLBACK = "task.ai";

/// The harness mark a subagent's row draws: its own harness, else its chat's (Leo, 2026-11-05: "we
/// ought to just have it be the model family's icon"). With a session badge (senderIconLook.ts) the
/// badge in the session's tone tells same-family rows apart; with none, the row's label does. Until
/// 2026-11-29 Badge None drew a chat's own subagents as toned sparkles (2026-11-04: "these all being
/// claude"), which is the look Leo asked to drop.
export function foreignHarness(
  harness: string | undefined,
  chatHarness: string | undefined,
  /// The look's badge (`useSenderIconLook().badge`), read by the caller's render so a change of the
  /// setting draws the row again.
  badge: SenderIconBadge,
): string | undefined {
  // A harness's own subagent (Claude's Task, Codex's spawn) names no harness: it runs on its chat's,
  // so it wears the chat's mark, never the sparkle alone (Leo, 2026-11-22: "when did we decide to
  // omit the claude/codex or whatever icons and only do the diamonds?").
  const own = harness ?? chatHarness;
  // With no badge too (the default since 2026-11-29) the row draws its family's plain mark, never a
  // toned sparkle: the labels name each session (Leo, 2026-11-29: "i wonder why these dont simply
  // have the claude icon ... we can probably remove teh colouring/subscripted symbol on teh claude
  // icons/chatgpt icons cuz it's just... probably enough at this point that we have the labels?").
  void badge;
  return own;
}
