// l10n-allow-file: gallery fixtures (sample prompts, hook output, commands), not shipped UI.
// Hook runs in the Verbose transcript (HookRunNote.tsx, hookRun.ts; acpmux claude_stdio
// hook_runs.rs). Leo, 2026-12-03: "why dont we have verbose mode for claude code/the transcript".
// Claude Code's ctrl+o shows each hook's output; the chat's Verbose level now does too, one folded
// line per run that said something, under the turn's other rows. Normal and Thinking never draw them.
import { agentPaneEntry } from "../../../gallery/format";
import type { PlayContext } from "../../../gallery/play";
import { activity, assistant, chat, row, summary, tool, user } from "../../../gallery/fixtures/acpmux";
import { HOOK_RUN, type HookRun } from "./hookRun";

const hook = (run: HookRun, minutes: number, id: string) => row(HOOK_RUN, minutes, { id, hookRun: run });

const REMINDER =
  "RFD 0002 decides permissions are an earned ladder within the person's ceiling; the default stays full access behind a flag (docs/rfd/0002-earned-access-ladder.md, Decision; implement it, don't re-derive).";

const turn = (hooks: ReturnType<typeof hook>[]) =>
  chat([
    user("Why does the retry test fail on CI?", 8, { id: "hook-run-user" }),
    hook(
      { event: "UserPromptSubmit", context: { text: "Branch lane/retry-fix, 2 files changed, CI red on macos-15." } },
      8,
      "hook-run-prompt",
    ),
    activity(
      [
        tool("bun test src/net/retry.test.ts", "execute", "failed", {
          command: "bun test src/net/retry.test.ts",
          exitCode: 1,
          output: "expect(calls).toBe(2)\nReceived: 1\n\n1 fail, 11 pass",
        }),
      ],
      7,
    ),
    ...hooks,
    assistant(
      "The test waits on real timers, so on a busy runner the second retry lands after the assertion. I switched it to fake timers; it passes 50 runs in a row.",
      5,
    ),
    summary(5, { status: "completed", durationMs: 96_000, toolCount: 1 }),
  ]);

const context = hook(
  { event: "PreToolUse", matcher: "Bash", exitCode: 0, context: { text: REMINDER } },
  7,
  "hook-run-context",
);
const failed = hook(
  {
    event: "Stop",
    exitCode: 2,
    failed: true,
    stderr: {
      text: "lint: 3 errors\n  src/net/retry.ts:41  no-floating-promises\n  src/net/retry.ts:58  no-explicit-any\n  src/net/retry.test.ts:12  no-focused-tests",
    },
  },
  6,
  "hook-run-failed",
);
const denied = hook(
  {
    event: "PreToolUse",
    matcher: "Bash",
    exitCode: 0,
    decision: "deny",
    reason: { text: "rm by name or glob is off: use mine-trash PATH (undoable)." },
  },
  7,
  "hook-run-denied",
);
const plain = hook(
  {
    event: "PostToolUse",
    matcher: "Edit",
    exitCode: 0,
    output: { text: "prettier: formatted 1 file (src/net/retry.test.ts)" },
  },
  6,
  "hook-run-plain",
);
const long = hook(
  {
    event: "SessionStart",
    exitCode: 0,
    context: {
      text: Array.from({ length: 40 }, (_, i) => `- rule ${i + 1}: keep the transcript readable at every width`).join(
        "\n",
      ),
      fullBytes: 18_432,
    },
  },
  8,
  "hook-run-long",
);

const all = turn([context, denied, plain, failed]);
const open = (id: string) => async (ctx: PlayContext) => {
  const selector = `[data-row-id="${id}"] .cv-hook-run__line`;
  await ctx.waitFor(() => ctx.document.querySelector(selector));
  await ctx.click({ selector });
  await ctx.waitFor(() => ctx.document.querySelector(".cv-hook-run__body .cv-hook-run__text"));
};
const VERBOSE = { "agentPane.display.detail": "verbose" };

export default agentPaneEntry({
  id: "agent-pane.hook-run",
  title: "Verbose transcript: hook runs",
  area: "Agent pane",
  height: 560,
  covers: ["agent-session/acpmux/conversation/HookRunNote.tsx", "agent-session/acpmux/conversation/hookRun.ts"],
  variants: {
    "verbose-folded": {
      note: "Verbose: each hook run that said something is one folded line in its turn: added context, a deny with its reason, plain output, a failed Stop hook.",
      snapshot: all,
      display: VERBOSE,
    },
    "verbose-context-open": {
      note: "Verbose, the PreToolUse hook opened: the text it added to the model's context, as Claude Code's ctrl+o shows it.",
      snapshot: turn([context]),
      display: VERBOSE,
      play: open("hook-run-context"),
    },
    "verbose-failed-open": {
      note: "Verbose, a Stop hook that exited 2, opened to its stderr.",
      snapshot: turn([failed]),
      display: VERBOSE,
      play: open("hook-run-failed"),
    },
    "verbose-long-cut": {
      note: "Verbose, a SessionStart hook's 18 kB of context, opened: acpmux keeps the first 4 KB and says how long it was.",
      snapshot: turn([long]),
      display: VERBOSE,
      play: open("hook-run-long"),
    },
    "normal-hidden": {
      note: "Normal (the default): the same turn draws no hook runs.",
      snapshot: all,
      display: { "agentPane.display.detail": "normal" },
    },
  },
});
