// l10n-allow-file: test fixture prompts, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import {
  compactCustomizeOutput,
  customizeRunState,
  dispatchCustomizeRun,
  hasCustomizeRunner,
  idleRun,
  readRun,
  resetCustomizeRunsForTest,
  runCustomize,
  runReducer,
  sameCustomizeRun,
  setCustomizeRunner,
  shareLine,
  shareTarget,
  subscribeCustomizeRun,
} from "./customizeRun";

afterEach(() => {
  setCustomizeRunner(undefined);
  resetCustomizeRunsForTest();
});

test("readRun mirrors the daemon allowlist", () => {
  expect(readRun({ customize: "keep" })).toEqual({ customize: "keep" });
  expect(readRun({ customize: "revert" })).toEqual({ customize: "revert" });
  expect(readRun({ customize: "try", target: "pr:12", minutes: 30 })).toEqual({
    customize: "try",
    target: "pr:12",
    minutes: 30,
  });
  expect(readRun({ customize: "try", target: "dir:/tmp/x" })).toBeTruthy();
  expect(readRun({ customize: "try", target: "sha:abc1234" })).toBeTruthy();
  expect(readRun({ customize: "try", target: "--help" })).toBeUndefined();
  expect(readRun({ customize: "try", target: "pr:x" })).toBeUndefined();
  expect(readRun({ customize: "try", target: "Upper" })).toBeUndefined();
  expect(readRun({ customize: "try", target: "pr:1", minutes: 0 })).toBeUndefined();
  expect(readRun({ customize: "try", target: "pr:1", minutes: 241 })).toBeUndefined();
  expect(readRun({ customize: "try" })).toBeUndefined();
  expect(readRun({ customize: "rm" })).toBeUndefined();
  expect(readRun("keep")).toBeUndefined();
});

test("runReducer: try then keep or revert, failures go back", () => {
  const tryRun = { customize: "try", target: "pr:1" } as const;
  let s = runReducer(idleRun, { type: "start" });
  expect(s.phase).toBe("running");
  s = runReducer(s, { type: "done", run: tryRun, ok: true });
  expect(s.phase).toBe("tried");
  s = runReducer(s, { type: "start" });
  s = runReducer(s, { type: "done", run: { customize: "keep" }, ok: false });
  expect(s).toMatchObject({ phase: "tried", failed: true });
  s = runReducer(runReducer(s, { type: "start" }), { type: "done", run: { customize: "revert" }, ok: true });
  expect(s.phase).toBe("reverted");
  expect(runReducer(runReducer(idleRun, { type: "start" }), { type: "done", run: tryRun, ok: false })).toMatchObject({
    phase: "idle",
    failed: true,
  });
});

test("runner hook", async () => {
  expect(hasCustomizeRunner()).toBe(false);
  expect((await runCustomize({ customize: "keep" })).ok).toBe(false);
  setCustomizeRunner({ available: () => true, run: async () => ({ ok: true, output: "hi" }) });
  expect(hasCustomizeRunner()).toBe(true);
  expect(await runCustomize({ customize: "keep" })).toEqual({ ok: true, output: "hi" });
});

test("Go: only a PR, offered after that PR's try-on, and it ends the card", () => {
  expect(readRun({ customize: "go", target: "pr:57001" })).toEqual({ customize: "go", target: "pr:57001" });
  expect(readRun({ customize: "go", target: "branch:x" })).toBeUndefined();
  expect(readRun({ customize: "go", target: "darker" })).toBeUndefined();
  expect(readRun({ customize: "go" })).toBeUndefined();
  const tried = (target: string) =>
    runReducer(runReducer(idleRun, { type: "start" }), { type: "done", run: { customize: "try", target }, ok: true });
  expect(tried("pr:57001")).toMatchObject({ phase: "tried", pr: "pr:57001" });
  expect(tried("darker").pr).toBeUndefined();
  const went = runReducer(runReducer(tried("pr:57001"), { type: "start" }), {
    type: "done",
    run: { customize: "go", target: "pr:57001" },
    ok: true,
  });
  expect(went.phase).toBe("went");
  const failed = runReducer(runReducer(tried("pr:57001"), { type: "start" }), {
    type: "done",
    run: { customize: "go", target: "pr:57001" },
    ok: false,
  });
  expect(failed).toMatchObject({ phase: "tried", failed: true, pr: "pr:57001" });
});

