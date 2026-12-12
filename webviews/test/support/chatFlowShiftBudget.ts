// The chat layout-shift budget's flows, budgets and verdict, kept out of
// chat-flow-shift-budget-browser.test.ts so that file is one requireBrowserLane call (check:browser-lanes).
import { MAIN_DOCK } from "../../src/agent-session/acpmux/composerSelectors";

/// The composer's box, judged by where it paints.
export const COMPOSER = `${MAIN_DOCK} .acpmux-composer-box`;

export type FlowName =
  | "send"
  | "thinking"
  | "compaction"
  | "compaction-steer"
  | "background"
  | "typing"
  | "reload"
  | "timestamp"
  | "status"
  | "shrink"
  | "attachment"
  | "since";
export const FLOWS: FlowName[] = [
  "send",
  "thinking",
  "compaction",
  "compaction-steer",
  "background",
  "typing",
  "reload",
  // The rest of the transcript-jump class (Leo, 2026-12-12: "there are many more cases like this, esp
  // with the "new" line break thing and centered timestamps that we nede to catch."): a centered
  // timestamp line arriving with a prompt sent hours after the last answer, tool status rows
  // starting and finishing, the composer shrinking line by line at rest, an attachment chip
  // coming and going, and the New line drawn on a return and dissipating.
  "timestamp",
  "status",
  "shrink",
  "attachment",
  "since",
];
/// Per flow: the worst stray move (px), the composer's move over a step (px) and Chromium's
/// layout-shift score. A budget only comes down: a fix that lowers a flow's number lowers its row.
export const BUDGET: Record<FlowName, { stray: number; composer: number; cls: number }> = {
  send: { stray: 1, composer: 1, cls: 0.01 },
  thinking: { stray: 1, composer: 1, cls: 0.01 },
  compaction: { stray: 1, composer: 1, cls: 0.01 },
  "compaction-steer": { stray: 1, composer: 1, cls: 0.01 },
  background: { stray: 1, composer: 1, cls: 0.01 },
  // Typing while a reply streams (Leo, 2026-11-28: "especially the correctness of the
  // layout shifts"): the draft wraps, takes Shift-Return lines and is cleared, and the composer grows up
  // from a bottom that stays put while the rows above follow as one.
  typing: { stray: 1, composer: 1, cls: 0.01 },
  reload: { stray: 1, composer: 1, cls: 0.01 },
  timestamp: { stray: 1, composer: 1, cls: 0.01 },
  status: { stray: 1, composer: 1, cls: 0.01 },
  shrink: { stray: 1, composer: 1, cls: 0.01 },
  attachment: { stray: 1, composer: 1, cls: 0.01 },
  since: { stray: 1, composer: 1, cls: 0.01 },
};
/// Where base already shifts, the measured worst stands until a fix lowers it (a ratchet, per engine).
/// WebKit, send, reply: the live "Thinking" row strays when the first reply chunk replaces it, on some
/// runs and not others (8.8 px once in 14 runs on base, 0 px in 10 runs of the flow alone); the open
/// fixes for the answer shifting the thinking row lower this back to 1.
/// Compaction-steer, the states Leo named ("a message sent/steered during compaction ... the next worked
/// for + thinking"), measured in CI at 7c2f6e41 on 2026-11-25: WebKit's live "Thinking" row moves 34.8 px
/// when the steer lands during the compaction, and Chromium's follow reverses 5.5 px on the next thinking.
/// On a chat that already holds compactions (the file's order: compaction runs first), the steered turn's
/// end folds its "Working for" and the rows above move 12 px against the follow, in both engines, every run
/// (CI and local, 2026-11-26); the fix for that fold lowers Chromium's row back to 8.
/// WebKit, typing: the same live "Thinking" row strays when the first reply chunk replaces it while keys
/// land (19.6 px in 1 of 4 local runs on 2026-11-29, 0 px in the other 3; Chromium 0 px every run); the
/// fix for the send row lowers this back to 1.
export const KNOWN: Partial<Record<string, Partial<(typeof BUDGET)[FlowName]>>> = {
  "webkit send": { stray: 12 },
  "webkit typing": { stray: 20 },
  "webkit compaction-steer": { stray: 40 },
  "chromium compaction-steer": { stray: 12 },
};
/// The planted jump, px.
export const SEED_PX = 24;

export type StepReport = {
  step: string;
  /** The worst stray move in the step (px), and the first few, labelled. */
  stray: number;
  strays: {
    label: string;
    dy: number;
    dx: number;
    follow: number;
    frame: number;
  }[];
  /** How far the composer's bottom moved from the step's start to its end (px). */
  composer: number;
  /** Chromium's layout-shift entries over the step (no recent input), summed; null in WebKit. */
  cls: number | null;
  /** The boxes Chromium's layout-shift entries named over the step, largest first: what a CLS fix moves. */
  clsBy?: string[];
};

/** Every way `report` breaks `budget`, one line each (empty: inside the budget). */
export function overBudget(report: StepReport[], budget: (typeof BUDGET)[FlowName]): string[] {
  const out: string[] = [];
  for (const entry of report) {
    if (entry.stray > budget.stray)
      out.push(`${entry.step}: stray ${entry.stray}px > ${budget.stray}px (${entry.strays[0]?.label ?? "?"})`);
    if (entry.composer > budget.composer)
      out.push(`${entry.step}: composer moved ${entry.composer}px > ${budget.composer}px`);
    if (entry.cls !== null && entry.cls > budget.cls)
      out.push(`${entry.step}: layout-shift score ${entry.cls} > ${budget.cls}`);
  }
  return out;
}
