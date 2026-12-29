// A wrap-up answer that runs `cmux customize` instead of sending its label (wrapUp.ts): the
// agent's `{label, run}` action, with `run` one of four typed requests the daemon allows
// (`_acpmux/customize_run`, cmux-tui acpmux customize_run.rs). The page never builds a command
// line: it sends the typed request, and the daemon checks it again. Leo, 2026-11-24: "A
// thing at turn end of a way to try on the customization. Boom. And a way to save it or share it."

import { holdWebSwap } from "../../../pages/shared/webSwap";

export type CustomizeRun =
  | { customize: "try"; target: string; minutes?: number }
  | { customize: "keep" }
  | { customize: "revert" }
  // Go: the PR tried on is merge-ready at the head the person saw (`cmux customize go pr:N`).
  // Leo, 2026-11-25: "have that one click merge ready, or like one click readiness to merge, like
  // the go button for that to happen".
  | { customize: "go"; target: string };

export const MAX_MINUTES = 240;

// The daemon's own check (customize_run.rs `valid_target`): never a flag, never a control character.
const TARGET =
  // eslint-disable-next-line no-control-regex
  /^(?:pr:\d+|sha:[0-9a-fA-F]{7,40}|branch:[A-Za-z0-9._/][A-Za-z0-9._/-]*|dir:[^-\u0000-\u001f\u007f][^\u0000-\u001f\u007f]*|[a-z0-9_][a-z0-9_-]*)$/;
const GO_TARGET_RE = /^pr:\d{1,9}$/;
const PR_TARGET_RE = /^pr:\d+$/;
const SHARE_PREFIX_RE = /^(?:pr|branch|sha):/;

/// `value` as a run, or undefined when it is not one the daemon would take (the same allowlist).
export function readRun(value: unknown): CustomizeRun | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const { customize, target, minutes } = value as Record<string, unknown>;
  if (customize === "keep" || customize === "revert") return { customize };
  if (customize === "go")
    return typeof target === "string" && GO_TARGET_RE.test(target) ? { customize, target } : undefined;
  if (customize !== "try" || typeof target !== "string" || target.length > 400 || !TARGET.test(target))
    return undefined;
  if (minutes === undefined || minutes === null) return { customize, target };
  if (typeof minutes !== "number" || !Number.isInteger(minutes) || minutes < 1 || minutes > MAX_MINUTES)
    return undefined;
  return { customize, target, minutes };
}

/// Whether two customize actions name the same button on a wrap-up card.
export function sameCustomizeRun(a: CustomizeRun | undefined, b: CustomizeRun | undefined): boolean {
  if (!a || !b || a.customize !== b.customize) return false;
  if (a.customize === "try" && b.customize === "try") return a.target === b.target && a.minutes === b.minutes;
  if (a.customize === "go" && b.customize === "go") return a.target === b.target;
  return true;
}

/// Safe, localized product error keys mapped from daemon/CLI failures so internal URLs,
/// manifest names, and raw transport errors are never exposed in user-facing UI.
export type CustomizeFailureKey =
  | "liveCustomize.failed"
  | "liveCustomize.failedUnpublished"
  | "liveCustomize.failedTimeout"
  | "liveCustomize.failedDisconnected"
  | "liveCustomize.failedNeedsBuild";

export function customizeFailureKey(output: string | undefined): CustomizeFailureKey {
  const text = output?.toLowerCase() ?? "";
  if (!text) return "liveCustomize.failed";
  if (text.includes("no published layer") || text.includes("not published")) {
    return "liveCustomize.failedUnpublished";
  }
  if (text.includes("took too long") || text.includes("timed out") || text.includes("timeout")) {
    return "liveCustomize.failedTimeout";
  }
  if (
    text.includes("not connected") ||
    text.includes("not open") ||
    text.includes("did not start") ||
    text.includes("could not start") ||
    text.includes("no daemon")
  ) {
    return "liveCustomize.failedDisconnected";
  }
  if (
    text.includes("needs a build") ||
    text.includes("nothing a running cmux can take") ||
    text.includes("refused: abi")
  ) {
    return "liveCustomize.failedNeedsBuild";
  }
  return "liveCustomize.failed";
}

/// Where a card's customize buttons stand. After a try-on succeeds the card offers Keep and
/// Revert, and Go first when what was tried is a PR; any of them ends it.
export type RunPhase = "idle" | "running" | "tried" | "kept" | "reverted" | "went";
export type RunState = {
  phase: RunPhase;
  /** the phase to return to when the run fails */ back: RunPhase;
  failed: boolean;
  /** safe localized error key when `failed` is true */ failure?: CustomizeFailureKey;
  /** the action currently in flight while `phase === "running"` */ running?: CustomizeRun;
  /** the PR the last try-on put on (`pr:N`), which Go marks merge-ready */ pr?: string;
  /** what the last successful try-on put on, for Share */ target?: string;
};
export type RunEvent =
  | { type: "start"; run?: CustomizeRun }
  | { type: "done"; run: CustomizeRun; ok: boolean; output?: string };

