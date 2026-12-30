import { type Translate } from "../i18n";
import type { StartedSession } from "../started/startedSessions";
import type { Subagent } from "../subagents/subagentFold";
import { subagentStatus } from "../summary/subagentStatusListModel";
import { sessionStatus } from "./childSessionRowsModel";
import { countText, live, type CountPart } from "../summary/countParts";

/// Running lines shown before "Show more", as Claude Code desktop's panel caps its list.
export const SUBAGENTS_SHOWN = 5;
export const NO_SESSIONS: readonly StartedSession[] = [];

/// "1 waiting · 1 failed · 3 running · 1 queued · 40 done" (the native text) for the section's head, the started chats counted with the
/// subagents, or nothing for neither.
/// With the clock (`now`), a subagent quiet past IDLE_AFTER_MS counts as idle, as its line reads:
/// the head and the lines read one status each (Leo, 2026-11-02: "but what's going on with these?").
/// The page draws the running ones as their mark and number (`subagentCountParts`, LiveCount.tsx);
/// this text, with their word, is the App's native Session Info's meta, which draws only text.
export function subagentCounts(
  t: Translate,
  agents: readonly Subagent[],
  waiting: ReadonlySet<string>,
  sessions: readonly StartedSession[] = NO_SESSIONS,
  now?: number,
): string {
  return countText(subagentCountParts(t, agents, waiting, sessions, now));
}

/// The head's counts as parts: the running ones as their mark and number, no word (LiveCount.tsx).
export function subagentCountParts(
  t: Translate,
  agents: readonly Subagent[],
  waiting: ReadonlySet<string>,
  sessions: readonly StartedSession[] = NO_SESSIONS,
  now?: number,
): CountPart[] {
  // A chat acpmux holds for a free slot (`waitsForSlot`) is queued, as the running limit's line
  // says, never done or idle by its state.
  let waitingCount = 0;
  let failedCount = 0;
  let runningCount = 0;
  let queuedCount = 0;
  let idleCount = 0;
  let stoppedCount = 0;
  let doneCount = 0;
  for (let i = 0; i < agents.length; i += 1) {
    switch (subagentStatus(agents[i]!, waiting, now)) {
      case "waiting":
        waitingCount += 1;
        break;
      case "failed":
        failedCount += 1;
        break;
      case "running":
        runningCount += 1;
        break;
      case "idle":
        idleCount += 1;
        break;
      case "stopped":
        stoppedCount += 1;
        break;
      case "done":
        doneCount += 1;
        break;
    }
  }
  for (let i = 0; i < sessions.length; i += 1) {
    const child = sessions[i]!;
    if (child.waitsForSlot) {
      queuedCount += 1;
      continue;
    }
    switch (sessionStatus(child)) {
      case "waiting":
        waitingCount += 1;
        break;
      case "failed":
        failedCount += 1;
        break;
      case "running":
        runningCount += 1;
        break;
      case "idle":
        idleCount += 1;
        break;
      case "stopped":
        stoppedCount += 1;
        break;
      case "done":
        doneCount += 1;
        break;
    }
  }
  const counts: SubagentCountTally = {
    waiting: waitingCount,
    failed: failedCount,
    running: runningCount,
    queued: queuedCount,
    idle: idleCount,
    stopped: stoppedCount,
    done: doneCount,
  };
  return orderedCountParts(
    counts,
    t,
    queuedCount > 0 ? { words: { queued: (n) => t("sessionInfo.subagents.limit.queued", { n }) } } : undefined,
  );
}

/// The order every subagent count line reads in: what needs the person first (waiting, then
/// failed), then what is still going, then what ended. A narrow head cuts from the end, so the
/// failure is never the part an ellipsis hides ("1 waiting · 4 running · 1 faile…" at 420 px,
/// cmuxterm-hq#19495).
export const SUBAGENT_COUNT_ORDER = ["waiting", "failed", "running", "queued", "idle", "stopped", "done"] as const;
export type SubagentCountKind = (typeof SUBAGENT_COUNT_ORDER)[number];
export type SubagentCountTally = Partial<Record<SubagentCountKind, number>>;

const COUNT_WORD: Record<SubagentCountKind, (t: Translate, n: number) => string> = {
  waiting: (t, n) => t("summary.subagents.waiting", { n }),
  failed: (t, n) => t("summary.subagents.failed", { n }),
  running: (t, n) => t("summary.subagents.running", { n }),
  queued: (t, n) => t("workflow.queued", { n }),
  idle: (t, n) => t("summary.subagents.idle", { n }),
  stopped: (t, n) => t("summary.subagents.stopped", { n }),
  done: (t, n) => t("summary.subagents.done", { n }),
};

type CountOptions = {
  /// A kind in a surface's own wording (a started chat's "queued" for a slot, a card's "Working").
  words?: Partial<Record<SubagentCountKind, (n: number) => string | false | undefined>>;
  /// A surface's own parts right after a kind's ("2 commands" after the running ones), present or not.
  after?: Partial<Record<SubagentCountKind, readonly (string | false | undefined)[]>>;
};

/// Each count that is not zero, in SUBAGENT_COUNT_ORDER. The running ones are their mark and number
/// with no word (LiveCount.tsx), unless the surface words them: "1 waiting", "1 failed", (mark) 4.
export function orderedCountParts(counts: SubagentCountTally, t: Translate, options?: CountOptions): CountPart[] {
  const words = options?.words;
  const after = options?.after;
  const out: CountPart[] = [];
  for (let i = 0; i < SUBAGENT_COUNT_ORDER.length; i += 1) {
    const kind = SUBAGENT_COUNT_ORDER[i]!;
    const n = counts[kind] ?? 0;
    if (n > 0) {
      const word = words?.[kind];
      if (word) {
        const rendered = word(n);
        if (rendered !== false && rendered !== undefined) out.push(rendered);
      } else if (kind === "running") {
        const livePart = live(n, COUNT_WORD.running(t, n));
        if (livePart !== false) out.push(livePart);
      } else {
        out.push(COUNT_WORD[kind](t, n));
      }
    }
    const extra = after?.[kind];
    if (extra) {
      for (let j = 0; j < extra.length; j += 1) {
        const item = extra[j];
        if (item !== false && item !== undefined) out.push(item);
      }
    }
  }
  return out;
}

/// The same parts as words, for a surface that draws only text (the native Session Info, a row's
/// status line): the running ones keep their word there ("4 running").
export function orderedCountWords(counts: SubagentCountTally, t: Translate, options?: CountOptions): string[] {
  const words = options?.words;
  const after = options?.after;
  const out: string[] = [];
  for (let i = 0; i < SUBAGENT_COUNT_ORDER.length; i += 1) {
    const kind = SUBAGENT_COUNT_ORDER[i]!;
    const n = counts[kind] ?? 0;
    if (n > 0) {
      const word = words?.[kind];
      if (word) {
        const rendered = word(n);
        if (rendered !== false && rendered !== undefined) out.push(rendered);
      } else {
        out.push(COUNT_WORD[kind](t, n));
      }
    }
    const extra = after?.[kind];
    if (extra) {
      for (let j = 0; j < extra.length; j += 1) {
        const item = extra[j];
        if (item !== false && item !== undefined) out.push(item);
      }
    }
  }
  return out;
}
