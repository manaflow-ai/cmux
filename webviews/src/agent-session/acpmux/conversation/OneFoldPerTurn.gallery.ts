// l10n-allow-file: gallery fixtures (sample prompts, commands and replies), not shipped UI.
// A finished turn the person steered mid-turn folds in order by default, with one Worked for per stretch
// (Leo, 2026-11-11: "it sort of, like, steals commands that came in ... and it just shunts them to the
// top"). The `nested-open` comparison arm keeps the earlier one-fold layout Leo described on 2026-11-07
// ("this could have been, like, tucked inside the worked for" and "when you open the worked for ... it's
// as if you just expanded the whole worked for entirely"). The other arms stay available in the picker.
// Test: test/one-fold-per-turn.test.tsx.
import { agentPaneEntry, type AgentPaneVariant } from "../../../gallery/format";
import { activity, assistant, chat, summary, tool, user } from "../../../gallery/fixtures/acpmux";
import type { Play } from "../../../gallery/play";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { turnFoldSteered } from "./turnFoldSteered.experiment";

const run = (description: string, command: string, background = false): AcpmuxActivity =>
  tool(command, "execute", "completed", {
    description,
    command,
    output: "ok\n",
    exitCode: 0,
    ...(background && { background: { state: "completed" as const, exitCode: 0 } }),
  });

/// Leo's turn: two background builds and six commands, a reply, his steer, two more commands, the
/// answer.
function steeredTurn(): AcpmuxRow[] {
  return [
    user("Land the fold fix once both builds pass", 30),
    activity(
      [
        run("Started the web build", "cmux-ci build web --ref HEAD", true),
        run(
          "Started the fold tests",
          "cmux-ci test -- bun test test/turn-fold-keeps-replies.test.ts",
          true,
        ),
        run("Read the fold code", "rg -n 'aroundReplies' webviews/src"),
        run("Listed the fold tests", "rg -l 'WORKED' webviews/test"),
        run("Checked the branch", "git status --short"),
        run("Read the diff", "git diff --stat origin/feat-cmux-next"),
      ],
      29,
    ),
    assistant("Both builds are running. I'm reading how the fold splits a turn while they go.", 26),
    user("Also check the nightly before you land", 25.5, { steer: "landed" }),
    activity(
      [
        run("Listed the nightly runs", "gh run list --workflow nightly-next.yml --limit 3"),
        run("Read the latest nightly", "gh run view --log-failed"),
      ],
      25,
    ),
    assistant(
      "The nightly is green and both builds passed. The fold fix is up for review:\n\n" +
        "- The shipped in-order layout keeps one Worked for per stretch.\n- The nested-open comparison keeps one fold and opens its run lines.",
      24.8,
    ),
    summary(24.75, { status: "completed", durationMs: 315_000, toolCount: 8 }),
  ];
}

const snapshot = (rows: AcpmuxRow[], family = "claude") => {
  const base = chat(rows, { title: "One fold per turn", harness: family });
  return { ...base, summary: { ...base.summary!, family } };
};

/// Opens the turn's "Worked for" line.
const openWorked: Play = async (ctx) => {
  const worked = () => ctx.document.querySelector<HTMLElement>(".cv-worked");
  if (worked()?.getAttribute("aria-expanded") === "false") {
    await ctx.click({ selector: ".cv-worked" });
    await ctx.waitFor(() => worked()?.getAttribute("aria-expanded") === "true", { capMs: 10_000 });
  }
};

const variant = (note: string, family?: string, play?: Play): AgentPaneVariant => ({
  note,
  snapshot: snapshot(steeredTurn(), family),
  ...(play && { play }),
});

export default agentPaneEntry({
  id: "agent-pane.one-fold-per-turn",
  title: "One fold per steered turn",
  area: "Agent pane",
  height: 760,
  widths: { narrow: 520, normal: 760, wide: 900 },
  covers: [
    "agent-session/acpmux/conversation/TurnRows.tsx#WorkedFor",
    "agent-session/acpmux/conversation/TurnRows.tsx#ToolRows",
    "agent-session/acpmux/conversation/ToolRun.tsx",
  ],
  // Each arm closed, then opened.
  experiment: {
    definition: turnFoldSteered,
    script: [{ name: "Open the turn's Worked for", run: openWorked }],
  },
  variants: {
    closed: variant(
      "Leo's steered turn, closed: in order, one Worked for per stretch with replies and steers in place.",
    ),
    open: variant(
      "Opened: the selected Worked for reveals its own stretch; nested-open opens every run line.",
      "claude",
      openWorked,
    ),
    codex: variant(
      "The same turn in a Codex chat: each in-order stretch keeps its place in the transcript.",
      "codex",
    ),
  },
});
