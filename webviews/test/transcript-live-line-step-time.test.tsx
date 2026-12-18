// l10n-allow-file: test fixture commands and replies, not shipped UI.
// The live line's own time beside a finished step ("Ran grep 2s · 15s"): Leo, 2026-11-05, on
// "Identify which wait belongs to the relay-login green step 0s · 32s · 384 tokens": "this thing
// is cool but it always only shows 0s?". The fixture is one real Claude turn through acpmux
// (test/fixtures/claude-subagent-launch.ndjson): a Bash call that ran 856ms, then a background
// Agent call whose result is only its launch, 411ms after it started.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { renderToStaticMarkup as renderMarkup } from "react-dom/server";
import type { ReactNode } from "react";
import { mergeToolItem } from "../src/agent-session/acpmux/direct";
import type { AcpmuxActivity, AcpmuxRow } from "../src/agent-session/acpmux/model";
import { Thinking } from "../src/agent-session/acpmux/conversation/Thinking";
import { THINKING, turnView } from "../src/agent-session/acpmux/conversation/turns";
import { StatusVerbContext } from "../src/agent-session/acpmux/statusVerbs";

// The line's two times (liveLineTimes.experiment.ts `labelled`) on the line itself
// (liveTurnClock.experiment.ts `line`): this file reads the thinking time and the turn's clock.
const TWO_TIMES = { "live-turn-clock": "line", "live-line-times": "labelled" };
beforeEach(() => {
  globalThis.cmuxExperiments = { ...TWO_TIMES };
});
afterEach(() => {
  delete globalThis.cmuxExperiments;
});

type Event = { seq: number; at: number; kind: string; msg: { params: { update: Record<string, any> } } };
const events: Event[] = readFileSync(new URL("./fixtures/claude-subagent-launch.ndjson", import.meta.url), "utf8")
  .trim()
  .split("\n")
  .map((line) => JSON.parse(line));

/// Each call as the pane folds its events (direct.ts mergeToolItem, stamped with each event's time).
function calls(): Map<string, AcpmuxActivity> {
  const items = new Map<string, AcpmuxActivity>();
  for (const event of events) {
    const update = event.msg.params.update;
    if (event.kind !== "tool_call" && event.kind !== "tool_call_update") continue;
    const id = String(update.toolCallId);
    items.set(id, mergeToolItem(items.get(id), update, id, "", event.at));
  }
  return items;
}
const [bash, agent] = [...calls().values()];

