// l10n-allow-file: test fixture prompts and host words, not shipped UI.
// The quiet Cloud start line (cloudStartViewModel `quietStage`): the stage a start is on, why the chat
// waits and its live clock (never a usual wait), from the same rows the startup checklist shows.
import { expect, test } from "bun:test";
import type { CloudStartProgress } from "./cloudStartProgress";
import { MACHINE_START_SLOW_MS, quietStage, stageClock, startupChecklist } from "./cloudStartViewModel";

const base: CloudStartProgress = { key: "k", task: "fix the build", state: "starting", folder: "paint" };
const stage = (start: CloudStartProgress, now = 20_000) =>
  quietStage(start, startupChecklist(start, undefined, now, "en"), undefined, now);

test("a start just sent is starting its machine, with no usual-wait hint", () => {
  expect(stage(base)).toEqual({
    id: "machine",
    label: "Starting your Cloud machine",
    step: 1,
    steps: 3,
  });
  // The host's older `step` says the same, and a known start time gives the line its clock.
  expect(stage({ ...base, step: "machine", machineStartedAt: 10_000 })).toMatchObject({
    id: "machine",
    since: 10_000,
  });
});

test("the copy stage says the copy's own progress when the host reports it", () => {
  // Before any copy line the folder is linked, not copied: a folder of this Mac is projected by default.
  const linking = { ...base, step: "folder" } as const;
  expect(stage(linking)).toMatchObject({
    id: "clone",
    label: "Linking your folder",
    step: 2,
  });
  // A seed or copy under way says it copies.
  expect(stage({ ...linking, clone: { state: "running", phase: "copy" } })).toMatchObject({
    id: "clone",
    label: "Copying your folder",
  });
  const clone = {
    state: "running",
    startedAt: 12_000,
    phase: "copy",
    progress: { filesDone: 1200, filesTotal: 3000 },
  } as const;
  expect(stage({ ...base, hasRepository: true, machineFinishedAt: 12_000, clone })).toMatchObject({
    id: "clone",
    detail: "1,200 of 3,000 files",
    since: 12_000,
  });
});

test("a GitHub repository's start says it clones from GitHub, never that it copies the project (cmux#53226)", () => {
  const cloning = { ...base, step: "folder", cwd: "github:manaflow-ai/cmuxterm-hq", folder: "cmuxterm-hq" } as const;
  expect(stage(cloning)).toMatchObject({ id: "clone", label: "Cloning from GitHub" });
  // A folder of this Mac is linked (projected), and says it copies once a copy is under way.
  expect(stage({ ...base, step: "folder", cwd: "/Users/dev/paint" })).toMatchObject({
    label: "Linking your folder",
  });
  expect(
    stage({ ...base, step: "folder", cwd: "/Users/dev/paint", clone: { state: "running", phase: "prepare" } }),
  ).toMatchObject({ label: "Copying your folder" });
});

// cmux#66260: the folder step says what happens to the source the person picked, never "Connecting your project".
test("the folder step's line, by the start's source: a local folder, a GitHub repository, or none", () => {
  const folderStep = (start: CloudStartProgress) => stage({ ...start, machineFinishedAt: 11_000, step: "folder" });
  // A local folder is projected by default: nothing is copied, so the line links it.
  const local = { ...base, cwd: "/Users/dev/paint" } as const;
  expect(folderStep(local)).toMatchObject({ id: "clone", label: "Linking your folder", step: 2, steps: 3 });
  // Its projection fell back (or a seed or copy runs): the line says the folder is copied, with the files so far.
  expect(folderStep({ ...local, clone: { state: "running", phase: "projection_fallback" } })).toMatchObject({
    label: "Copying your folder",
  });
  expect(
    folderStep({ ...local, clone: { state: "running", phase: "copy", progress: { filesDone: 3, filesTotal: 9 } } }),
  ).toMatchObject({ label: "Copying your folder", detail: "3 of 9 files" });
  // A GitHub repository is cloned on the machine: nothing of this Mac is linked or copied.
  const github = { ...base, cwd: "github:manaflow-ai/cmux", folder: "cmux" } as const;
  expect(folderStep(github)).toMatchObject({ id: "clone", label: "Cloning from GitHub", step: 2, steps: 3 });
  expect(folderStep({ ...github, clone: { state: "running", phase: "fetch" } })).toMatchObject({
    label: "Cloning from GitHub",
  });
  // No folder (a chat in the machine's home): there is no folder step, the agent's start follows the machine.
  const none: CloudStartProgress = { key: "k", task: "hi", state: "starting", home: true };
  expect(stage(none)).toMatchObject({ id: "machine", step: 1, steps: 2 });
  expect(stage({ ...none, step: "opening" })).toMatchObject({ id: "harness", step: 2, steps: 2 });
  for (const start of [local, github, none]) expect(stage(start)?.label).not.toMatch(/Connecting|project/);
});

