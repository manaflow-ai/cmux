import { utf8Decoder, utf8Encoder } from "./ui/utf8";
// A project's worktree recipe and a worktree's setup run, as the session host serves them
// (cmux-tui `git_ops/worktree_recipe.rs` and `worktree_setup.rs`; ops `git.worktree.setup` and
// `project.update` field `worktree`, spec/resource-operations-v2.json). Shared by the agent pane
// (a new worktree chat's setup line) and Settings (the Worktree Setup card); other surfaces import
// the types from here rather than restating them.

/** A recipe as one source spells it: the repository's files, or the project's saved override.
 *  A saved command wins over the repository's; a saved empty command turns the repository's off;
 *  saved `include` lines are added after the repository's. */
export type WorktreeRecipe = {
  setup?: string;
  run?: string;
  teardown?: string;
  /** `.worktreeinclude` lines: the ignored files copied from the main checkout. */
  include?: string[];
};

/** The recipe a new worktree gets: the merged commands, and each source as it is. */
export type ResolvedWorktreeRecipe = {
  setup: string | null;
  run: string | null;
  teardown: string | null;
  include: string[];
  /** What `.worktreeinclude` and `.cmux/worktree.toml` say. */
  repository: WorktreeRecipe;
  /** The project's saved override, when it has one. */
  saved?: WorktreeRecipe;
  /** The repository files read (relative to the main checkout). */
  files: string[];
  /** A file the session host could not read, in its own words. */
  problems?: string[];
  /** Present when the repository's own setup or teardown is in effect: those commands run only once
   *  the person approved this recipe (by fingerprint) on this machine. */
  approval?: WorktreeSetupApproval;
};

/** The person's answer to a repository recipe: `fingerprint` is what `git.worktree.setup.run`
 *  takes as `approve`. */
export type WorktreeSetupApproval = { fingerprint: string; approved: boolean };

/** `none`: the recipe copies and runs nothing. `awaiting_approval`: the repository's setup waits for
 *  the person (nothing copied or run yet). `copying` and `running` are live; the rest are final. */
export type WorktreeSetupState =
  | "none"
  | "awaiting_approval"
  | "copying"
  | "running"
  | "succeeded"
  | "failed"
  | "timed_out"
  | "interrupted";

export type WorktreeIncludeReport = { copied: number; kept: number; outside: string[]; problems: string[] };

/** One read of a worktree's setup: its state, and its output from the read's `since`. */
export type WorktreeSetupRun = {
  state: WorktreeSetupState;
  port?: number;
  /** The setup command it runs (none: the recipe only copies files). */
  setup?: string;
  exitCode?: number;
  include?: WorktreeIncludeReport;
  startedMs?: number;
  finishedMs?: number;
  /** The output from `outputStart` to `outputEnd` (at most the host's last 64 KiB). */
  output: string;
  outputStart: string;
  /** The byte offset to read from next (`since`). */
  outputEnd: string;
};

export type WorktreeSetupRead = {
  root: string;
  mainRoot?: string;
  recipe?: ResolvedWorktreeRecipe;
  run: WorktreeSetupRun;
};

const RECIPE_KEYS = ["setup", "run", "teardown"] as const;
const STATES = new Set<WorktreeSetupState>([
  "none",
  "awaiting_approval",
  "copying",
  "running",
  "succeeded",
  "failed",
  "timed_out",
  "interrupted",
]);

/** True once nothing changes any more: reading again shows the same state. */
export function isFinalSetupState(state: WorktreeSetupState): boolean {
  return state !== "copying" && state !== "running";
}

/** How often a live setup is read again, and the read's own stop: the host's 30-minute deadline
 *  ends every setup, so a reader past it stops whatever the last read said. */
export const SETUP_READ_INTERVAL_MS = 1000;
export const SETUP_READ_DEADLINE_MS = 31 * 60 * 1000;
/** The output a reader keeps: the host's own cap on one read. */
export const SETUP_OUTPUT_CAP = 64 * 1024;

const record = (value: unknown): Record<string, unknown> | undefined =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
const text = (value: unknown): string | undefined => (typeof value === "string" ? value : undefined);
const count = (value: unknown): number | undefined => {
  const number = typeof value === "string" && value !== "" ? Number(value) : value;
  return typeof number === "number" && Number.isFinite(number) ? number : undefined;
};
function lines(value: unknown): string[] {
  if (!Array.isArray(value) || value.length === 0) return [];
  const out: string[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const item = value[i];
    if (typeof item === "string") out.push(item);
  }
  return out;
}

export function setupState(value: unknown): WorktreeSetupState {
  return typeof value === "string" && STATES.has(value as WorktreeSetupState) ? (value as WorktreeSetupState) : "none";
}

/** A recipe from the wire, keeping only the fields it names. */
export function readRecipe(value: unknown): WorktreeRecipe {
  const source = record(value);
  if (!source) return {};
  const recipe: WorktreeRecipe = {};
  for (let i = 0; i < RECIPE_KEYS.length; i += 1) {
    const key = RECIPE_KEYS[i]!;
    const command = text(source[key]);
    if (command !== undefined) recipe[key] = command;
  }
  if (Array.isArray(source.include)) recipe.include = lines(source.include);
  return recipe;
}

