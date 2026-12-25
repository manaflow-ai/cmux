// l10n-allow-file: test fixture prompts, errors and replies, not shipped UI.
// A finished turn draws its "Worked for" only over work it can show (c-763204aef8, asks board: "API-error
// turn shows an empty 'Worked for Ns'"). A turn that died on an API error after only an omitted thought
// (Claude's `display: "omitted"` and redacted thinking reach the pane empty) folded that step under a
// line that opened to nothing; the error card has to stand alone. Every way a turn ends, and each fold
// a steer splits a turn into, must hold to it.
import { afterEach, expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { WORKED, turnView } from "./turns";

let at = 0;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (at += 1_000),
  ...extra,
});
const RATE_LIMIT =
  "API Error: Request rejected (429) · This request would exceed your account's rate limit. Please try again later.";
const summary = (status: string) =>
  row("summary", "turnSummary", {
    status,
    durationMs: 19_000,
    ...(status === "failed" || status === "error" ? { error: RATE_LIMIT } : {}),
  } as Partial<AcpmuxRow>);
/// A step of thinking with nothing to read: what the pane gets for omitted or redacted thinking.
const omittedThought = (id: string) => row(id, "activity", { items: [{ kind: "thought", text: "" }] as never });
/// A short thought that took under a second draws no row once done either (thoughts.ts isQuietThought).
const quietThought = (id: string) =>
  row(id, "activity", {
    items: [
      { kind: "thought", text: "Let me look." },
      { kind: "thought", text: " " },
    ] as never,
  });
const emptyStep = (id: string) => row(id, "activity", { items: [] as never });
const run = (id: string) =>
  row(id, "activity", {
    toolCount: 1,
    items: [
      { kind: "tool", tool: { id: `${id}-call`, title: "git status", kind: "execute", status: "completed" } },
    ] as never,
  });
const prompt = () => row("prompt", "user", { text: "Run the sidebar tests and fix what fails" });
const steer = () => row("steer", "user", { text: "only the sidebar ones", steer: "landed" });
const reply = (id: string) => row(id, "assistant", { text: "Running just the sidebar tests." });

const folds = (rows: AcpmuxRow[]) =>
  turnView(rows, new Set(), { agentFamily: "codex" }).filter((entry) => entry.kind === WORKED);

afterEach(() => {
  delete (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments;
});

const STATUSES = ["failed", "error", "cancelled", "interrupted", "completed"];
const NOTHING: [string, (id: string) => AcpmuxRow][] = [
  ["an omitted thought", omittedThought],
  ["a quiet thought", quietThought],
  ["an empty step", emptyStep],
];

// A failed turn keeps its time's line, "Failed after 19s", holding nothing (`foldEmpty`: no chevron,
// no toggle), so its card never stands alone under the prompt (Leo, 2026-11-29: "these failed things
// probably still need some kind of worked for otherwise the empty thing is weird").
const FAILED = new Set(["failed", "error"]);
for (const status of STATUSES)
  for (const [name, step] of [...NOTHING, ["nothing at all", undefined] as const])
    test(`a ${status} turn of only ${name} draws ${FAILED.has(status) ? "a Failed after over nothing" : "no Worked for"}`, () => {
      at = 0;
      const drawn = folds([prompt(), ...(step ? [step("step")] : []), summary(status)]);
      if (!FAILED.has(status)) {
        expect(drawn).toEqual([]);
        return;
      }
      expect(drawn).toHaveLength(1);
      expect(drawn[0]).toMatchObject({ id: "worked-prompt", foldEmpty: true, durationMs: 19_000, status });
    });

for (const family of ["codex", "claude"])
  test(`a failed ${family} turn with nothing to fold draws its line right under the prompt`, () => {
    at = 0;
    const view = turnView([prompt(), summary("failed")], new Set(), { agentFamily: family });
    const kinds = view.map((entry) => entry.kind).filter((kind) => kind !== "date");
    expect(kinds).toEqual(["user", WORKED, "turnSummary"]);
  });

for (const status of STATUSES)
  test(`a ${status} turn whose work draws keeps its Worked for`, () => {
    at = 0;
    const drawn = folds([prompt(), omittedThought("thought"), run("run"), summary(status)]);
    expect(drawn).toHaveLength(1);
  });

for (const arm of [undefined, "split", "in-order", "nested", "nested-open", "header"])
  for (const status of STATUSES)
    test(`a steered ${status} turn draws no Worked for over a stretch with nothing to show (${arm ?? "default"})`, () => {
      at = 0;
      if (arm)
        (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments = { "turn-fold-steered": arm };
      const empty = [prompt(), omittedThought("t1"), reply("r1"), steer(), quietThought("t2"), summary(status)];
      // A failed one keeps its time's one line over nothing (no chevron), never a fold per stretch.
      if (FAILED.has(status)) expect(folds(empty).map((fold) => fold.foldEmpty)).toEqual([true]);
      else expect(folds(empty)).toEqual([]);
      // Work on one side of the steer still folds; nothing the other side folds alone.
      at = 0;
      const half = [prompt(), run("run"), reply("r1"), steer(), omittedThought("t2"), summary(status)];
      expect(folds(half).length).toBeLessThanOrEqual(1);
      expect(folds(half).length).toBeGreaterThan(0);
    });

// A person's turn that only replied keeps its "Worked for 19s" so the reply doesn't move up at the end
// (turns.ts `holdsHeader`), but the line holds nothing: words alone, no chevron over nothing (`foldEmpty`).
for (const family of ["codex", "claude"]) {
  test(`a ${family} turn that only replied draws its Worked for with no chevron`, () => {
    at = 0;
    const drawn = turnView([prompt(), reply("r1"), summary("completed")], new Set(), { agentFamily: family }).filter(
      (entry) => entry.kind === WORKED,
    );
    expect(drawn).toHaveLength(1);
    expect(drawn[0]).toMatchObject({ id: "worked-prompt", foldEmpty: true });
  });

  test(`a ${family} turn that ran something before its reply keeps its chevron`, () => {
    at = 0;
    const drawn = turnView([prompt(), run("run"), reply("r1"), summary("completed")], new Set(), {
      agentFamily: family,
    }).filter((entry) => entry.kind === WORKED);
    expect(drawn).toHaveLength(1);
    expect(drawn[0]!.foldEmpty).toBeUndefined();
  });

  test(`a ${family} turn draws each earlier reply once when Worked for opens`, () => {
    at = 0;
    // At turn end the pane can keep Worked for open over visible replies while hiding the
    // completed calls between them. Repeated row IDs make scrolling up jump to the later copy.
    const rows = [prompt(), reply("r0"), reply("r1"), reply("answer"), summary("completed")];
    const closed = turnView(rows, new Set(), { agentFamily: family });
    const drawn = closed.filter((entry) => entry.kind === WORKED);
    expect(drawn).toHaveLength(1);
    expect(drawn[0]!.foldEmpty).toBeUndefined();
    const replies = (view: readonly AcpmuxRow[]) => view.filter((entry) => entry.kind === "assistant").map((r) => r.id);
    expect(replies(closed)).toEqual(["answer"]);
    const opened = turnView(rows, new Set([drawn[0]!.id]), { agentFamily: family });
    expect(replies(opened)).toEqual(["r0", "r1", "answer"]);
  });
}
