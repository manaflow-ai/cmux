import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
  brokenReason,
  brokenStates,
  judge,
  shardStates,
  stateKey,
  stillBroken,
  summary,
  axeReport,
  axeSummary,
} from "./health";

const ready = { id: "a", params: { entry: "ui.select", variant: "open" }, ready: "1" };

test("a state that rendered is healthy, even with quality findings", () => {
  expect(brokenReason(ready)).toBeNull();
  expect(brokenReason({ ...ready, play: null })).toBeNull();
  expect(brokenReason({ ...ready, play: { status: "pass" } })).toBeNull();
  expect(brokenReason({ ...ready, play: { status: "none" } })).toBeNull();
  expect(brokenReason({ ...ready, play: { status: "warn" } })).toBeNull();
  // A play that finished with failing quality steps (layout shift, long frames) has no error.
  expect(brokenReason({ ...ready, play: { status: "fail" } })).toBeNull();
  // A play that threw its motion probe's own problem failed on motion, a quality finding.
  const motion = { status: "fail", problems: ["motion did not settle"] };
  expect(brokenReason({ ...ready, play: { status: "fail", error: "motion did not settle", motion } })).toBeNull();
});

test("a play that throws is broken, whatever it threw", () => {
  const threw = (error: string) => brokenReason({ ...ready, play: { status: "fail", error } });
  expect(threw("Permission mode titles are not in menu order: Default | Full access")).toBe(
    "play threw: Permission mode titles are not in menu order: Default | Full access",
  );
  expect(threw("motion did not settle")).toBe("play threw: motion did not settle");
  expect(threw("TypeError: Cannot read properties of null (reading 'click')\n    at play (entry.ts:12:3)")).toBe(
    "play threw: TypeError: Cannot read properties of null (reading 'click')",
  );
  expect(threw("")).toBe("play threw with no message");
  expect(brokenStates([{ ...ready, play: { status: "fail", error: "nothing runs: no tray" } }])).toEqual(
    new Map([["ui.select#open", "play threw: nothing runs: no tray"]]),
  );
});

test("a stage that errors, never readies or dies is broken; one that is empty on purpose is not", () => {
  expect(brokenReason({ ...ready, ready: "error" })).toBe("the stage reported an error");
  expect(brokenReason({ ...ready, ready: null })).toBe("never reported ready");
  expect(brokenReason({ ...ready, ready: "error", error: "Target crashed" })).toBe("did not render: Target crashed");
});

test("a play that cannot find or reach its state is broken", () => {
  for (const error of ['play: no element for menuitemradio "Comfortable"', "play: waitFor did not hold within 5000 ms"])
    expect(brokenReason({ ...ready, play: { status: "fail", error } })).toBe(error);
});

test("states are keyed by entry and variant, whatever the theme or width", () => {
  const dark = { ...ready, id: "dark", ready: "error", params: { ...ready.params, theme: "dark" } };
  const light = { ...ready, id: "light", ready: null, params: { ...ready.params, theme: "light" } };
  expect(stateKey(dark)).toBe("ui.select#open");
  expect(brokenStates([dark, light])).toEqual(new Map([["ui.select#open", "the stage reported an error"]]));
});

test("a state broken on every render carries the newest render's reason", () => {
  // Batch run 46553659118, leg 15: no ready report on the loaded first render, the play's own
  // failure on the quieter retries, which is what the one-at-a-time base replay reports too.
  const first = new Map([
    ["a#one", "never reported ready"],
    ["b#two", "never reported ready"],
  ]);
  const retry = new Map([
    ["a#one", "play threw: the send moved in 2 phases"],
    ["c#three", "the stage reported an error"],
  ]);
  // b#two rendered on the retry: no longer broken. c#three was not broken before: not retried as broken.
  expect(stillBroken(first, retry)).toEqual(new Map([["a#one", "play threw: the send moved in 2 phases"]]));
  expect(stillBroken(first, new Map())).toEqual(new Map());
});

