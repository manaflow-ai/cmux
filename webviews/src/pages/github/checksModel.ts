// The CI dashboard's model (Leo, 2026-11-07: "here's your big dashboard"): jobs grouped into rows,
// a matrix's shards (`health (0)` … `health (7)`) one row with a pip each; rows in the order a
// person acts on them (failing, running, queued, then passed folded to one line); the tally, the
// share done, and an ETA from how long each job took at the base branch's tip.
import type { DashboardChecks, DashboardJob } from "./types";
import { intl } from "../../ui/intl";

export type JobState = DashboardJob["state"];

/** One dashboard row: a job, or a matrix's shards. */
export interface DashboardRow {
  key: string;
  name: string;
  workflow: string;
  /** The worst of its jobs' states. */
  state: JobState;
  jobs: DashboardJob[];
  /** More than one shard of one matrix. */
  matrix: boolean;
}

const WORST: Record<JobState, number> = { failed: 0, running: 1, queued: 2, passed: 3, skipped: 4 };
const MATRIX = /^(.*\S)\s*\(([^()]*)\)$/;
const JOB_URL_ID = /\/job\/(\d+)/;

/** `jobs` as rows: a matrix's shards (same workflow, `name (x)`) together, in their first job's place. */
export function dashboardRows(jobs: readonly DashboardJob[]): DashboardRow[] {
  const byKey = new Map<string, DashboardRow>();
  const counts = new Map<string, number>();
  // One matrix is one workflow run's shards: a push run's and a pull_request run's stay apart.
  const names: (string | undefined)[] = [];
  const matrixKeys: (string | undefined)[] = [];
  for (let i = 0; i < jobs.length; i += 1) {
    const job = jobs[i]!;
    const name = MATRIX.exec(job.name)?.[1];
    names.push(name);
    if (name !== undefined) {
      const mk = `${job.workflow}\0${job.event ?? ""}\0${name}`;
      matrixKeys.push(mk);
      counts.set(mk, (counts.get(mk) ?? 0) + 1);
    } else {
      matrixKeys.push(undefined);
    }
  }
  for (let i = 0; i < jobs.length; i += 1) {
    const job = jobs[i]!;
    const name = names[i];
    const mk = matrixKeys[i];
    const grouped = mk !== undefined && (counts.get(mk) ?? 0) > 1;
    const key = grouped ? mk : `${job.workflow}\0${job.name}\0${job.id}`;
    const row = byKey.get(key);
    if (row) {
      row.jobs.push(job);
      if (WORST[job.state] < WORST[row.state]) row.state = job.state;
    } else {
      byKey.set(key, {
        key,
        name: grouped ? name! : job.name,
        workflow: job.workflow,
        state: job.state,
        jobs: [job],
        matrix: grouped,
      });
    }
  }
  return [...byKey.values()];
}

/** Rows by what a person does with them: failing, running, queued, done. */
export function dashboardBuckets(rows: readonly DashboardRow[]) {
  const failed: DashboardRow[] = [];
  const running: DashboardRow[] = [];
  const queued: DashboardRow[] = [];
  const passed: DashboardRow[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    switch (row.state) {
      case "failed":
        failed.push(row);
        break;
      case "running":
        running.push(row);
        break;
      case "queued":
        queued.push(row);
        break;
      case "passed":
      case "skipped":
        passed.push(row);
        break;
    }
  }
  return { failed, running, queued, passed };
}

export interface DashboardSummary {
  passed: number;
  failed: number;
  running: number;
  queued: number;
  total: number;
  /** Jobs done, 0 to 1. */
  progress: number;
  /** Seconds until the last running or queued job should end, from the base's durations; null when unknown. */
  eta: number | null;
}

/** The tally over jobs (not rows), the share done, and the ETA at `now`. */
export function dashboardSummary(jobs: readonly DashboardJob[], now: number): DashboardSummary {
  return { ...dashboardTally(jobs), eta: dashboardEta(timedJobs(jobs), now) };
}

/** The tally and the share done: what does not move with the clock, read once per answer. */
export function dashboardTally(jobs: readonly DashboardJob[]): Omit<DashboardSummary, "eta"> {
  let passed = 0;
  let failed = 0;
  let running = 0;
  let queued = 0;
  for (let i = 0; i < jobs.length; i += 1) {
    switch (jobs[i]!.state) {
      case "passed":
      case "skipped":
        passed += 1;
        break;
      case "failed":
        failed += 1;
        break;
      case "running":
        running += 1;
        break;
      case "queued":
        queued += 1;
        break;
    }
  }
  const total = jobs.length;
  return { passed, failed, running, queued, total, progress: total ? (passed + failed) / total : 1 };
}