export const idleRun: RunState = { phase: "idle", back: "idle", failed: false };

export function runReducer(state: RunState, event: RunEvent): RunState {
  if (event.type === "start") {
    if (state.phase === "running") return state;
    const next: RunState = { phase: "running", back: state.phase, failed: false };
    if (event.run) next.running = event.run;
    if (state.target !== undefined) next.target = state.target;
    if (state.pr !== undefined) next.pr = state.pr;
    return next;
  }
  if (!event.ok) {
    const next: RunState = {
      phase: state.back,
      back: state.back,
      failed: true,
      failure: customizeFailureKey(event.output),
    };
    if (state.target !== undefined) next.target = state.target;
    if (state.pr !== undefined) next.pr = state.pr;
    return next;
  }
  const { run } = event;
  if (run.customize === "try") {
    const next: RunState = { phase: "tried", back: "tried", failed: false, target: run.target };
    if (PR_TARGET_RE.test(run.target)) next.pr = run.target;
    return next;
  }
  const phase: RunPhase = run.customize === "keep" ? "kept" : run.customize === "go" ? "went" : "reverted";
  const next: RunState = { phase, back: phase, failed: false };
  if (state.target !== undefined) next.target = state.target;
  if (state.pr !== undefined) next.pr = state.pr;
  return next;
}

// Shared + persisted customize state by card `answerKey`: keeps the transcript card and any pinned
// copy in sync while a run is in flight, and preserves settled/tried state (`tried`, `kept`,
// `reverted`, `went`) across the webview reload that `cmux customize try pr:N` / `revert` triggers.
// Transient `running` and `failed` states stay in memory only, so a reload can never stick a card in
// "Trying it on...".
const RUNS_STORAGE_KEY = "cmux.agentPane.customizeRuns.v1";
const RUNS_CAP = 50;
type PersistedRun = { phase: "tried" | "kept" | "reverted" | "went"; target?: string; pr?: string };

const MAX_MEMORY_RUNS = 200;

let persistedRuns: Map<string, PersistedRun> | undefined;
const memoryRuns = new Map<string, RunState>();
const runListeners = new Map<string, Set<() => void>>();
const runListenerSnapshots = new Map<string, (() => void)[]>();

function rememberMemoryRun(key: string, state: RunState): void {
  memoryRuns.delete(key);
  memoryRuns.set(key, state);
  if (memoryRuns.size <= MAX_MEMORY_RUNS) return;
  for (const [candidateKey, candidateState] of memoryRuns) {
    if (memoryRuns.size <= MAX_MEMORY_RUNS) break;
    if (candidateKey === key || candidateState.phase === "running" || runListeners.has(candidateKey)) continue;
    memoryRuns.delete(candidateKey);
  }
}

function isPersistedRun(value: unknown): value is PersistedRun {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const { phase, target, pr } = value as { phase?: unknown; target?: unknown; pr?: unknown };
  if (phase !== "tried" && phase !== "kept" && phase !== "reverted" && phase !== "went") return false;
  if (target !== undefined && typeof target !== "string") return false;
  if (pr !== undefined && typeof pr !== "string") return false;
  return true;
}

function readPersistedRuns(): Map<string, PersistedRun> {
  if (persistedRuns) return persistedRuns;
  const clean = new Map<string, PersistedRun>();
  try {
    const raw = globalThis.localStorage?.getItem(RUNS_STORAGE_KEY);
    if (raw) {
      const parsed: unknown = JSON.parse(raw);
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        const record = parsed as Record<string, unknown>;
        for (const key in record) {
          if (Object.hasOwn(record, key) && isPersistedRun(record[key])) clean.set(key, record[key] as PersistedRun);
        }
      }
    }
  } catch {
    // Storage unavailable or corrupt: fall back to memory only.
  }
  persistedRuns = clean;
  return persistedRuns;
}

function persistRun(key: string, state: RunState): void {
  if (state.phase !== "tried" && state.phase !== "kept" && state.phase !== "reverted" && state.phase !== "went") {
    return;
  }
  const runs = readPersistedRuns();
  runs.delete(key);
  const entry: PersistedRun = { phase: state.phase };
  if (state.target !== undefined) entry.target = state.target;
  if (state.pr !== undefined) entry.pr = state.pr;
  runs.set(key, entry);
  while (runs.size > RUNS_CAP) {
    const oldest = runs.keys().next().value;
    if (oldest === undefined) break;
    runs.delete(oldest);
  }
  try {
    const store = globalThis.localStorage;
    if (store) {
      const serialized: Record<string, PersistedRun> = {};
      for (const [k, v] of runs) serialized[k] = v;
      const raw = JSON.stringify(serialized);
      if (store.getItem(RUNS_STORAGE_KEY) !== raw) store.setItem(RUNS_STORAGE_KEY, raw);
    }
  } catch {
    // Full or blocked storage keeps the state for this page only.
  }
}