test("only unlisted broken states fail; listed states that render are reported as fixed", () => {
  const broken = new Map([
    ["a#one", "never reported ready"],
    ["b#two", "the stage reported an error"],
  ]);
  const allowlist = { "b#two": "waiting on X", "c#three": "waiting on Y", "d#four": "not in this run" };
  const verdict = judge(["a#one", "b#two", "c#three"], broken, allowlist);
  expect(verdict).toEqual({
    fresh: [{ state: "a#one", reason: "never reported ready" }],
    known: [{ state: "b#two", reason: "the stage reported an error" }],
    fixed: ["c#three"],
  });
  expect(summary(verdict, 3)).toContain("- a#one: never reported ready");
  expect(summary(verdict, 3)).toContain("remove from broken-allowlist.json:\n- c#three");
});

test("every allowlisted state names an entry and variant and says why it waits", () => {
  const allowlist = JSON.parse(readFileSync(join(import.meta.dir, "broken-allowlist.json"), "utf8")) as Record<string, unknown>;
  for (const [state, reason] of Object.entries(allowlist)) {
    expect(state).toMatch(/^[\w.-]+#[\w.-]+$/);
    expect(typeof reason === "string" && reason.trim().length > 10).toBe(true);
  }
});

test("a shard holds the same states whatever cases come before them", () => {
  // By position (shardCases), one case added ahead moved every later state to another leg, so a bisect probe of
  // `health (8)` judged other states than the batch's leg 8 (batch run 46040477174).
  const at = (entry: string, variant: string, theme: string) => ({ id: `${entry}#${variant}-${theme}`, params: { entry, variant, theme } });
  const before = ["a", "b", "c", "d", "e", "f", "g", "h"].flatMap((v) => [at("x", v, "dark"), at("x", v, "light")]);
  const after = [at("new", "one", "dark"), ...before];
  for (let leg = 0; leg < 3; leg++) {
    const was = shardStates(before, 3, leg).map((item) => item.id);
    expect(shardStates(after, 3, leg).map((item) => item.id).filter((id) => !id.startsWith("new"))).toEqual(was);
  }
  // Each state's cases share a leg, and every case lands in exactly one.
  const legs = [0, 1, 2].map((leg) => shardStates(after, 3, leg));
  expect(legs.flat().length).toBe(after.length);
  for (const leg of legs) for (const item of leg) expect(leg.filter((o) => stateKey(o) === stateKey(item)).length).toBe(2 - Number(item.params.entry === "new"));
});

test("retries run a quarter of the first render's workers, at least one", async () => {
  const { retryConcurrency } = await import("./health");
  // A shard left 86 cases not ready; one at a time their retries outran the 20-minute step (run 46081509797).
  expect(retryConcurrency(12)).toBe(3);
  expect(retryConcurrency(3)).toBe(1);
  expect(retryConcurrency(1)).toBe(1);
});

test("the last retry of a few cases renders them one at a time, as the base replay does", async () => {
  const { retryConcurrency, QUIET_RETRY_CASES } = await import("./health");
  // Ten legs of batch run 46113542594 held load-only shift and ready-time reds through retries at a
  // quarter of the workers; the base replay, one case at a time, rendered them clean and the judge failed them.
  expect(retryConcurrency(12, true, 4)).toBe(1);
  expect(retryConcurrency(12, true, QUIET_RETRY_CASES)).toBe(1);
  // Many cases left (86 not ready in run 46081509797): one at a time outran the step, so a quarter still.
  expect(retryConcurrency(12, true, 86)).toBe(3);
  // An earlier retry still runs a quarter, however few cases it has.
  expect(retryConcurrency(12, false, 4)).toBe(3);
});

test("axe violations are counted by rule and state, and a state without axe is not checked", () => {
  const report = axeReport([
    { params: { entry: "a", variant: "x" }, axe: [{ id: "color-contrast", impact: "serious", nodes: 2 }] },
    { params: { entry: "a", variant: "x", colorScheme: "dark" }, axe: [{ id: "color-contrast", impact: "serious", nodes: 1 }, { id: "label", impact: "critical", nodes: 1 }] },
    { params: { entry: "b", variant: "y" }, axe: [] },
    { params: { entry: "c", variant: "z" }, axe: null },
  ]);
  expect(report.states).toBe(2);
  expect(report.withViolations).toBe(1);
  expect(report.nodes).toBe(4);
  expect(report.rules.map((r) => r.rule)).toEqual(["color-contrast", "label"]);
  expect(axeSummary(report)).toContain("1 of 2 states");
  expect(axeSummary(axeReport([]))).toBe("");
});
