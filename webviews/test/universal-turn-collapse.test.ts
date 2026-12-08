// l10n-allow-file: test fixtures only.
// Universal default turn collapse: across every harness and trajectory type, everything between a
// user prompt and the final assistant answer collapses by default (completed, stopped/cancelled,
// failed, multi-retry auto_resume chains, turns without summaries, and split mid-turn tail pages).
// Only an actively working turn (`working: true` on the last turn) stays open while running, and
// collapses as soon as it finishes.
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { THINKING, toggleTurnFold, turnViewFrom, WORKED } from "../src/agent-session/acpmux/conversation/turns";
import { activity, assistant, summary, tool, user } from "../src/gallery/fixtures/acpmux";

const NOW = Date.now();
const LONG_UPDATE =
  "I checked the CI logs and found three separate issues:\n\n" +
  "- Nine workflow variable references are missing\n" +
  "- Two fleet-scaler timing flakes\n" +
  "- Local refs are stale and need refreshing before pushing";

const bash = (minutes: number, cmd = "git status") =>
  activity([tool(cmd, "execute", "completed", { command: cmd })], minutes);

const edit = (minutes: number, path = "src/app.ts") =>
  activity([tool(`Edit ${path}`, "edit", "completed", { path })], minutes);

const visibleAssistants = (rows: readonly AcpmuxRow[]) =>
  rows.filter((row) => row.kind === "assistant").map((row) => row.text);

const visibleTools = (rows: readonly AcpmuxRow[]) =>
  rows.filter((row) => !row.ended).flatMap((row) => row.items ?? []).filter((item) => item.tool);

for (const family of ["codex", "claude", "gemini", "muse", "opencode", "pi", undefined] as const) {
  test(`default collapse (${family ?? "default"}): collapses long mid-turn updates and tools between prompt and final answer`, () => {
    const rows: AcpmuxRow[] = [
      user("Fix the CI failure", 20),
      assistant(LONG_UPDATE, 18),
      bash(17),
      assistant("Narrowing down the exact test failure across two crates and checking refs.", 16),
      edit(15),
      assistant("Fixed the CI failure and verified tests pass.", 14),
      summary(13, { durationMs: 60_000, toolCount: 2, status: "completed" }),
    ];

    const drawn = turnViewFrom(rows, new Set(), { now: NOW, agentFamily: family }).rows;
    const folds = drawn.filter((row) => row.kind === WORKED);
    expect(folds).toHaveLength(1);
    expect(folds[0]!.foldOpen).toBe(false);
    expect(visibleAssistants(drawn)).toEqual(["Fixed the CI failure and verified tests pass."]);
    expect(visibleTools(drawn)).toHaveLength(0);
  });
}

test("stopped/cancelled Codex turn collapses by default and toggles open on click", () => {
  const rows: AcpmuxRow[] = [
    user("Keep monitoring CI until green", 60),
    { ...assistant(LONG_UPDATE, 55), assistantPhase: "commentary" },
    bash(50, "gh run view"),
    { ...assistant("The local refs are stale; refreshing remote tracking refs now.", 45), assistantPhase: "commentary" },
    bash(40, "git fetch origin"),
    summary(35, { durationMs: 25 * 60_000, toolCount: 2, status: "cancelled" }),
  ];

  const closed = turnViewFrom(rows, new Set(), { now: NOW, agentFamily: "codex" }).rows;
  const fold = closed.find((row) => row.kind === WORKED);
  expect(fold).toBeDefined();
  expect(fold!.foldOpen).toBe(false);
  expect(visibleAssistants(closed)).toEqual([]);
  expect(visibleTools(closed)).toHaveLength(0);

  const expanded = toggleTurnFold(rows, new Set(), fold!.id);
  const opened = turnViewFrom(rows, expanded, { now: NOW, agentFamily: "codex" }).rows;
  expect(opened.find((row) => row.kind === WORKED)?.foldOpen).toBe(true);
  expect(visibleAssistants(opened)).toHaveLength(2);

  const reclosed = toggleTurnFold(rows, expanded, fold!.id);
  const collapsedAgain = turnViewFrom(rows, reclosed, { now: NOW, agentFamily: "codex" }).rows;
  expect(collapsedAgain.find((row) => row.kind === WORKED)?.foldOpen).toBe(false);
});