export function customizeRunState(key: string): RunState {
  const live = memoryRuns.get(key);
  if (live) {
    memoryRuns.delete(key);
    memoryRuns.set(key, live);
    return live;
  }
  const saved = readPersistedRuns().get(key);
  if (!saved) return idleRun;
  const hydrated: RunState = { phase: saved.phase, back: saved.phase, failed: false };
  if (saved.target !== undefined) hydrated.target = saved.target;
  if (saved.pr !== undefined) hydrated.pr = saved.pr;
  rememberMemoryRun(key, hydrated);
  return hydrated;
}

export function dispatchCustomizeRun(key: string, event: RunEvent): RunState {
  const prev = customizeRunState(key);
  const next = runReducer(prev, event);
  if (next === prev) return prev;
  rememberMemoryRun(key, next);
  persistRun(key, next);
  const listeners = runListeners.get(key);
  if (listeners && listeners.size > 0) {
    if (listeners.size === 1) {
      listeners.values().next().value!();
    } else {
      let snapshot = runListenerSnapshots.get(key);
      if (!snapshot) {
        snapshot = [...listeners];
        runListenerSnapshots.set(key, snapshot);
      }
      for (let i = 0; i < snapshot.length; i += 1) {
        const listener = snapshot[i]!;
        if (listeners.has(listener)) listener();
      }
    }
  }
  return next;
}

export function subscribeCustomizeRun(listener: () => void, key: string): () => void {
  let listeners = runListeners.get(key);
  if (!listeners) {
    listeners = new Set<() => void>();
    runListeners.set(key, listeners);
  }
  listeners.add(listener);
  runListenerSnapshots.delete(key);
  return () => {
    if (listeners.delete(listener)) {
      runListenerSnapshots.delete(key);
      if (listeners.size === 0 && runListeners.get(key) === listeners) runListeners.delete(key);
    }
  };
}

export function resetCustomizeRunsForTest(): void {
  memoryRuns.clear();
  persistedRuns = undefined;
  runListeners.clear();
  runListenerSnapshots.clear();
  try {
    globalThis.localStorage?.removeItem(RUNS_STORAGE_KEY);
  } catch {
    // No localStorage in this test environment.
  }
}

/// Runs `action` while holding `webSwap` reloads until the result is dispatched and persisted,
/// preventing `WebBundleGracefulReload` from reloading the webview mid-flight after `web-dev.json`
/// changes and losing the settled `tried`/`reverted` state.
export async function executeCustomizeRun(
  action: CustomizeRun,
  dispatch: (event: RunEvent) => void,
): Promise<RunResult> {
  const release = holdWebSwap(() => "customize.running");
  dispatch({ type: "start", run: action });
  try {
    const result = await runCustomize(action);
    dispatch({ type: "done", run: action, ok: result.ok, output: result.output });
    return result;
  } finally {
    release();
  }
}

/// The one line that puts `target` on someone else's cmux, for Share when the daemon cannot say:
/// code anyone with the repo can fetch (`pr:N`, `branch:B`, `sha:S`). A folder or a profile name
/// lives on this Mac, so only the daemon's Share (customize_run.rs `share`) has a line for it: the
/// setup repo it writes from the profile, or the branch the folder's checkout is pushed to.
export function shareLine(target: string | undefined): string | undefined {
  if (!target || !SHARE_PREFIX_RE.test(target)) return undefined;
  const run = readRun({ customize: "try", target });
  // l10n-allow: a shell command, not prose
  return run ? `cmux customize try ${target}` : undefined;
}

/// The card's own Share button (never an agent's action: `readRun` does not take it).
export type ShareRun = { customize: "share"; target: string };
export type RunResult = { ok: boolean; output: string; line?: string };

type Runner = {
  /// Whether the daemon serves `_acpmux/customize_run` now: when not, a typed answer sends its label.
  available(): boolean;
  run(run: CustomizeRun | ShareRun): Promise<RunResult>;
};
let runner: Runner | undefined;

/// The pane's client sets it; tests set their own. Without one a run settles `{ok: false}`.
export function setCustomizeRunner(next: Runner | undefined): void {
  runner = next;
}

export function hasCustomizeRunner(): boolean {
  return runner?.available() === true;
}

export async function runCustomize(run: CustomizeRun | ShareRun): Promise<RunResult> {
  if (!runner) return { ok: false, output: "" };
  try {
    return await runner.run(run);
  } catch (error) {
    return { ok: false, output: error instanceof Error ? error.message : "" };
  }
}

/// What Share copies and says for `target`: the daemon's line (a profile's setup repo, a folder's
/// pushed branch, code as it is), else the page's own for code; `note` is the daemon's words, where
/// the setup repo is or why there is no line.
export async function shareTarget(target: string): Promise<{ line?: string; note: string }> {
  const fallback = shareLine(target);
  if (!hasCustomizeRunner()) return { line: fallback, note: "" };
  const result = await runCustomize({ customize: "share", target });
  if (result.ok && result.line) return { line: result.line, note: result.output };
  return { line: fallback, note: fallback ? "" : result.output };
}