const prompt: AcpmuxRow = { id: "u", kind: "user", version: 1, at: events[0]!.at - 20_000 };
const run = (...items: AcpmuxActivity[]): AcpmuxRow => ({
  id: "run",
  kind: "activity",
  version: 1,
  at: prompt.at,
  items,
});
const line = (rows: AcpmuxRow[]) => turnView(rows, new Set(), { working: true }).find((row) => row.kind === THINKING)!;
const words = (node: ReactNode) =>
  renderMarkup(
    <StatusVerbContext.Provider value={{ mode: "thinking", verbs: ["Thinking"] }}>{node}</StatusVerbContext.Provider>,
  )
    .replace(/<[^>]+>/g, " ")
    .replace(/&#x27;/g, "'")
    .replace(/\s+/g, " ")
    .trim();
const drawn = (row: AcpmuxRow, now: number) =>
  words(
    <Thinking
      since={row.at}
      doing={row.doing}
      doingShell={row.doingShell}
      done={row.doingDone}
      doneMs={row.doingForMs}
      phaseAt={row.phaseAt}
      heardAt={row.heardAt}
      heardKey={row.heardKey}
      turnTotal={row.turnTotal}
      liveWait={row.liveWait}
      now={() => now}
    />,
  );

test("the fixture's calls carry the times Claude's events gave them", () => {
  expect(bash!.tool!.endedAt! - bash!.tool!.startedAt!).toBe(856);
  expect(agent!.tool!.endedAt! - agent!.tool!.startedAt!).toBe(411);
});

test("a step that ran under a second gives the line back to Thinking, never a floored 0s", () => {
  // The line reads Thinking the moment the call completes (Leo, 2026-11-07: "Why don't we just
  // immediately switch to the thinking?"), never the finished step with its frozen time.
  const live = line([prompt, run(bash!)]);
  expect(live.doing).toBeUndefined();
  // Under a second after it, the thinking has no time of its own yet: the turn's clock alone.
  const ended = bash!.tool!.endedAt!;
  expect(drawn(live, ended + 500)).toBe(`Thinking ${Math.floor((ended + 500 - prompt.at) / 1_000)}s`);
  expect(drawn(live, ended + 3_000)).toBe(`Thinking 3s · turn ${Math.floor((ended + 3_000 - prompt.at) / 1_000)}s`);
});

test("a subagent's launch never stands on the line as a step with its launch's time", () => {
  // Its call ended when the subagent started, in the background: the call's 411ms is no time of
  // the subagent's, which has its own row and clock.
  const live = line([prompt, run(bash!, agent!)]);
  expect(live.doing ?? "").not.toContain("Identify which wait");
  expect(drawn(live, prompt.at + 32_000)).not.toMatch(/\b0s\b/);
  // The same launch with its input withheld (a replay that kept only its title) is still a launch.
  const bare = { ...agent!, tool: { ...agent!.tool!, inputSummary: undefined } };
  expect(line([prompt, run(bash!, bare)]).doing ?? "").not.toContain("Identify which wait");
});

test("a step stamped at one moment has no time of its own: the line shows only the turn's", () => {
  const instant = { ...bash!, tool: { ...bash!.tool!, endedAt: bash!.tool!.startedAt } };
  const live = line([prompt, run(instant)]);
  expect(live.doingForMs).toBeUndefined();
  const ended = instant.tool.endedAt!;
  expect(drawn(live, ended + 500)).toBe(`Thinking ${Math.floor((ended + 500 - prompt.at) / 1_000)}s`);
});

test("thinking ticks from its first chunk after a silence, and a later silence says what it waits on", () => {
  // Leo, 2026-11-12, on "Thinking 683ms · turn 15m 15s": "the whatever ms gets stuck and becomes
  // false really quickly". The time beside Thinking is a live clock, never a frozen sum.
  const at = events[0]!.at;
  const thought = (startedAt: number, endedAt: number): AcpmuxActivity => ({
    kind: "thought",
    text: "Check the wait",
    startedAt,
    endedAt,
  });
  // 20 s of initial prefill after the prompt (inside FIRST_REPLY_SILENT_MS): the line never flipped
  // to Waiting, so the first thought continues the thinking stretch without jumping back to 0s.
  const brief = line([prompt, { ...run(), items: [thought(at, at + 420)] }]);
  expect(brief.phaseAt).toBe(prompt.at);
  expect(brief.heardAt).toBe(at + 420);
  expect(drawn(brief, at + 3_000)).toBe("Thinking 23s");
  // After a thought the model owes its next step (Leo, 2026-11-22: "write more detailed things than
  // just waiting"), still responsive at SILENT_MS (10 s).
  expect(drawn(brief, at + 420 + 12_000)).toBe("Waiting on the model's next step 12s · turn 32s");

  // Past FIRST_REPLY_SILENT_MS (35 s of nothing after the prompt, drawn as Waiting), then a thought:
  // its stretch starts at its first chunk, never counting the wait as thought.
  const late = prompt.at + 35_000;
  const afterWait = line([prompt, { ...run(), at: late, items: [thought(late, late + 420)] }]);
  expect(afterWait.phaseAt).toBe(late);
  expect(afterWait.heardAt).toBe(late + 420);
  expect(drawn(afterWait, late + 3_000)).toBe("Thinking 3s · turn 38s");
  expect(drawn(afterWait, late + 9_000)).toBe("Thinking 9s · turn 44s");
});

test("every finished row's own time: milliseconds under a second, none for one stamped at one moment", async () => {
  const { spanDuration } = await import("../src/agent-session/acpmux/conversation/turns");
  const t = ((key: string, args: { n: number }) => (key === "duration.ms" ? `${args.n}ms` : key)) as never;
  // The background launch's call, as the fixture times it, and the Bash step.
  expect(spanDuration(t, agent!.tool!.endedAt! - agent!.tool!.startedAt!)).toBe("411ms");
  expect(spanDuration(t, 32_000)).toBe("32s");
  expect(spanDuration(t, 0)).toBeUndefined();
  expect(spanDuration(t, -5)).toBeUndefined();
});

test("no finished span is drawn with formatDuration, which floors under a second to 0s", async () => {
  // The detector for the class: a finished call, command or scheduled run's end minus its start
  // goes through spanDuration ("856ms", or no time for a span stamped at one moment). A live clock
  // ticking from its start may read "0s" for its first second; a finished one never does.
  const { readdirSync, statSync } = await import("node:fs");
  const { join } = await import("node:path");
  // A file path, not the URL's: a checkout under a folder with a space reads "%20" in `pathname`.
  const root = fileURLToPath(new URL("../src", import.meta.url));
  const files = (dir: string): string[] =>
    readdirSync(dir).flatMap((name) => {
      const path = join(dir, name);
      return statSync(path).isDirectory() ? files(path) : /\.tsx?$/.test(name) ? [path] : [];
    });
  const offenders = files(root).flatMap((path) =>
    readFileSync(path, "utf8")
      .split("\n")
      .flatMap((text, index) =>
        /formatDuration\(.*\bendedAt\b/.test(text) ? [`${path.slice(root.length + 1)}:${index + 1}`] : [],
      ),
  );
  expect(offenders).toEqual([]);
});
