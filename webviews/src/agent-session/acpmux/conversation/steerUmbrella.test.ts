// l10n-allow-file: test prompts and replies, not shipped UI.
// The `umbrella` arm of turnFoldSteered (Leo, 2026-11-29, on one turn drawn as "Worked for 48s",
// "Worked for 33s", "Working for 18s" split by his steers: "these should be under one umbrella
// working for i feel like potentially since you didnt say anthing and it's a part of the same
// situation it's just that i steered you with messages"). A steer the agent said nothing before
// splits nothing: one "Working for" over the whole turn, live and ended, every steer drawn in place.
// A steer after a reply still splits, as `in-order` does, so that reply stays in sight above it.
import { afterEach, expect, test } from "bun:test";
import type { AcpmuxRow } from "../../../chat/transcript/model";
import { turnView } from "../../../chat/transcript/conversation/turns";

const T = 1_800_000_000_000;

const call = (id: string, at: number, status = "completed"): AcpmuxRow => ({
  id,
  version: 1,
  at,
  kind: "activity",
  toolCount: 1,
  items: [
    {
      kind: "tool",
      text: "Bash",
      tool: {
        id: `call-${id}`,
        title: id,
        kind: "execute",
        status,
        command: `echo ${id}`,
      },
    },
  ],
});
const steer = (id: string, at: number, text: string): AcpmuxRow => ({
  id,
  version: 1,
  at,
  kind: "user",
  text,
  steer: "landed",
});
const reply = (id: string, at: number, text: string): AcpmuxRow => ({
  id,
  version: 1,
  at,
  kind: "assistant",
  text,
});
const prompt: AcpmuxRow = {
  id: "p1",
  version: 1,
  at: T,
  kind: "user",
  text: "Fix the grid",
};
const summary: AcpmuxRow = {
  id: "sum",
  version: 1,
  at: T + 100_000,
  kind: "turnSummary",
  status: "completed",
  durationMs: 100_000,
  turnStartedAtMs: T,
};

const arm = (name: string | undefined) => {
  if (name)
    (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments = { "turn-fold-steered": name };
};
afterEach(() => {
  delete (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments;
});

const live = (rows: AcpmuxRow[]) =>
  turnView(rows, new Set(), {
    now: T + 99_000,
    working: true,
    turnStartedAtMs: T,
  });
const ended = (rows: AcpmuxRow[]) => turnView([...rows, summary], new Set(), { now: T + 101_000, working: false });
const headers = (rows: AcpmuxRow[]) => rows.filter((row) => row.kind === "worked");

/// Leo's case: two steers into silence, the agent working on.
const silent = (done: boolean): AcpmuxRow[] => [
  prompt,
  call("ls", T + 10_000),
  steer("s1", T + 48_000, "also the docs"),
  call("docs", T + 50_000),
  steer("s2", T + 81_000, "and check the nightly"),
  call("gh", T + 85_000, done ? "completed" : "in_progress"),
  ...(done ? [reply("a1", T + 98_000, "Done: grid, docs, nightly green.")] : []),
];

test("umbrella: two steers into silence draw one Working for over the whole turn, each steer in place", () => {
  arm("umbrella");
  const rows = live(silent(false));
  const ids = rows.map((row) => row.id);
  expect(headers(rows).map((row) => [row.id, row.turnPhase])).toEqual([["worked-p1", "running"]]);
  // Its clock runs from the prompt, not from the last steer.
  expect(headers(rows)[0]!.at).toBe(T);
  expect(ids).toContain("s1");
  expect(ids).toContain("s2");
  expect(ids.indexOf("s1")).toBeLessThan(ids.indexOf("s2"));
});

test("umbrella: the ended turn keeps one Worked for, timed from the prompt, both steers in sight closed", () => {
  arm("umbrella");
  const rows = ended(silent(true));
  const ids = rows.map((row) => row.id);
  const worked = headers(rows);
  expect(worked.map((row) => row.id)).toEqual(["worked-p1"]);
  expect(worked[0]!.durationMs).toBe(100_000);
  // The person's own words never fold.
  expect(ids).toContain("s1");
  expect(ids).toContain("s2");
  expect(ids).toContain("a1");
});

test("in-order (the default) still splits the same turn at each steer", () => {
  expect(headers(live(silent(false))).length).toBe(3);
  expect(headers(ended(silent(true))).length).toBe(3);
});

test("umbrella: a steer after a reply still splits, the reply in sight above it", () => {
  arm("umbrella");
  const rows = ended([
    prompt,
    call("ls", T + 10_000),
    reply("r1", T + 40_000, "Fixing the grid's gap now."),
    steer("s1", T + 48_000, "also the docs"),
    call("docs", T + 50_000),
    steer("s2", T + 81_000, "and check the nightly"),
    call("gh", T + 85_000),
    reply("a1", T + 98_000, "Done."),
  ]);
  const ids = rows.map((row) => row.id);
  // s1 follows a reply: a fold of its own; s2 came into silence after it: no third.
  expect(headers(rows).map((row) => row.id)).toEqual(["worked-p1", "worked-s1"]);
  expect(ids.indexOf("r1")).toBeLessThan(ids.indexOf("s1"));
  expect(ids).toContain("s2");
});
