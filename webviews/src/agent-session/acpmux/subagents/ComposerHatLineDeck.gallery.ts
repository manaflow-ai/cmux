// l10n-allow-file: gallery fixtures (prompts, subagent tasks, commands), not shipped UI.
// The one-line composer hat's marks (hatLine.experiment.ts, HatHeadDeck.tsx,
// hatHeader.css). Lawrence, 2026-11-20: "ui for opening subagents is very confusing". Leo: "we need to
// be able to like thumb through them like a Rolodex or whatever at the top ... you hover over it, and
// then on each one, it's like there's a slight pop and something ... perhaps the text itself maybe
// changes like on the top of the composer hat". Every arm over three and eight running lines, at rest
// and pointed at: the sentence stays (Leo, 2026-11-27: "tdont think we should have this hover anymore
// it's really bad").
import { agentPaneEntry } from "../../../gallery/format";
import { activity, assistant, chat, row, summary, tool, user } from "../../../gallery/fixtures/acpmux";
import { minutesAgo } from "../../../gallery/clock";
import type { PlayContext } from "../../../gallery/play";
import { SUBAGENTS, type Subagent } from "../../../chat/transcript/subagents/subagentFold";
import { hatLineLook, type HatLineArm } from "../../../chat/transcript/subagents/hatLine.experiment";

const running = (task: string, minutes: number, action: string, harness?: string): Subagent => ({
  id: `agent-${task.toLowerCase().replaceAll(/[^a-z]+/g, "-")}`,
  parent: null,
  name: "general-purpose",
  task,
  kind: "general-purpose",
  action,
  state: "running",
  background: true,
  startedAt: minutesAgo(minutes),
  ...(harness ? { harness } : {}),
});

const command = (line: string, description: string, minutes: number) =>
  tool(line, "execute", "completed", {
    inputSummary: JSON.stringify({ command: line, description, run_in_background: true }),
    startedAt: minutesAgo(minutes),
  });

const AGENTS: readonly Subagent[] = [
  running("Audit the composer hat against the composer's grid", 9, "Read subagents.css", "claude"),
  running("Review the fold motion", 7, "Read trayMotion.tsx", "codex"),
  running("Check the docs agree with the tray", 6, "Read running-tray.md"),
  running("Port the history page to the new list virtualizer", 5, "Edit HistoryPage.tsx", "codex"),
  running("Find why the second launch is slower", 4, "Grep launchTiming", "claude"),
  running("Write the release notes", 3, "Read release-notes/next/WRITING.md"),
  running("Benchmark the transcript's streaming path", 2, "Run bench:stream", "codex"),
];

const snapshotOf = (agents: readonly Subagent[], withCommand: boolean) =>
  chat([
    user("Fan the review out and keep the checks running while I look", 12),
    row(SUBAGENTS, 12, { subagents: [...agents] }),
    ...(withCommand ? [activity([command("bun test --watch", "Watch the tests", 8)], 11)] : []),
    assistant("The reviewers keep running in the background.", 1),
    summary(1, { status: "completed", durationMs: 600_000, toolCount: 3 }),
  ]);

const THREE = snapshotOf(AGENTS.slice(0, 3), false);
const EIGHT = snapshotOf(AGENTS, true);
/// Ten subagents, as in Leo's 2026-11-27 screenshot: eight marks and "+2 more" after the sentence.
const TEN = snapshotOf(
  [
    ...AGENTS,
    running("Trace the reconnect after relaunch", 2, "Read reconnect.rs", "claude"),
    running("Measure the sidebar's first paint", 1, "Run bench:sidebar", "codex"),
    running("Check every locale has the new strings", 1, "Grep xcstrings"),
  ],
  false,
);

/// Leo's screenshot (2026-11-27, ask-b6fc7a81c2): fourteen subagents and six background commands, so
/// the deck shows eight marks and "+12 more", with the header open and its panel button showing.
const FOURTEEN: readonly Subagent[] = [
  ...AGENTS,
  ...AGENTS.map((agent, index) => ({
    ...agent,
    id: `${agent.id}-again`,
    task: `${agent.task}, second pass`,
    startedAt: minutesAgo(index + 1),
  })),
];
const TWENTY = chat([
  user("Fan the review out and keep the checks running while I look", 12),
  row(SUBAGENTS, 12, { subagents: [...FOURTEEN] }),
  activity(
    [
      command("bun test --watch", "Watch the tests", 8),
      command("bun run dev", "Run the dev server", 8),
      command("cargo watch -x check", "Check the daemon", 7),
      command("tail -f logs/app.log", "Follow the app log", 6),
      command("bun run gallery", "Run the gallery", 5),
      command("bun run typecheck --watch", "Typecheck", 4),
    ],
    11,
  ),
  assistant("The reviewers keep running in the background.", 1),
  summary(1, { status: "completed", durationMs: 600_000, toolCount: 3 }),
]);