export function readResolvedRecipe(value: unknown): ResolvedWorktreeRecipe | undefined {
  const source = record(value);
  if (!source) return undefined;
  const out: ResolvedWorktreeRecipe = {
    setup: text(source.setup) ?? null,
    run: text(source.run) ?? null,
    teardown: text(source.teardown) ?? null,
    include: lines(source.include),
    repository: readRecipe(source.repository),
    files: lines(source.files),
  };
  const saved = record(source.saved);
  if (saved) out.saved = readRecipe(saved);
  const problems = lines(source.problems);
  if (problems.length > 0) out.problems = problems;
  const approval = record(source.approval);
  const fingerprint = text(approval?.fingerprint);
  if (fingerprint) out.approval = { fingerprint, approved: approval?.approved === true };
  return out;
}

export function readSetupRun(value: unknown): WorktreeSetupRun {
  const source = record(value);
  if (!source) return { state: "none", output: "", outputStart: "0", outputEnd: "0" };
  const out: WorktreeSetupRun = {
    state: setupState(source.state),
    output: text(source.output) ?? "",
    outputStart: text(source.output_start) ?? "0",
    outputEnd: text(source.output_end) ?? "0",
  };
  const port = count(source.port);
  if (port !== undefined) out.port = port;
  const setup = text(source.setup);
  if (setup) out.setup = setup;
  const exitCode = count(source.exit_code);
  if (exitCode !== undefined) out.exitCode = exitCode;
  const include = record(source.include);
  if (include) {
    out.include = {
      copied: count(include.copied) ?? 0,
      kept: count(include.kept) ?? 0,
      outside: lines(include.outside),
      problems: lines(include.problems),
    };
  }
  const startedMs = count(source.started_ms);
  if (startedMs !== undefined) out.startedMs = startedMs;
  const finishedMs = count(source.finished_ms);
  if (finishedMs !== undefined) out.finishedMs = finishedMs;
  return out;
}

/** A `git.worktree.setup` reply (its `value`, or the result itself). */
export function readSetupReply(reply: unknown): WorktreeSetupRead | undefined {
  const outer = record(reply);
  const source = record(outer?.value) ?? outer;
  const root = text(source?.root);
  if (!source || !root) return undefined;
  const out: WorktreeSetupRead = {
    root,
    run: readSetupRun(source.run),
  };
  const mainRoot = text(source.main_root);
  if (mainRoot) out.mainRoot = mainRoot;
  const recipe = readResolvedRecipe(source.recipe);
  if (recipe) out.recipe = recipe;
  return out;
}

/** The output so far after one more read: a read that starts past what was kept (the host dropped
 *  the middle) starts over from its own start; the kept text never grows past the cap in UTF-8
 *  bytes, as the host counts it. */
const setupUtf8Encoder = utf8Encoder;
const setupUtf8Decoder = utf8Decoder;

export function appendSetupOutput(kept: string, keptEnd: string, read: WorktreeSetupRun): string {
  const joined = read.outputStart === keptEnd ? kept + read.output : read.output;
  // UTF-8 takes at most 3 bytes per UTF-16 unit: a short text is under the cap without encoding it.
  if (joined.length * 3 <= SETUP_OUTPUT_CAP) return joined;
  const bytes = setupUtf8Encoder.encode(joined);
  if (bytes.length <= SETUP_OUTPUT_CAP) return joined;
  // The last cap's worth of bytes, starting on a character's first byte.
  let start = bytes.length - SETUP_OUTPUT_CAP;
  while (start < bytes.length && (bytes[start]! & 0xc0) === 0x80) start += 1;
  return setupUtf8Decoder.decode(bytes.subarray(start));
}

/** The last non-empty line of `output`, for a one-line tail. */
export function lastOutputLine(output: string): string {
  let end = output.length;
  while (end > 0) {
    const nl = output.lastIndexOf("\n", end - 1);
    const start = nl + 1;
    const lineEnd = end > start && output.charCodeAt(end - 1) === 13 ? end - 1 : end;
    if (lineEnd > start) {
      const line = output.slice(start, lineEnd).trim();
      if (line) return line;
    }
    if (nl < 0) break;
    end = nl;
  }
  return "";
}

/** The saved override a project would hold after an edit, or null for none (clears it). */
export function savedRecipe(edit: WorktreeRecipe): WorktreeRecipe | null {
  const out: WorktreeRecipe = {};
  let hasField = false;
  for (let i = 0; i < RECIPE_KEYS.length; i += 1) {
    const key = RECIPE_KEYS[i]!;
    if (edit[key] !== undefined) {
      out[key] = edit[key];
      hasField = true;
    }
  }
  if (edit.include && edit.include.length > 0) {
    const include: string[] = [];
    for (let i = 0; i < edit.include.length; i += 1) {
      const trimmed = edit.include[i]!.trim();
      if (trimmed) include.push(trimmed);
    }
    if (include.length > 0) {
      out.include = include;
      hasField = true;
    }
  }
  return hasField ? out : null;
}
