// l10n-allow-file: the Slots card's English copy until the backend serves it localized.
// Settings > Cloud > Slots (cmuxterm-hq RFD 0070 piece 4): the plan's agent slots, the pooled awake-hour ceiling
// as one bar, and the notice at the ceiling. RFD 0070: "What the person sees is agent slots, pooled across the
// plan. Not awake hours ... appear as one pooled fair-use ceiling of 200 awake VM-hours per slot a month", and "At
// the ceiling the person picks once, in settings: move work to my machine (the default ...) or keep going at the
// usage rate ... No agent is deleted and no work is lost at the ceiling."
//
// The backend decides every state: `state` ("near" at the warning, "at_ceiling" once the pool is spent) and the
// at-ceiling choice come from the plan read (cmux-platform's `slots` plan shape, RFD 0070 pieces 1 to 3, not served
// yet). This module computes no threshold; it only words what it was given. SlotsCard.tsx draws the result.
import { day, usd } from "../cloud/spendCap";

/** At the ceiling: Auto moves the busiest agents to the person's machine and pauses the rest (the default), or
 * Cloud keeps going and bills the usage rate. */
export type CeilingChoice = "move_local" | "continue";

/** One agent's share of the pool this month, in standard VM-hours. */
export type SlotAgentUse = { name: string; hours: number };

/** The plan's slots and pool, as the backend would send them beside `cloud.plan.get` (RFD 0070 piece 1). */
export type SlotsStanding = {
  /** Agent slots the plan holds. */
  slots: number;
  /** Slots an agent holds right now. */
  slots_used: number;
  /** The pooled ceiling this month, in standard (2 vCPU / 4 GB) VM-hours: 200 a slot. */
  pool_hours: number;
  /** Awake hours spent from the pool this month. */
  used_hours: number;
  /** The server's read: under, near (the warning) or at the ceiling. */
  state: "under" | "near" | "at_ceiling";
  /** The team's at-ceiling setting; default move_local. */
  ceiling_choice: CeilingChoice;
  /** USD per standard awake hour past the ceiling, with ceiling_choice continue (RFD 0070: 0.148). */
  usage_rate_usd?: number | null;
  /** Billed past the ceiling this month, USD. */
  past_ceiling_usd?: number | null;
  /** When the pool resets (ms). */
  period_end?: number | null;
  /** The pool's biggest spenders this month, largest first; the bar shows them as segments. */
  by_agent?: SlotAgentUse[] | null;
};

/** One segment of the pool bar: an agent's share of the pool, 0..1. */
export type PoolSegment = { name: string; fraction: number; label: string };

export type SlotsNotice = {
  kind: "near" | "moved" | "billing";
  title: string;
  message: string;
  /** The one-click switch to the other at-ceiling choice. */
  action: { label: string; choice: CeilingChoice };
};

export type SlotsModel = {
  /** "3 of 5 slots in use". */
  slotsLabel: string;
  /** One dot per slot, held or free. */
  slotDots: boolean[];
  /** The pool used, 0..1. */
  fraction: number;
  /** "412 of 1,000 hours this month" with the reset day. */
  poolLabel: string;
  segments: PoolSegment[];
  /** What the bar's free part means, in one sentence. */
  poolHelp: string;
  choice: CeilingChoice;
  choiceOptions: { value: CeilingChoice; label: string }[];
  choiceHelp: string;
  notice: SlotsNotice | null;
};

const num = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isFinite(value) ? value : undefined;

/** RFD 0070's usage rate at 2 vCPU / 4 GB, worded when the server omits it. */
export const DEFAULT_USAGE_RATE_USD = 0.148;
/** Segments the bar draws before folding the rest into "Other agents". */
const MAX_SEGMENTS = 3;

function hours(value: number, language: string): string {
  return new Intl.NumberFormat(language, { maximumFractionDigits: 0 }).format(Math.floor(value));
}

function rate(value: number, language: string): string {
  return new Intl.NumberFormat(language, {
    style: "currency",
    currency: "USD",
    minimumFractionDigits: 3,
    maximumFractionDigits: 3,
  }).format(value);
}

export const CHOICE_LABELS: Record<CeilingChoice, string> = {
  move_local: "Move work to my machine",
  continue: "Keep going at the usage rate",
};