/** The jobs the ETA reads: running or queued with a base duration. A clock tick reads only these. */
export function timedJobs(jobs: readonly DashboardJob[]): DashboardJob[] {
  return jobs.filter((job) => (job.state === "running" || job.state === "queued") && job.expected != null);
}

/** Seconds until the last of `timed` (timedJobs) should end at `now`; null when none says. */
export function dashboardEta(timed: readonly DashboardJob[], now: number): number | null {
  let eta: number | null = null;
  for (const job of timed) {
    const left = job.expected! - (job.state === "running" ? elapsed(job, now) : 0);
    eta = Math.max(eta ?? 0, left, 0);
  }
  return eta;
}

/** Whether a row's time moves with the clock: one of its jobs runs (rowTime counts it up to now). */
export function liveRow(row: DashboardRow): boolean {
  return row.jobs.some((job) => job.state === "running");
}

/** Whether a row draws its failures under it (ChecksDashboard Failure), which on a wide band takes
 *  the whole width (styles.css `.gh-ci-row:has(.gh-ci-failure)`). */
export function wideRow(row: DashboardRow): boolean {
  return (
    row.state === "failed" &&
    row.jobs.some((job) => job.state === "failed" && (row.matrix || !!job.failure?.step || !!job.failure?.excerpt))
  );
}

/** `next` with each row that says the same as the one of its key in `previous` replaced by that
 *  one, so a memoized row draws again only when its own jobs changed. Once per answer. */
export function keepRows(previous: readonly DashboardRow[], next: readonly DashboardRow[]): DashboardRow[] {
  if (previous.length === 0) return [...next];
  const held = new Map<string, DashboardRow>();
  for (let i = 0; i < previous.length; i += 1) {
    const row = previous[i]!;
    held.set(row.key, row);
  }
  const out: DashboardRow[] = [];
  for (let i = 0; i < next.length; i += 1) {
    const row = next[i]!;
    const old = held.get(row.key);
    out.push(old && sameRow(old, row) ? old : row);
  }
  return out;
}

function sameRow(a: DashboardRow, b: DashboardRow): boolean {
  if (
    a.name !== b.name ||
    a.workflow !== b.workflow ||
    a.state !== b.state ||
    a.matrix !== b.matrix ||
    a.jobs.length !== b.jobs.length
  ) {
    return false;
  }
  for (let i = 0; i < a.jobs.length; i += 1) {
    if (!sameJob(a.jobs[i]!, b.jobs[i]!)) return false;
  }
  return true;
}

function sameJob(a: DashboardJob, b: DashboardJob): boolean {
  if (a === b) return true;
  let aCount = 0;
  for (const key in a) {
    if (!Object.prototype.hasOwnProperty.call(a, key)) continue;
    aCount += 1;
    if (key === "failure") {
      if (a.failure?.step !== b.failure?.step || a.failure?.excerpt !== b.failure?.excerpt) return false;
    } else if (a[key as keyof DashboardJob] !== b[key as keyof DashboardJob]) {
      return false;
    }
  }
  let bCount = 0;
  for (const key in b) {
    if (Object.prototype.hasOwnProperty.call(b, key)) bCount += 1;
  }
  return aCount === bCount;
}

/** The dashboard's groups, in the order they draw. */
export type DashboardGroup = "failed" | "running" | "queued" | "passed";

/**
 * One item of the dashboard's windowed list: a group's title (the passed group's is its fold), or
 * one line of rows: a row with its failures under it alone, else up to `columns` rows side by side,
 * as the band's grid places them. `first` is the line's first row's place in its group (from 1),
 * `size` its group's row count (aria-posinset / aria-setsize). `gap`: the room between groups.
 */
export type DashboardItem =
  | { kind: "title"; key: string; group: Exclude<DashboardGroup, "passed">; gap: boolean }
  | { kind: "fold"; key: string; gap: boolean }
  | {
      kind: "line";
      key: string;
      group: DashboardGroup;
      rows: DashboardRow[];
      first: number;
      size: number;
      wide: boolean;
    };

/** The kinds of item whose heights differ, each sized by the first of its kind measured. */
export type DashboardSize = "title" | "title-gap" | "fold" | "fold-gap" | "line" | "failure";

export function itemSize(item: DashboardItem): DashboardSize {
  if (item.kind === "line") return item.wide ? "failure" : "line";
  return item.gap ? `${item.kind}-gap` : item.kind;
}