test("Share: the tried target's one-line install, code only, kept through Keep", () => {
  const tryRun = { customize: "try", target: "pr:51234", minutes: 15 } as const;
  let s = runReducer(runReducer(idleRun, { type: "start" }), { type: "done", run: tryRun, ok: true });
  expect(s.target).toBe("pr:51234");
  expect(shareLine(s.target)).toBe("cmux customize try pr:51234");
  s = runReducer(runReducer(s, { type: "start" }), { type: "done", run: { customize: "keep" }, ok: false });
  expect(s).toMatchObject({ phase: "tried", failed: true, target: "pr:51234" });
  s = runReducer(runReducer(s, { type: "start" }), { type: "done", run: { customize: "keep" }, ok: true });
  expect(s).toMatchObject({ phase: "kept", target: "pr:51234" });
  expect(shareLine("branch:lane/x")).toBe("cmux customize try branch:lane/x");
  expect(shareLine("sha:abc1234")).toBe("cmux customize try sha:abc1234");
  // A folder or a profile name is this Mac's only; a bad target has no line.
  expect(shareLine("dir:/tmp/x")).toBeUndefined();
  expect(shareLine("darker")).toBeUndefined();
  expect(shareLine("pr:x")).toBeUndefined();
  expect(shareLine(undefined)).toBeUndefined();
});

test("Share asks the daemon: a profile's setup repo, a folder's branch, else the page's own line", async () => {
  // No daemon: code still shares; a profile or folder has nothing to say.
  expect(await shareTarget("pr:7")).toEqual({ line: "cmux customize try pr:7", note: "" });
  expect(await shareTarget("kept-night")).toEqual({ line: undefined, note: "" });
  const sent: unknown[] = [];
  setCustomizeRunner({
    available: () => true,
    run: async (run) => {
      sent.push(run);
      if ("target" in run && run.target === "kept-night")
        return { ok: true, output: "a setup repo", line: "cmux setup install /h/cmux-setups/kept-night" };
      if ("target" in run && run.target === "dir:/w") return { ok: false, output: "push them first" };
      return { ok: false, output: "unknown method" };
    },
  });
  expect(await shareTarget("kept-night")).toEqual({
    line: "cmux setup install /h/cmux-setups/kept-night",
    note: "a setup repo",
  });
  expect(await shareTarget("dir:/w")).toEqual({ line: undefined, note: "push them first" });
  // An older daemon without Share: code falls back to the page's line, quietly.
  expect(await shareTarget("branch:lane/x")).toEqual({ line: "cmux customize try branch:lane/x", note: "" });
  expect(sent).toEqual([
    { customize: "share", target: "kept-night" },
    { customize: "share", target: "dir:/w" },
    { customize: "share", target: "branch:lane/x" },
  ]);
  // An agent's wrap-up action can never be a share.
  expect(readRun({ customize: "share", target: "pr:1" })).toBeUndefined();
});