/** The card's view of the plan's slots read. */
export function slotsModel(read: SlotsStanding, language: string): SlotsModel {
  const slots = Math.max(0, Math.floor(num(read.slots) ?? 0));
  const held = Math.min(slots, Math.max(0, Math.floor(num(read.slots_used) ?? 0)));
  const pool = Math.max(0, num(read.pool_hours) ?? 0);
  const used = Math.max(0, num(read.used_hours) ?? 0);
  const fraction = pool > 0 ? Math.min(1, used / pool) : 0;
  const periodEnd = num(read.period_end);
  const resets = periodEnd === undefined ? "" : `, resets ${day(periodEnd, language)}`;
  const usageRate = num(read.usage_rate_usd) ?? DEFAULT_USAGE_RATE_USD;
  const rateText = `${rate(usageRate, language)} an awake hour`;

  const agents = (read.by_agent ?? []).filter((agent) => (num(agent.hours) ?? 0) > 0);
  const segments: PoolSegment[] = [];
  if (pool > 0) {
    const shown = agents.slice(0, MAX_SEGMENTS);
    const rest = agents.slice(MAX_SEGMENTS).reduce((sum, agent) => sum + agent.hours, 0);
    const named = shown.reduce((sum, agent) => sum + agent.hours, 0);
    // Hours the server counted but did not attribute fold into the rest, so the segments always sum to the bar.
    const other = rest + Math.max(0, used - named - rest);
    for (const agent of shown)
      segments.push({
        name: agent.name,
        fraction: agent.hours / pool,
        label: `${agent.name}: ${hours(agent.hours, language)} h`,
      });
    if (other >= 1 && shown.length > 0)
      segments.push({
        name: "Other agents",
        fraction: other / pool,
        label: `Other agents: ${hours(other, language)} h`,
      });
    // Never past a full bar.
    let room = 1;
    for (const segment of segments) {
      segment.fraction = Math.min(segment.fraction, room);
      room -= segment.fraction;
    }
  }

  const choice: CeilingChoice = read.ceiling_choice === "continue" ? "continue" : "move_local";
  const model: SlotsModel = {
    slotsLabel: `${held} of ${slots} ${slots === 1 ? "slot" : "slots"} in use`,
    slotDots: Array.from({ length: slots }, (_, index) => index < held),
    fraction,
    poolLabel: `${hours(used, language)} of ${hours(pool, language)} hours this month${resets}`,
    segments,
    poolHelp:
      "Awake hours in Cloud, pooled across your slots. Agents running on your machine and paused agents spend none.",
    choice,
    choiceOptions: (Object.keys(CHOICE_LABELS) as CeilingChoice[]).map((value) => ({
      value,
      label: CHOICE_LABELS[value],
    })),
    choiceHelp:
      choice === "move_local"
        ? "At the ceiling, the busiest agents move to your machine while it is awake and the rest pause until the pool resets. No agent is deleted."
        : `At the ceiling, Cloud keeps going and bills ${rateText}. No agent is deleted.`,
    notice: null,
  };

  const resetsOn = periodEnd === undefined ? "" : ` The pool resets ${day(periodEnd, language)}.`;
  if (read.state === "at_ceiling") {
    if (choice === "move_local") {
      model.notice = {
        kind: "moved",
        title: "Your Cloud pool is used up",
        message: `The busiest agents moved to your machine; the rest are paused with their memory kept. No work is lost.${resetsOn}`,
        action: { label: "Keep going at the usage rate", choice: "continue" },
      };
    } else {
      const billed = num(read.past_ceiling_usd);
      model.notice = {
        kind: "billing",
        title: "Past your Cloud pool, at the usage rate",
        message: `Cloud agents keep running at ${rateText}${billed === undefined ? "" : `: ${usd(billed, language)} so far this month`}.${resetsOn}`,
        action: { label: "Move work to my machine", choice: "move_local" },
      };
    }
  } else if (read.state === "near") {
    model.notice = {
      kind: "near",
      title: `${Math.floor(fraction * 100)}% of this month's Cloud pool used`,
      message:
        choice === "move_local"
          ? `At the ceiling, the busiest agents move to your machine and the rest pause. No work is lost.${resetsOn}`
          : `At the ceiling, Cloud keeps going at ${rateText}.${resetsOn}`,
      action:
        choice === "move_local"
          ? { label: "Keep going at the usage rate", choice: "continue" }
          : { label: "Move work to my machine", choice: "move_local" },
    };
  }
  return model;
}