test("setup counts only once the host reports it, and a cached snapshot is quick", () => {
  const cloned = { ...base, hasRepository: true, clone: { state: "done" } } as const;
  // No setup reported: the next stage is the agent's.
  expect(stage({ ...cloned, agent: "Claude Code" })).toMatchObject({
    id: "harness",
    label: "Starting Claude Code",
    step: 3,
    steps: 3,
  });
  expect(stage({ ...cloned, setup: { state: "running", status: "building", startedAt: 15_000 } })).toEqual({
    id: "setup",
    label: "Running your setup script",
    since: 15_000,
    step: 3,
    steps: 4,
  });
  expect(stage({ ...cloned, setup: { state: "running", status: "ready" } })).not.toHaveProperty("detail");
  // A start with no setup script skips it: the agent's stage is next.
  expect(stage({ ...cloned, setup: { state: "skipped", hasScript: false } })?.id).toBe("harness");
});

test("a start with no project skips the copy", () => {
  const home = { key: "k", task: "hi", state: "starting", home: true, step: "opening", agent: "Codex" } as const;
  expect(stage(home)).toMatchObject({ id: "harness", label: "Starting Codex", step: 2, steps: 2 });
});

test("no stage once the agent has started or the start failed", () => {
  expect(stage({ ...base, initialized: true })).toBeUndefined();
  expect(stage({ ...base, state: "failed", message: "no machine" })).toBeUndefined();
});

test("a step's clock reads whole seconds under a minute, then m:ss, then h:mm:ss, never ahead of time", () => {
  expect(stageClock(0)).toBe("0s");
  expect(stageClock(999)).toBe("0s");
  expect(stageClock(12_400)).toBe("12s");
  expect(stageClock(59_999)).toBe("59s");
  expect(stageClock(60_000)).toBe("1:00");
  expect(stageClock(65_000)).toBe("1:05");
  expect(stageClock(10 * 60_000 + 9_000)).toBe("10:09");
  expect(stageClock(3_723_000)).toBe("1:02:03");
  expect(stageClock(-5)).toBe("0s");
});

test("no stage ever carries a usual-wait hint, and only a running copy carries its progress", () => {
  const starts: CloudStartProgress[] = [
    base,
    { ...base, step: "machine" },
    { ...base, step: "folder" },
    { ...base, hasRepository: true, clone: { state: "running", phase: "clone" } },
    { ...base, hasRepository: true, clone: { state: "done" }, setup: { state: "running", status: "building" } },
    { ...base, hasRepository: true, clone: { state: "done" }, setup: { state: "running", status: "ready" } },
    { ...base, hasRepository: true, clone: { state: "done" }, step: "opening", agent: "Codex" },
  ];
  for (const start of starts) {
    const line = stage(start);
    expect(line).toBeDefined();
    expect(JSON.stringify(line)).not.toMatch(/usually|first time|"eta"/i);
    if (line?.id !== "clone") expect(line).not.toHaveProperty("detail");
  }
});

test("the checklist rows' durations use the same clock: seconds, then m:ss", () => {
  const rows = startupChecklist(
    {
      ...base,
      hasRepository: true,
      machineStartedAt: 0,
      machineFinishedAt: 400,
      clone: { state: "done", startedAt: 1_000, finishedAt: 76_000 },
      setup: { state: "running", status: "building", startedAt: 76_000 },
    },
    undefined,
    88_500,
    "en",
  );
  expect(rows.map((row) => [row.id, row.duration])).toEqual([
    ["machine", "0s"],
    ["clone", "1:15"],
    ["setup", "12s"],
    ["harness", undefined],
  ]);
});

test("a machine waking from a pause or a resume says Waking machine, on its row and as the stage", () => {
  const waking = { ...base, step: "machine", waking: true } as const;
  const rows = startupChecklist(waking, undefined, 20_000, "en");
  expect(rows[0]).toMatchObject({ id: "machine", status: "running", detail: "Waking machine" });
  expect(stage(waking)).toMatchObject({ id: "machine", label: "Waking machine" });
  // Once the machine is up the row is done and says nothing of waking.
  const up = startupChecklist({ ...waking, step: "folder" }, undefined, 20_000, "en");
  expect(up[0].detail).toBeUndefined();
  expect(stage({ ...base, step: "machine" })).toMatchObject({ label: "Starting your Cloud machine" });
});

test("the line's clock goes on from the Send across stages, never back to 0s (cmux#66059)", () => {
  const sent: CloudStartProgress = { ...base, startedAt: 1_000, machineStartedAt: 7_000 };
  expect(stage({ ...sent, step: "machine" })).toMatchObject({ id: "machine", since: 1_000 });
  expect(stage({ ...sent, step: "folder", machineFinishedAt: 12_000 })).toMatchObject({ id: "clone", since: 1_000 });
  expect(stage({ ...sent, step: "opening", machineFinishedAt: 12_000, harnessStartedAt: 20_000 })).toMatchObject({
    since: 1_000,
  });
});

// Production 2026-12-01: a new machine took up to 198 s to exist. Past a minute the line says the machine is taking
// longer than usual beside its clock (Leo, 2026-12-01: "normal cloud working is the gate to launch").
test("a machine still coming past a minute says it is taking longer than usual, and keeps its clock", () => {
  const sent = { ...base, startedAt: 1_000 };
  expect(stage(sent, 1_000 + MACHINE_START_SLOW_MS - 1)).not.toHaveProperty("detail");
  expect(stage(sent, 1_000 + MACHINE_START_SLOW_MS)).toMatchObject({
    id: "machine",
    label: "Starting your Cloud machine",
    detail: "taking longer than usual",
    since: 1_000,
  });
});
