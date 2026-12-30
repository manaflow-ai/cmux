// Pure grouping and lead-selection model for the Leading Pair composer crown (SubagentTray.tsx).
// Filters out finished silent turns, separates subagents (and subagent sessions) from background
// commands, picks the longest-running active item as lead so bursts never thrash the header title,
// caps corner icon sub-badges at 9+, and flattens the open list with no divider between groups.
import type { SubagentStatus } from "../summary/subagentStatusListModel";
import { itemStart, type TrayItem } from "./runningTray";
import type { TrayCard } from "./trayAttention";

export type CrownGroups = {
  /** Subagents and started chats, running first. */
  readonly agents: readonly TrayCard[];
  /** Background commands and active turns, running first. */
  readonly commands: readonly TrayCard[];
  /** Currently running (non-finished) subagents and started chats. */
  readonly agentsRunning: number;
  /** Currently running (non-finished) background commands. */
  readonly commandsRunning: number;
  /** Lead subagent for the subagent icon sub-badge (longest-running active, else first). */
  readonly leadAgent: TrayCard | undefined;
  /** Lead command for the command icon sub-badge (longest-running active, else first). */
  readonly leadCommand: TrayCard | undefined;
  /** Lead item whose title and clock appear in the crown bar. */
  readonly lead: TrayCard | undefined;
  /** Flat open list: subagents then commands, no divider between them. */
  readonly flatList: readonly TrayCard[];
  /** Whether any item in the crown is still running. */
  readonly anyRunning: boolean;
  /** True when exactly one visible item exists: renders the direct-click single-item crown. */
  readonly isSingle: boolean;
  /** False when empty or only finished silent turns (e.g. compaction). */
  readonly hasVisibleWork: boolean;
};

/** Caps corner sub-badge counts at 9+ so the 14px pill stays compact. */
export function formatCrownBadge(count: number): string {
  return count > 9 ? "9+" : String(count);
}

export function isCommandGroupItem(item: TrayItem): boolean {
  return item.kind === "command" || item.kind === "turn";
}

/**
 * Splits `cards` (already ordered running-before-finished) into the Leading Pair crown's groups.
 * Finished silent turns (e.g. background compaction) are excluded so they never produce a stray
 * terminal badge or empty hat. `lead` selects the longest-running active subagent (or command) so
 * newly spawned items never thrash the header's title and clock.
 */
export function crownGroups(cards: readonly TrayCard[]): CrownGroups {
  const agents: TrayCard[] = [];
  const commands: TrayCard[] = [];
  let agentsRunning = 0;
  let commandsRunning = 0;
  /** Longest-running active card (earliest start timestamp), falling back to the first card. */
  let leadAgent: TrayCard | undefined;
  let leadAgentStart = Number.POSITIVE_INFINITY;
  let leadCommand: TrayCard | undefined;
  let leadCommandStart = Number.POSITIVE_INFINITY;

  for (let i = 0; i < cards.length; i += 1) {
    const card = cards[i]!;
    const item = card.item;
    const kind = item.kind;
    if (kind === "turn" && card.finished) continue;
    if (kind === "command" || kind === "turn") {
      commands.push(card);
      if (!card.finished) {
        commandsRunning += 1;
        const start = itemStart(item);
        if (leadCommand === undefined) {
          leadCommand = card;
          leadCommandStart = start ?? Number.POSITIVE_INFINITY;
        } else if (start !== undefined && start < leadCommandStart) {
          leadCommand = card;
          leadCommandStart = start;
        }
      }
    } else {
      agents.push(card);
      if (!card.finished) {
        agentsRunning += 1;
        const start = itemStart(item);
        if (leadAgent === undefined) {
          leadAgent = card;
          leadAgentStart = start ?? Number.POSITIVE_INFINITY;
        } else if (start !== undefined && start < leadAgentStart) {
          leadAgent = card;
          leadAgentStart = start;
        }
      }
    }
  }

  if (leadAgent === undefined) leadAgent = agents[0];
  if (leadCommand === undefined) leadCommand = commands[0];
  const lead = agentsRunning > 0 ? leadAgent : commandsRunning > 0 ? leadCommand : (leadAgent ?? leadCommand);
  const visibleCount = agents.length + commands.length;
  const flatList = commands.length === 0 ? agents : agents.length === 0 ? commands : agents.concat(commands);

  return {
    agents,
    commands,
    agentsRunning,
    commandsRunning,
    leadAgent,
    leadCommand,
    lead,
    flatList,
    anyRunning: agentsRunning + commandsRunning > 0,
    isSingle: visibleCount === 1,
    hasVisibleWork: visibleCount > 0,
  };
}

/** What a click on the crown's subagent words or badge does: open the one subagent they name, or show the list. */
export type SubagentWordsClick = { readonly kind: "open"; readonly item: TrayItem } | { readonly kind: "list" };

/**
 * The crown bar's subagent words ("3 subagents working") and its subagent badge are a way to the subagents (Leo,
 * 2026-12-14: "still cant see subagent transcripts"): naming exactly one, a click opens it, its own transcript
 * (App.tsx `showSubagent`); naming several, a click shows the list, whose rows each open their own in one more
 * click. `named` is what the words or badge count (trayHeadKinds.ts `trayHeadLineSplit`, `crownBadgeAgents`).
 */
export function subagentWordsClick(named: readonly TrayItem[]): SubagentWordsClick {
  const only = named.length === 1 ? named[0] : undefined;
  return only && only.kind !== "command" && only.kind !== "turn" ? { kind: "open", item: only } : { kind: "list" };
}

/** What the crown's subagent badge counts: the subagents and started chats still running, else all it lists. */
export function crownBadgeAgents(crown: CrownGroups): readonly TrayItem[] {
  const agents = crown.agents;
  const len = agents.length;
  if (len === 0) return [];
  const out: TrayItem[] = [];
  for (let i = 0; i < len; i += 1) {
    const card = agents[i]!;
    if (!card.finished) out.push(card.item);
  }
  if (out.length === 0) {
    for (let i = 0; i < len; i += 1) out.push(agents[i]!.item);
  }
  return out;
}

/**
 * The summary bar's own state (its glyph and `data-status`), from its items' states. What waits on the person comes
 * first, then anything still running, then a failure. While the chat's own turn runs (`working`), the run is not over
 * even when every item has ended: the bar reads running, never done or stopped (cmux#85070: "1 subagent finished,
 * 5 subagents stopped" with the done check while the main agent still worked). Only once the turn ends does the bar
 * read stopped (every item was stopped) or done.
 */
export function crownHeadStatus(
  statuses: readonly SubagentStatus[],
  anyRunning: boolean,
  working: boolean,
): SubagentStatus {
  let hasFailed = false;
  let allStopped = true;
  for (let i = 0; i < statuses.length; i += 1) {
    const status = statuses[i]!;
    if (status === "waiting") return "waiting";
    if (status === "failed") hasFailed = true;
    if (status !== "stopped") allStopped = false;
  }
  if (anyRunning) return "running";
  if (hasFailed) return "failed";
  if (working) return "running";
  return allStopped ? "stopped" : "done";
}