/// cmux#65782's screenshot: only two background commands, which read "2 background commands running"
/// then two bare terminal marks. Each is now a chip: its name, its time, a stop on hover.
/// A turn still runs: the chat knows these commands from its transcript, which counts them only then.
const COMMANDS = chat(
  [
    user("Start the dev server and keep the tests watching", 6),
    activity(
      [
        command("cd webviews && bun run dev --port 5173", "Start the webviews dev server", 5),
        command("cargo test -p acpmux --lib", "", 2),
      ],
      5,
    ),
  ],
  { isWorking: true },
);

/// The same two commands opened beside a subagent that just finished (cmux#65782's second report): the
/// header counts every line it lists, and its words start in the lines' column with no marks after them.
const COMMANDS_DONE = chat(
  [
    user("Start the dev server and keep the tests watching", 6),
    row(SUBAGENTS, 6, {
      subagents: [
        {
          ...running("Find the ghost omnibar over the sidebar", 6, "Read Sidebar.tsx", "claude"),
          state: "completed",
          endedAt: minutesAgo(0),
        },
      ],
    }),
    activity(
      [
        command("cd webviews && bun run dev --port 5173", "Start the webviews dev server", 5),
        command("cargo test -p acpmux --lib", "", 2),
      ],
      5,
    ),
  ],
  { isWorking: true },
);

/// Each variant pins the one line and its arm, so a later default never changes what it shows.
const pins = (arm: HatLineArm) => ({ "subagent-tray-fold-head": "line", "composer-hat-line-deck": arm });

const MARK = (n: number) => `.acpmux-hat-deck__mark:nth-child(${n})`;
const folded = async (ctx: PlayContext) => {
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-running-tray__head"));
};
/// The pointer on the first mark, then run along to the `n`th: the words stay as they were (Leo,
/// 2026-11-27, on the hover that swapped them for that line's name: "tdont think we should have this
/// hover anymore it's really bad").
const pointedAt = (n: number) => async (ctx: PlayContext) => {
  await folded(ctx);
  await ctx.waitFor(() => ctx.document.querySelector(MARK(n)));
  await ctx.hover({ selector: MARK(1) });
  await ctx.hover({ selector: MARK(n) });
};

/// Words win over marks (Leo, 2026-11-27: "compact these and drop them away in favour of text when
/// things shrink"): the sentence is whole while any mark shows, and every mark shown is whole (a mark
/// that no longer fits wraps out of the strip's one clipped row, never cut in half).
const wordsWin = async (ctx: PlayContext) => {
  await folded(ctx);
  const TITLE = ".acpmux-running-tray[data-line] .acpmux-running-tray__title";
  await ctx.waitFor(() => ctx.document.querySelector(TITLE) && ctx.document.querySelector(".acpmux-hat-deck"));
  const title = ctx.find({ selector: TITLE }) as HTMLElement;
  const deck = ctx.find({ selector: ".acpmux-hat-deck" }) as HTMLElement;
  const box = deck.getBoundingClientRect();
  const shown = [...deck.querySelectorAll<HTMLElement>(".acpmux-hat-deck__mark:not([data-blank])")].filter((mark) => {
    const r = mark.getBoundingClientRect();
    return r.top < box.bottom - 1 && r.left < box.right - 1;
  });
  for (const mark of shown) {
    const r = mark.getBoundingClientRect();
    if (r.right > box.right + 0.5) throw new Error("a mark is cut in half at the strip's end");
  }
  if (shown.length > 0 && title.scrollWidth > title.clientWidth + 1)
    throw new Error(`the words truncate while ${shown.length} mark(s) still show`);
};

/// The open hat's right column (cmux#65782: "the header's panel-toggle icon, the rows' chevrons and the
/// composer mic each sit at a different x"): the panel button, every line's chevron and the composer's
/// mic share one centre, and every line's stop square shares the composer's send or stop button's.
/// Throws on a difference over half a pixel; the browser test reads the play's report.
export const rightColumn = async (ctx: PlayContext) => {
  await folded(ctx);
  const doc = ctx.document;
  if (doc.querySelector(".acpmux-running-tray__head")?.getAttribute("aria-expanded") !== "true")
    await ctx.click({ selector: ".acpmux-running-tray__head" });
  await ctx.waitFor(() => doc.querySelectorAll(".acpmux-running-tray li").length >= 3);
  await new Promise((resolve) => setTimeout(resolve, 400));
  const centre = (node: Element | null | undefined) => {
    const box = (node?.querySelector("svg") ?? node)?.getBoundingClientRect();
    return box ? box.left + box.width / 2 : Number.NaN;
  };
  const mic = centre(doc.querySelector(".acpmux-mic"));
  const panel = centre(doc.querySelector(".acpmux-running-tray__open"));
  const chevrons = [...doc.querySelectorAll(".acpmux-running-tray li")].map((line) =>
    centre(line.querySelector(".acpmux-agent-line__chevron, .acpmux-agent-line__chevron-track")),
  );
  const off = (name: string, x: number, at: number) => {
    if (!(Math.abs(x - at) <= 0.5))
      throw new Error(`${name} centre ${x.toFixed(1)} is not the column's ${at.toFixed(1)}`);
  };
  if (Number.isNaN(mic)) throw new Error("no composer mic to line up with");
  off("the panel button", panel, mic);
  chevrons.forEach((x, index) => off(`line ${index + 1}'s chevron`, x, mic));
  const send = centre(doc.querySelector(".acpmux-send"));
  for (const stop of doc.querySelectorAll(".acpmux-running-tray li .acpmux-session-info-stop"))
    off("a line's stop", centre(stop), send);
};