test("runReducer tracks the active action and surfaces concise failure output", () => {
  const tryRun = { customize: "try", target: "pr:86737", minutes: 15 } as const;
  let s = runReducer(idleRun, { type: "start", run: tryRun });
  expect(s.phase).toBe("running");
  expect(s.running).toEqual(tryRun);
  expect(sameCustomizeRun(s.running, tryRun)).toBe(true);
  expect(sameCustomizeRun(s.running, { customize: "revert" })).toBe(false);

  s = runReducer(s, {
    type: "done",
    run: tryRun,
    ok: false,
    output: "\n  cmux: pr:86737 has no published layer yet  \nsecond line",
  });
  expect(s).toMatchObject({
    phase: "idle",
    failed: true,
    output: "cmux: pr:86737 has no published layer yet",
  });
  expect(s.running).toBeUndefined();

  // Starting again clears the old error output.
  s = runReducer(s, { type: "start", run: tryRun });
  expect(s.output).toBeUndefined();
  expect(s.failed).toBe(false);
  expect(compactCustomizeOutput("a".repeat(300))).toHaveLength(240);
});

test("runCustomize preserves thrown error messages", async () => {
  setCustomizeRunner({
    available: () => true,
    run: async () => {
      throw new Error("customize took too long");
    },
  });
  expect(await runCustomize({ customize: "try", target: "pr:86737" })).toEqual({
    ok: false,
    output: "customize took too long",
  });
});

test("keyed customize store shares live state and persists only settled phases across reload", () => {
  const backing = new Map<string, string>();
  const scope = globalThis as { localStorage?: Storage };
  const prevStorage = scope.localStorage;
  scope.localStorage = {
    get length() {
      return backing.size;
    },
    clear: () => backing.clear(),
    getItem: (key: string) => backing.get(key) ?? null,
    key: (index: number) => [...backing.keys()][index] ?? null,
    removeItem: (key: string) => {
      backing.delete(key);
    },
    setItem: (key: string, value: string) => {
      backing.set(key, value);
    },
  };
  try {
    const key = "1000\u0000Try PR #86737?";
    const tryRun = { customize: "try", target: "pr:86737", minutes: 15 } as const;
    let wakes = 0;
    const unsub = subscribeCustomizeRun(() => {
      wakes += 1;
    }, key);

    // Running is shared in memory, never written to localStorage.
    dispatchCustomizeRun(key, { type: "start", run: tryRun });
    expect(wakes).toBe(1);
    expect(customizeRunState(key)).toMatchObject({ phase: "running", running: tryRun });
    expect(backing.size).toBe(0);

    // Settling to tried persists across reload.
    dispatchCustomizeRun(key, { type: "done", run: tryRun, ok: true });
    expect(wakes).toBe(2);
    expect(customizeRunState(key)).toMatchObject({ phase: "tried", target: "pr:86737", pr: "pr:86737" });
    expect(backing.size).toBe(1);
    unsub();

    // Simulate a fresh page reload: preserve localStorage, clear memory cache.
    const raw = backing.get("cmux.agentPane.customizeRuns.v1")!;
    resetCustomizeRunsForTest();
    backing.set("cmux.agentPane.customizeRuns.v1", raw);
    expect(customizeRunState(key)).toMatchObject({ phase: "tried", target: "pr:86737", pr: "pr:86737" });

    // A failed revert does not overwrite the persisted tried state with failed/running.
    dispatchCustomizeRun(key, { type: "start", run: { customize: "revert" } });
    dispatchCustomizeRun(key, { type: "done", run: { customize: "revert" }, ok: false, output: "busy" });
    expect(customizeRunState(key)).toMatchObject({ phase: "tried", failed: true, output: "busy" });

    // Successful revert persists reverted across reload.
    dispatchCustomizeRun(key, { type: "start", run: { customize: "revert" } });
    dispatchCustomizeRun(key, { type: "done", run: { customize: "revert" }, ok: true });
    const afterRevert = backing.get("cmux.agentPane.customizeRuns.v1")!;
    resetCustomizeRunsForTest();
    backing.set("cmux.agentPane.customizeRuns.v1", afterRevert);
    expect(customizeRunState(key)).toMatchObject({ phase: "reverted", target: "pr:86737", pr: "pr:86737" });
  } finally {
    resetCustomizeRunsForTest();
    if (prevStorage === undefined) delete scope.localStorage;
    else scope.localStorage = prevStorage;
  }
});