/** The dashboard as items, once per answer, fold or column count. */
export function dashboardItems(
  buckets: Record<DashboardGroup, readonly DashboardRow[]>,
  showPassed: boolean,
  columns: number,
): DashboardItem[] {
  const items: DashboardItem[] = [];
  const lines = (group: DashboardGroup, rows: readonly DashboardRow[]) => {
    let line: DashboardRow[] = [];
    let first = 1;
    const size = rows.length;
    const flush = () => {
      if (line.length === 0) return;
      items.push({ kind: "line", key: `line:${line[0]!.key}`, group, rows: line, first, size, wide: false });
      first += line.length;
      line = [];
    };
    for (const row of rows) {
      if (group === "failed" && wideRow(row)) {
        flush();
        items.push({ kind: "line", key: `line:${row.key}`, group, rows: [row], first, size, wide: true });
        first += 1;
        continue;
      }
      line.push(row);
      if (line.length >= columns) flush();
    }
    flush();
  };
  for (const group of ["failed", "running", "queued"] as const) {
    if (buckets[group].length === 0) continue;
    items.push({ kind: "title", key: `title:${group}`, group, gap: items.length > 0 });
    lines(group, buckets[group]);
  }
  if (buckets.passed.length > 0) {
    items.push({ kind: "fold", key: "fold:passed", gap: items.length > 0 });
    if (showPassed) lines("passed", buckets.passed);
  }
  return items;
}

/**
 * Seconds since `job` started (to its end when it ended), 0 when it has not. Only a running job counts
 * up to `now`: a finished job with no end time (a commit status such as `cmux-next/fast-gates`, which
 * GitHub dates only by when it was posted) has no known duration, 0. Counting it to `now` showed a
 * two-minute gate as "22m 57s" and growing in the panel (Leo, 2026-11-11: "how can "fast gates" be 23+
 * minutes and growing").
 */
export function elapsed(job: DashboardJob, now: number): number {
  const start = Date.parse(job.startedAt);
  if (!Number.isFinite(start)) return 0;
  const end = job.completedAt ? Date.parse(job.completedAt) : job.state === "running" ? now : start;
  return Math.max(0, ((Number.isFinite(end) ? end : start) - start) / 1000);
}

/** `seconds` as `1h 4m`, `4m 12s` or `12s`, each unit in `locale`'s narrow form. */
export function duration(seconds: number, locale?: string): string {
  const whole = Math.max(0, Math.round(seconds));
  const hours = Math.floor(whole / 3600);
  const minutes = Math.floor((whole % 3600) / 60);
  const unit = (value: number, name: "hour" | "minute" | "second") =>
    intl.NumberFormat(locale, { style: "unit", unit: name, unitDisplay: "narrow" }).format(value);
  if (hours) return `${unit(hours, "hour")} ${unit(minutes, "minute")}`;
  if (minutes) return `${unit(minutes, "minute")} ${unit(whole % 60, "second")}`;
  return unit(whole, "second");
}

/** One check of the pull request's rollup (the card's `checkList`). */
export interface RollupCheck {
  readonly name: string;
  readonly state: string;
  readonly url?: string;
  readonly onBase?: boolean;
}

/** `checks` with what only the rollup knows: a failed job that also fails on the base branch is
 * marked, and when the host's read was cut short, the rollup's failing and pending checks it lacks
 * are added, so a failure past the read's window still shows. A rollup check is matched to a job by
 * its link, never by name alone: two workflows (or a shard past the window) share one name. */