const arms: [HatLineArm, string][] = [
  ["trail", "Sentence, then marks (the pick)"],
  ["lead", "Marks, then sentence"],
  ["cards", "Fanned cards, then sentence"],
  ["words", "Words only (cmux#56287)"],
];

export default agentPaneEntry({
  id: "agent-pane.composer-hat-line-deck",
  title: "Composer hat: marks on the one line",
  area: "Agent pane",
  height: 420,
  widths: { narrow: 360, wide: 900 },
  anchors: [{ selector: ".acpmux-composer" }],
  covers: [
    "agent-session/acpmux/subagents/SubagentTray.tsx",
    "agent-session/acpmux/subagents/HatHeadDeck.tsx",
    "agent-session/acpmux/subagents/hatLine.experiment.ts",
    "agent-session/acpmux/subagents/hatHeader.css",
  ],
  experiment: {
    definition: hatLineLook,
    script: [
      { name: "folded", run: folded },
      { name: "the pointer on the second mark: the sentence stays", run: pointedAt(2) },
    ],
  },
  keywords: ["composer hat", "running tray", "subagents", "rolodex", "thumb", "hide", "background commands"],
  variants: {
    ...Object.fromEntries(
      arms.flatMap(([arm, what]) => [
        [
          `${arm}-three`,
          {
            note: `${what}, three lines (Claude, Codex, the chat's own).`,
            play: folded,
            snapshot: THREE,
            experiments: pins(arm),
          },
        ],
        [
          `${arm}-eight`,
          {
            note: `${what}, eight lines (seven subagents, a command).`,
            play: folded,
            snapshot: EIGHT,
            experiments: pins(arm),
          },
        ],
      ]),
    ),
    "trail-commands": {
      note: "Two background commands, the pick (cmux#65782): each a chip after the sentence with its name and time; hovering one shows its stop, a click opens its live output beside the chat.",
      play: folded,
      snapshot: COMMANDS,
      experiments: pins("trail"),
    },
    "trail-commands-open": {
      note: 'Opened, with a subagent that just finished (cmux#65782): the header reads "2 background commands running, 1 subagent finished", one part per kind of line it lists; its words start where the lines\' marks do, and no marks follow them.',
      play: rightColumn,
      snapshot: COMMANDS_DONE,
      experiments: pins("trail"),
    },
    "trail-ten": {
      note: 'Ten subagents, the pick: the sentence whole, then as many whole marks as fit. In the narrow pane the marks give way before a word does (Leo, 2026-11-27: "drop them away in favour of text when things shrink").',
      play: wordsWin,
      snapshot: TEN,
      experiments: pins("trail"),
    },
    "lead-ten": {
      note: "Ten subagents, marks leading: the marks give way before the sentence does.",
      play: wordsWin,
      snapshot: TEN,
      experiments: pins("lead"),
    },
    "trail-pointer-eight": {
      note: "The pick, the pointer on the fifth mark: the sentence stays (Leo, 2026-11-27: no hover swap); a click opens that subagent.",
      play: pointedAt(5),
      snapshot: EIGHT,
      experiments: pins("trail"),
    },
    "trail-twenty-open": {
      note: "Leo's case (ask-b6fc7a81c2): fourteen subagents and six commands, opened. The words turn ink, never the accent, with no chip; open, the marks leave the header (the lines carry them) and the panel button sits at the row's end.",
      play: async (ctx: PlayContext) => {
        await folded(ctx);
        await ctx.click({ selector: ".acpmux-running-tray__head" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-running-tray__open"));
      },
      snapshot: TWENTY,
      experiments: pins("trail"),
    },
    "lead-pointer-eight": {
      note: "Marks leading, the pointer on the fifth: the sentence stays.",
      play: pointedAt(5),
      snapshot: EIGHT,
      experiments: pins("lead"),
    },
    "cards-pointer-eight": {
      note: "Fanned cards, the pointer on the fifth card: the sentence stays.",
      play: pointedAt(5),
      snapshot: EIGHT,
      experiments: pins("cards"),
    },
  },
});
