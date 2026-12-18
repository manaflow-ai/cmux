// l10n-allow-file: gallery fixtures (sample prompts, commands and replies), not shipped UI.
// The golden set of a turn's states: one chat per state a turn can end (or sit) in, each drawn the same
// way, so the per-PR gallery diff (scripts/gallery-matrix/compare.ts, cmux/visual-baseline) catches any
// change to how one of them renders. Leo, 2026-11-29: "your response here had no worked for just bare
// chevron": a finished turn whose time and call count were unknown (history paged in mid-turn) drew its
// fold as a chevron with an empty label; `bare-chevron` below is that turn, and must read "Worked".
// The states: streaming (a reply arriving), folded (a finished turn under its closed Worked for),
// failed (the error card), steered (a message the person sent mid-turn, answered below it), empty (a
// turn that ended with no work and no reply), stopped, and the bare-chevron turn.
import { agentPaneEntry, type AgentPaneVariant } from "../../../gallery/format";
import { activity, assistant, chat, summary, thought, tool, user } from "../../../gallery/fixtures/acpmux";
import type { Play } from "../../../gallery/play";
import type { AcpmuxActivity, AcpmuxRow } from "../model";

const run = (description: string, command: string, output = "ok\n"): AcpmuxActivity =>
  tool(command, "execute", "completed", { description, command, output, exitCode: 0 });

const ASK = "Why does the nightly sync fail on the billing API?";
const WORK = activity(
  [
    thought("The sync's log should name the status code."),
    run("Read the sync log", "tail -n 40 logs/sync.log", "GET /invoices 429 Too Many Requests\n"),
    run("Searched for the fetch helper", "rg -n 'export async function fetchJSON' src"),
  ],
  5.8,
);
const REPLY =
  "The billing API answers `429 Too Many Requests` once the sync passes 50 requests a second, and `fetchJSON` throws on the first one. Retrying GETs with backoff fixes it.";
const earlier: AcpmuxRow[] = [
  user("Run the sync once by hand", 30),
  assistant("It finished in 41s with no errors.", 29),
  summary(28.9, { status: "completed", durationMs: 41_000, toolCount: 1 }),
];

const states: Record<string, { note: string; rows: AcpmuxRow[]; working?: boolean }> = {
  streaming: {
    note: "A reply arriving: the live line over the turn's work, the reply's text still streaming.",
    rows: [...earlier, user(ASK, 6), WORK, assistant(REPLY.slice(0, 96), 5.5, { streaming: true })],
    working: true,
  },
  folded: {
    note: "A finished turn: its work under a closed Worked for 23s, the reply, the footer.",
    rows: [
      ...earlier,
      user(ASK, 6),
      WORK,
      assistant(REPLY, 5.5),
      summary(5.4, { status: "completed", durationMs: 23_000, toolCount: 2 }),
    ],
  },
  failed: {
    note: "A failed turn: its work, then the error card with Retry.",
    rows: [
      ...earlier,
      user(ASK, 6),
      WORK,
      summary(5.4, {
        status: "failed",
        durationMs: 12_000,
        toolCount: 2,
        error: "API Error: 529 Overloaded \u00b7 The model is at capacity. Try again in a minute.",
      }),
    ],
  },
  steered: {
    note: "A steered turn: the person's message sent mid-turn, read by the agent, answered below it.",
    rows: [
      ...earlier,
      user(ASK, 6),
      WORK,
      assistant("The log shows 429s from the billing API.", 5.6),
      user("only look at GETs", 5.5, { steer: "landed" }),
      assistant(REPLY, 5.2),
      summary(5.1, { status: "completed", durationMs: 54_000, toolCount: 2 }),
    ],
  },
  empty: {
    note: "An empty turn: no work and no reply, ended at once.",
    rows: [...earlier, user("ok", 3), summary(2.99, { status: "completed", durationMs: 400, toolCount: 0 })],
  },
  stopped: {
    note: "A stopped turn: its work and partial reply, ended by Stop.",
    rows: [
      ...earlier,
      user(ASK, 6),
      WORK,
      assistant(REPLY.slice(0, 96), 5.5),
      summary(5.4, { status: "cancelled", durationMs: 19_000 }),
    ],
  },
  "bare-chevron": {
    note: "Leo's 2026-11-29 turn: history paged in mid-turn, so the fold knows no time and no call count. It reads Worked, never a bare chevron.",
    rows: [...earlier, user(ASK, 6), WORK, assistant(REPLY, 5.5), summary(5.4, { status: "completed" })],
  },
};

/// Fails the capture when any closed Worked fold draws no words beside its chevron.
const labelled: Play = async (ctx) => {
  await ctx.waitFor(() => ctx.document.querySelector(".cv-worked"), { capMs: 10_000 });
  for (const line of ctx.document.querySelectorAll<HTMLElement>(".cv-worked")) {
    const label = line.querySelector(".cv-worked__label")?.textContent?.trim() ?? line.textContent?.trim();
    if (!label) throw new Error("A Worked fold drew a bare chevron with no label");
  }
};

const variant = (name: string, family: string): AgentPaneVariant => {
  const state = states[name]!;
  const base = chat(state.rows, { title: "Turn states", harness: family, isWorking: state.working ?? false });
  return {
    note: family === "codex" ? state.note : `${state.note} (Claude chat)`,
    snapshot: { ...base, summary: { ...base.summary!, family } },
    ...(name !== "streaming" && name !== "empty" && { play: labelled }),
  };
};

const variants: Record<string, AgentPaneVariant> = {};
for (const name of Object.keys(states)) {
  variants[name] = variant(name, "codex");
  variants[`${name}-claude`] = variant(name, "claude");
}

export default agentPaneEntry({
  id: "agent-pane.turn-states",
  title: "Every turn state (golden)",
  area: "Agent pane",
  height: 560,
  widths: { narrow: 520, normal: 760, wide: 900 },
  covers: [
    "agent-session/acpmux/conversation/TurnRows.tsx#WorkedFor",
    "agent-session/acpmux/conversation/TurnRows.tsx#TurnFooter",
  ],
  variants,
});