export function withRollup(checks: DashboardChecks, rollup: readonly RollupCheck[]): DashboardChecks {
  // Index `onBase` checks once (preserving exact `isCheck` semantics: bare check by name,
  // `/job/<id>` link by `job.id` when `job.id !== 0` else by `job.url`, other link by `job.url`).
  let onBaseNames: Set<string> | undefined;
  let onBaseIds: Set<number> | undefined;
  let onBaseUrlsZeroId: Set<string> | undefined;
  let onBaseUrlsAnyId: Set<string> | undefined;
  for (let i = 0; i < rollup.length; i += 1) {
    const check = rollup[i]!;
    if (!check.onBase) continue;
    if (!check.url) {
      (onBaseNames ??= new Set()).add(check.name);
      continue;
    }
    const id = JOB_URL_ID.exec(check.url)?.[1];
    if (id != null) {
      (onBaseIds ??= new Set()).add(Number(id));
      (onBaseUrlsZeroId ??= new Set()).add(check.url);
    } else {
      (onBaseUrlsAnyId ??= new Set()).add(check.url);
    }
  }
  const hasOnBase =
    onBaseNames !== undefined ||
    onBaseIds !== undefined ||
    onBaseUrlsZeroId !== undefined ||
    onBaseUrlsAnyId !== undefined;
  const jobs: DashboardJob[] = [];
  for (let i = 0; i < checks.jobs.length; i += 1) {
    const job = checks.jobs[i]!;
    let matched = false;
    if (hasOnBase && job.state === "failed") {
      if (onBaseNames?.has(job.name)) {
        matched = true;
      } else if (job.id !== 0 && onBaseIds?.has(job.id)) {
        matched = true;
      } else if (job.url !== undefined) {
        if (onBaseUrlsAnyId?.has(job.url) || (job.id === 0 && onBaseUrlsZeroId?.has(job.url))) {
          matched = true;
        }
      }
    }
    jobs.push(matched ? { ...job, onBase: true } : job);
  }
  if (checks.truncated) {
    const readNames = new Set<string>();
    const readNonZeroIds = new Set<number>();
    const readUrlsZeroId = new Set<string>();
    const readUrlsAll = new Set<string>();
    for (let i = 0; i < jobs.length; i += 1) {
      const job = jobs[i]!;
      readNames.add(job.name);
      if (job.id !== 0) readNonZeroIds.add(job.id);
      if (job.url !== undefined) {
        readUrlsAll.add(job.url);
        if (job.id === 0) readUrlsZeroId.add(job.url);
      }
    }
    for (let i = 0; i < rollup.length; i += 1) {
      const check = rollup[i]!;
      if (check.state !== "failed" && check.state !== "pending") continue;
      let exists: boolean;
      if (!check.url) {
        exists = readNames.has(check.name);
      } else {
        const id = JOB_URL_ID.exec(check.url)?.[1];
        exists =
          id != null ? readNonZeroIds.has(Number(id)) || readUrlsZeroId.has(check.url) : readUrlsAll.has(check.url);
      }
      if (exists) continue;
      jobs.push({
        id: 0,
        name: check.name,
        workflow: "",
        state: check.state === "failed" ? "failed" : "running",
        startedAt: "",
        completedAt: "",
        ...(check.url ? { url: check.url } : {}),
        ...(check.state === "failed" && check.onBase ? { onBase: true } : {}),
      });
    }
  }
  return { ...checks, jobs };
}

/** The Actions runs with a failed job: what Re-run failed reruns. */
export function failedRuns(jobs: readonly DashboardJob[]): number[] {
  const runs = new Set<number>();
  for (let i = 0; i < jobs.length; i += 1) {
    const job = jobs[i]!;
    if (job.state === "failed" && job.run != null) runs.add(job.run);
  }
  return [...runs];
}

/** Counts non-empty space-separated CSS grid track tokens without allocating a split array. */
export function countGridTracks(template: string): number {
  let count = 0;
  let inToken = false;
  for (let i = 0; i < template.length; i += 1) {
    if (template.charCodeAt(i) === 32) {
      inToken = false;
    } else if (!inToken) {
      inToken = true;
      count += 1;
    }
  }
  return count > 0 ? count : 1;
}

function sortedHas(sorted: readonly number[], value: number): boolean {
  const len = sorted.length;
  if (len === 0) return false;
  const first = sorted[0]!;
  const last = sorted[len - 1]!;
  if (value < first || value > last) return false;
  // Fast O(1) check when `near` is a contiguous range (defaultRangeExtractor).
  if (last - first === len - 1) return true;
  let lo = 0;
  let hi = len - 1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    const midVal = sorted[mid]!;
    if (midVal === value) return true;
    if (midVal < value) lo = mid + 1;
    else hi = mid - 1;
  }
  return false;
}

/** Merges a handful of held tab-stop indices into the sorted `near` window without rebuilding or sorting `near`. */
export function mergeHeldIndices(near: number[], held: readonly number[], count: number): number[] {
  let far: number[] | null = null;
  for (let i = 0; i < held.length; i += 1) {
    const index = held[i]!;
    if (index < 0 || index >= count || sortedHas(near, index)) continue;
    if (far === null) {
      far = [index];
    } else {
      let dup = false;
      let insertAt = far.length;
      for (let j = 0; j < far.length; j += 1) {
        const cur = far[j]!;
        if (cur === index) {
          dup = true;
          break;
        }
        if (cur > index) {
          insertAt = j;
          break;
        }
      }
      if (!dup) far.splice(insertAt, 0, index);
    }
  }
  if (far === null) return near;
  const out: number[] = [];
  let i = 0;
  let j = 0;
  while (i < near.length && j < far.length) {
    const a = near[i]!;
    const b = far[j]!;
    if (a < b) {
      out.push(a);
      i += 1;
    } else {
      out.push(b);
      j += 1;
    }
  }
  while (i < near.length) out.push(near[i++]!);
  while (j < far.length) out.push(far[j++]!);
  return out;
}