test("auto_resume retry chain merges into one collapsed turn without intermediate cards or commentary leaks", () => {
  const rows: AcpmuxRow[] = [
    { ...user("Land the PR", 90), promptId: "p1" },
    { ...assistant(LONG_UPDATE, 85), assistantPhase: "commentary" },
    edit(84, "a.ts"),
    summary(80, { status: "failed", durationMs: 600_000, error: "Upstream capacity error" }),
    {
      id: "user-resume-1",
      version: 1,
      at: NOW - 79 * 60_000,
      kind: "user",
      text: "",
      incoming: { kind: "hidden" },
      continues: true,
      promptId: "p1~resume-1",
    },
    { ...assistant("Resuming from where the capacity error cut off.", 75), assistantPhase: "commentary" },
    bash(70, "cargo test"),
    edit(65, "b.ts"),
    summary(60, { status: "cancelled", durationMs: 1_200_000, toolCount: 2 }),
  ];

  const drawn = turnViewFrom(rows, new Set(), { now: NOW, agentFamily: "codex" }).rows;
  const folds = drawn.filter((row) => row.kind === WORKED);
  expect(folds).toHaveLength(1);
  expect(folds[0]!.foldOpen).toBe(false);
  expect(drawn.filter((row) => row.kind === "turnSummary")).toHaveLength(1);
  expect(visibleAssistants(drawn)).toEqual([]);
  expect(visibleTools(drawn)).toHaveLength(0);
});

test("actively working turn stays open while running and collapses as soon as work finishes", () => {
  const rows: AcpmuxRow[] = [
    user("Investigate memory growth", 10),
    { ...assistant("Inspecting allocations across the worker pool.", 9), assistantPhase: "commentary" },
    bash(8, "rg -n alloc src/"),
    { ...assistant("Found the leak in the cache map and patched it.", 7), assistantPhase: "final_answer" },
  ];

  // Still working (without a final_answer yet): keeps live commentary visible while running.
  const inProgressRows = rows.slice(0, 3);
  const live = turnViewFrom(inProgressRows, new Set(), { now: NOW, working: true, agentFamily: "claude" }).rows;
  expect(visibleAssistants(live)).toEqual(["Inspecting allocations across the worker pool."]);
  expect(live.some((row) => row.kind === THINKING)).toBe(true);

  // Idle / finished (even without a turnSummary record): collapses automatically.
  const settled = turnViewFrom(rows, new Set(), { now: NOW, working: false, agentFamily: "claude" }).rows;
  const fold = settled.find((row) => row.kind === WORKED);
  expect(fold).toBeDefined();
  expect(fold!.foldOpen).toBe(false);
  expect(visibleAssistants(settled)).toEqual(["Found the leak in the cache map and patched it."]);
  expect(visibleTools(settled)).toHaveLength(0);
});

test("split mid-turn tail page without leading user prompt still collapses ended work", () => {
  const rows: AcpmuxRow[] = [
    { ...assistant(LONG_UPDATE, 30), assistantPhase: "commentary" },
    bash(28, "cargo check"),
    { ...assistant("Continuing with the next build step.", 25), assistantPhase: "commentary" },
    bash(24, "cargo test"),
    { ...assistant("All checks pass and the branch is ready.", 20), assistantPhase: "final_answer" },
    summary(19, { durationMs: 600_000, toolCount: 2, status: "completed" }),
  ];

  const drawn = turnViewFrom(rows, new Set(), { now: NOW, working: false, agentFamily: "claude" }).rows;
  const fold = drawn.find((row) => row.kind === WORKED);
  expect(fold).toBeDefined();
  expect(fold!.foldOpen).toBe(false);
  expect(visibleAssistants(drawn)).toEqual(["All checks pass and the branch is ready."]);
  expect(visibleTools(drawn)).toHaveLength(0);
});

test("reply-only holdsHeader turn marks Worked for as foldEmpty so it never renders a chevron that opens to blank", () => {
  const rows: AcpmuxRow[] = [
    user("Status update?", 10),
    assistant("All 8 suites are green; nothing changed since my last report.", 9),
    summary(9, { durationMs: 8_732, toolCount: 0, status: "completed" }),
  ];

  const closed = turnViewFrom(rows, new Set(), { now: NOW, working: false, agentFamily: "claude" }).rows;
  const fold = closed.find((row) => row.kind === WORKED);
  expect(fold).toBeDefined();
  expect(fold!.foldEmpty).toBe(true);
  expect(fold!.foldOpen).toBe(false);

  // Even if toggled, an empty holdsHeader fold never opens or duplicates the reply.
  const toggled = turnViewFrom(rows, new Set([fold!.id]), { now: NOW, working: false, agentFamily: "claude" }).rows;
  expect(toggled.find((row) => row.kind === WORKED)?.foldOpen).toBe(false);
  expect(visibleAssistants(toggled)).toEqual(["All 8 suites are green; nothing changed since my last report."]);
});
