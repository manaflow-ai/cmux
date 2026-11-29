// l10n-allow-file: gallery fixtures (sample prompts, commands and replies), not shipped UI.
// How a turn folds when some of its commands failed (Leo, 2026-11-29: "the folding states when there
// are errored/failed commands is weird"). Claude Code marks a failed Bash call `failed` and writes
// "Exit code 1" into its output; the shapes here are the ones a real turn makes: failures inside a
// run of commands, a lone failed command between two replies, and a run that mixes reads and edits.
// Test: failedCommandFolds.test.tsx.
import { agentPaneEntry, type AgentPaneVariant } from "../../../gallery/format";
import { activity, assistant, chat, summary, tool, user } from "../../../gallery/fixtures/acpmux";
import type { AcpmuxActivity, AcpmuxRow } from "../model";

/// A Bash call as Claude Code reports it: a failure is `failed`, its exit code only in the output.
const bash = (
  command: string,
  failed = false,
  output = failed ? "Exit code 1\nerror: not found" : "ok",
): AcpmuxActivity => tool(command, "execute", failed ? "failed" : "completed", { command, output });
const read = (path: string): AcpmuxActivity => tool(`Read ${path}`, "read", "completed", { locations: [{ path }] });
const edit = (path: string): AcpmuxActivity => tool(`Edit ${path}`, "edit", "completed", { locations: [{ path }] });

/// Commands, two of them failed, then a reply; then one failed command alone, then the last reply.
function failedTurn(): AcpmuxRow[] {
  return [
    user("Why does the nightly upload fail?", 12),
    activity(
      [
        bash("gh run list --workflow nightly.yml --limit 3"),
        bash("gh run view 4242 --log-failed | tail -40", true, "Exit code 1\nrun 4242 has no failed jobs"),
        bash("gh run view 4241 --log-failed | tail -40"),
        bash("rg -n 'upload-artifact' .github/workflows", true, "Exit code 2\nrg: .github/workflows: No such file"),
        bash("ls .github"),
      ],
      11.6,
    ),
    assistant("The upload step points at a folder the build moved. Checking the path once more.", 11.2),
    activity([bash("test -d dist/nightly", true, "Exit code 1")], 11.1),
    activity([read("scripts/nightly.sh"), edit("scripts/nightly.sh"), bash("bash -n scripts/nightly.sh")], 11),
    assistant("The upload now reads `build/nightly`, where the build writes it.", 10.6),
    summary(10.5, { status: "completed", durationMs: 74_000, toolCount: 9 }),
  ];
}

/// The same work with nothing failed: what the folds look like without failures, to compare.
function passedTurn(): AcpmuxRow[] {
  return [
    user("Why does the nightly upload fail?", 12),
    activity(
      [
        bash("gh run list --workflow nightly.yml --limit 3"),
        bash("gh run view 4242 --log-failed | tail -40"),
        bash("gh run view 4241 --log-failed | tail -40"),
        bash("rg -n 'upload-artifact' .github/workflows"),
        bash("ls .github"),
      ],
      11.6,
    ),
    assistant("The upload step points at a folder the build moved. Checking the path once more.", 11.2),
    activity([bash("test -d dist/nightly")], 11.1),
    activity([read("scripts/nightly.sh"), edit("scripts/nightly.sh"), bash("bash -n scripts/nightly.sh")], 11),
    assistant("The upload now reads `build/nightly`, where the build writes it.", 10.6),
    summary(10.5, { status: "completed", durationMs: 74_000, toolCount: 9 }),
  ];
}

/// The turn still running: failures so far, no reply yet.
function liveTurn(): AcpmuxRow[] {
  return [
    user("Why does the nightly upload fail?", 2),
    activity(
      [
        bash("gh run list --workflow nightly.yml --limit 3"),
        bash("gh run view 4242 --log-failed | tail -40", true, "Exit code 1\nrun 4242 has no failed jobs"),
        bash("rg -n 'upload-artifact' .github/workflows", true, "Exit code 2\nrg: .github/workflows: No such file"),
      ],
      1.8,
    ),
    assistant("The upload step points at a folder the build moved. Checking the path once more.", 1.5),
    activity([bash("test -d dist/nightly", true, "Exit code 1")], 1.4),
  ];
}

const variant = (rows: AcpmuxRow[], note: string, running = false): AgentPaneVariant => ({
  note,
  snapshot: chat(rows, { title: "Failed command folds", harness: "claude", ...(running && { status: "running" }) }),
});

export default agentPaneEntry({
  id: "agent-pane.failed-command-folds",
  title: "Failed command folds",
  area: "Agent pane",
  height: 640,
  widths: { narrow: 420, normal: 760, wide: 900 },
  covers: ["agent-session/acpmux/conversation/ToolRun.tsx#ToolRun"],
  variants: {
    failed: variant(failedTurn(), "Three of nine commands failed: the ended turn, its Worked for and its runs."),
    passed: variant(passedTurn(), "The same turn with nothing failed, to compare its folds."),
    live: variant(liveTurn(), "The turn still running, three commands failed so far.", true),
  },
});
