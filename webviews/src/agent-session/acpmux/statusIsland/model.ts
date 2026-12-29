// The agent status island's state (StatusIsland.tsx, experiment `agent-status-island`): how many
// agents run, which one needs the person, and whether the pill is compact or expanded. Nothing here
// is a store of its own: the asks are the Needs you items (needsYou/model.ts), which acpmux already
// reports, and the counts are the session list's indicators. An answer leaves the island the moment
// acpmux says it was answered, wherever it was answered.
import type { AcpmuxPermission } from "../model";
import type { NeedsYouItem, WatchedAsk } from "../needsYou/model";
import { activityTime, type AcpmuxSessionEntry } from "../sessionList";

/// A chat whose agent stopped on an error: acpmux's `failed` dot, or `lost` (its machine is gone).
export type IslandFailure = { sessionId: string; name: string; harness?: string; error?: string };

export type IslandTone = "idle" | "running" | "attention" | "error";

export type IslandState = {
  /// Agents whose turn is running now (the `working` dot), archived chats aside.
  running: number;
  /// Every open ask (the Needs you list's length).
  waiting: number;
  /// The ask the expanded card shows: the newest one with one-click answers, else the newest ask.
  attention?: NeedsYouItem;
  /// The attention item's permission request as acpmux reported it, when it is one: the card reads
  /// its command and title the way the permission card does (permissions/prompt.ts), so a command
  /// carried only in the title is still shown whole above Allow.
  permission?: AcpmuxPermission;
  /// The newest failed chat, shown when no ask is open.
  failure?: IslandFailure;
  /// The pill's mark: an ask outranks a failure, a failure outranks running work.
  tone: IslandTone;
  /// What the card would show, as a stable key: `ask:<item id>`, or `failed:<sessionId>:<when>` for
  /// one failure of a chat (its `activityAt`, which a new run moves and a warm or resume does not).
  /// A new key expands the pill by itself; the key the person collapsed stays collapsed while it
  /// lasts (islandToggle forgets it once it clears).
  focus?: string;
};

const ANSWER_RANK: Readonly<Record<NeedsYouItem["answers"][number]["tone"], number>> = {
  allow: 0,
  choice: 1,
  deny: 2,
};

export function islandState({
  sessions,
  items,
  asks = [],
}: {
  sessions: readonly AcpmuxSessionEntry[];
  /// The Needs you items, newest first (needsYouItems).
  items: readonly NeedsYouItem[];
  /// The pending permission requests the items were read from (the snapshot's `asks`).
  asks?: readonly WatchedAsk[];
}): IslandState {
  let running = 0;
  if (items.length > 0) {
    for (let i = 0; i < sessions.length; i += 1) {
      const entry = sessions[i]!;
      if (!entry.archived && !entry.side && entry.indicator === "working") running += 1;
    }
    let attention: NeedsYouItem | undefined;
    for (let i = 0; i < items.length; i += 1) {
      const item = items[i]!;
      if (item.kind !== "held" && item.answers.length > 0) {
        attention = item;
        break;
      }
    }
    const picked = attention ?? items[0]!;
    let permission: AcpmuxPermission | undefined;
    const permissionId = picked.permissionId;
    if (permissionId) {
      for (let i = 0; i < asks.length; i += 1) {
        const ask = asks[i]!;
        if (ask.permission.permissionId === permissionId) {
          permission = ask.permission;
          break;
        }
      }
    }
    const state: IslandState = {
      running,
      waiting: items.length,
      attention: picked,
      tone: "attention",
      focus: `ask:${picked.id}`,
    };
    if (permission) state.permission = permission;
    return state;
  }
  let failure: AcpmuxSessionEntry | undefined;
  let failureAt = -1;
  let failureRawAt: number | undefined;
  for (let i = 0; i < sessions.length; i += 1) {
    const entry = sessions[i]!;
    if (entry.archived || entry.side) continue;
    const indicator = entry.indicator;
    if (indicator === "working") running += 1;
    // Newest failure by when the chat last did something (activityTime): a warm or resume moves
    // `updatedAt` and must not pick another failure or reopen the card.
    else if (indicator === "failed" || indicator === "lost") {
      const rawAt = activityTime(entry);
      const at = rawAt ?? 0;
      if (at >= failureAt) {
        failure = entry;
        failureAt = at;
        failureRawAt = rawAt;
      }
    }
  }
  if (failure) {
    const failureInfo: IslandFailure = {
      sessionId: failure.sessionId,
      name: failure.displayTitle ?? failure.title ?? failure.name ?? failure.sessionId,
    };
    if (failure.harness) failureInfo.harness = failure.harness;
    if (failure.laneError) failureInfo.error = failure.laneError;
    return {
      running,
      waiting: 0,
      failure: failureInfo,
      tone: "error",
      focus: `failed:${failure.sessionId}:${failureRawAt ?? ""}`,
    };
  }
  return { running, waiting: 0, tone: running > 0 ? "running" : "idle" };
}

/// Whether the pill shows its card. `toggled` is the person's last press: `open` on a focus key
/// they expanded, `closed` on one they collapsed. With no press on the current key, a card that has
/// something to show opens by itself; with nothing to show the pill is compact.
export function islandExpanded(state: IslandState, toggled?: { focus: string; open: boolean }): boolean {
  if (!state.focus) return false;
  if (toggled?.focus === state.focus) return toggled.open;
  return true;
}

/// The person's last press, kept only while what it was about is still on show: once the ask is
/// answered or the failure clears (another focus, or none), it is forgotten, so the same chat failing
/// again, even under a key that reads the same, opens its card again.
export function islandToggle(
  toggled: { focus: string; open: boolean } | undefined,
  focus: string | undefined,
): { focus: string; open: boolean } | undefined {
  return toggled && toggled.focus === focus ? toggled : undefined;
}

/// The one-click answers the card draws: an allow and a deny (tones), or a question's choices.
/// The allow comes first, as on the permission card. Held messages (an agent pair's Resume, a
/// guest's prompt to review) are answered on their own card: the island opens it instead.
export function islandAnswers(item: NeedsYouItem): NeedsYouItem["answers"] {
  if (item.kind === "held") return [];
  const answers = item.answers;
  const len = answers.length;
  if (len === 0) return [];
  if (len === 1) return [answers[0]!];
  if (len === 2) {
    const a = answers[0]!;
    const b = answers[1]!;
    return ANSWER_RANK[a.tone] <= ANSWER_RANK[b.tone] ? [a, b] : [b, a];
  }
  let prev = ANSWER_RANK[answers[0]!.tone];
  let sorted = true;
  for (let i = 1; i < len; i += 1) {
    const r = ANSWER_RANK[answers[i]!.tone];
    if (r < prev) {
      sorted = false;
      break;
    }
    prev = r;
  }
  if (sorted) return answers.slice();
  const out: NeedsYouItem["answers"] = [];
  for (let i = 0; i < len; i += 1) if (answers[i]!.tone === "allow") out.push(answers[i]!);
  for (let i = 0; i < len; i += 1) if (answers[i]!.tone === "choice") out.push(answers[i]!);
  for (let i = 0; i < len; i += 1) if (answers[i]!.tone === "deny") out.push(answers[i]!);
  if (out.length !== len) return answers.slice().sort((a, b) => ANSWER_RANK[a.tone] - ANSWER_RANK[b.tone]);
  return out;
}
