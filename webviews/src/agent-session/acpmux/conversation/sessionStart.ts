// What a Claude Code chat runs on (acpmux's `session_info_update`, from Claude Code's system/init
// line on every turn): its version and model, the route it reaches Claude through, and its folder.
// Session Info's Environment and the /status card hold them; the transcript draws a line only
// where a turn's model or route changes from the turn before (Leo, 2026-11-05: "why does it even
// show that ... like we know what it is ... giving tmi").
import type { Translate } from "../i18n";
import type { AcpmuxSessionStart } from "../model";
import { modelIdName } from "../defaultChoice";

/// sr2's harness (`~/.config/cmux/harnesses/claude-sr2.toml`).
export const SR2_HARNESS = "claude-sr2";

/// Which way the chat reaches Claude: sr2's gateway, or the person's own Claude Code setup (their
/// `claude` and its settings).
export type ClaudeRoute = "sr2" | "own";

export function routeOf(harness: string | undefined): ClaudeRoute {
  if (harness === SR2_HARNESS) return "sr2";
  return "own";
}

/// A session start from a `session_info_update`, or nil when it is not Claude Code's
/// (`_meta.claude.version` names it; Codex's carry `_meta.codex`).
export function sessionStartOf(
  update: Record<string, any> | undefined,
  context: { harness?: unknown; cwd?: unknown },
): AcpmuxSessionStart | undefined {
  const claude = update?._meta?.claude;
  if (!claude || typeof claude.version !== "string" || !claude.version) return undefined;
  const start: AcpmuxSessionStart = {
    agent: "claude",
    version: claude.version,
  };
  if (typeof claude.model === "string" && claude.model) start.model = claude.model;
  if (typeof context.harness === "string" && context.harness) start.harness = context.harness;
  if (typeof context.cwd === "string" && context.cwd) start.cwd = context.cwd;
  return start;
}

export function sameSessionStart(a: AcpmuxSessionStart | undefined, b: AcpmuxSessionStart): boolean {
  return (
    a !== undefined && a.version === b.version && a.model === b.model && a.harness === b.harness && a.cwd === b.cwd
  );
}

/// Whether two init lines run the chat on the same model and route: a new version or folder alone
/// tells the reader nothing in the transcript (Session Info keeps them).
export function sameRun(a: AcpmuxSessionStart, b: AcpmuxSessionStart): boolean {
  return a.model === b.model && routeOf(a.harness) === routeOf(b.harness);
}

/// Where a chat's init lines change its model or route, in seq order: the first line, then each one
/// that differs from the line before it. Inserting a line (live, or from an older page that lands
/// later) keeps that true, so the list stays as short as the chat's changes.
export type RunChange = { seq: number; at: number; start: AcpmuxSessionStart };

export function insertRunChange(changes: RunChange[], change: RunChange): boolean {
  const len = changes.length;
  if (len === 0) {
    changes.push(change);
    return true;
  }
  const last = changes[len - 1]!;
  if (last.seq < change.seq) {
    if (sameRun(last.start, change.start)) return false;
    changes.push(change);
    return true;
  }
  let at: number;
  if (len >= 16) {
    let lo = 0;
    let hi = len;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      if (changes[mid]!.seq > change.seq) hi = mid;
      else lo = mid + 1;
    }
    at = lo;
  } else {
    at = len;
    while (at > 0 && changes[at - 1]!.seq > change.seq) at -= 1;
  }
  const before = changes[at - 1];
  if (before?.seq === change.seq) {
    if (sameSessionStart(before.start, change.start)) return false;
    changes[at - 1] = change;
    return true;
  }
  // The same run as the line before: nothing changed here. A point's facts are those of the line
  // that started its run; what the chat runs on now is the newest line (direct.ts `latestStart`).
  if (before && sameRun(before.start, change.start)) return false;
  changes.splice(at, 0, change);
  // The next change point may now be the same run as this line: it is no change any more.
  const after = changes[at + 1];
  if (after && sameRun(after.start, change.start)) changes.splice(at + 1, 1);
  return true;
}

/// A start's short line ("Claude Code · Opus 5.5 · sr2") and its whole facts (version, model id,
/// route, folder), as the transcript's change line and Session Info both say them.
export function sessionStartLabels(start: AcpmuxSessionStart, t: Translate): { short: string; facts: string } {
  const route = routeOf(start.harness);
  let short = t("sessionStart.agent");
  if (start.model) {
    const modelName = modelIdName(start.model, t);
    if (modelName) short = short ? `${short} · ${modelName}` : modelName;
  }
  if (route === "sr2") {
    const routeShort = t("sessionStart.routeShort.sr2");
    if (routeShort) short = short ? `${short} · ${routeShort}` : routeShort;
  }

  let facts = t("sessionStart.claudeCode", { version: start.version });
  if (start.model) facts = facts ? `${facts} · ${start.model}` : start.model;
  const routeFact = route === "sr2" ? t("sessionStart.route.sr2") : t("sessionStart.route.own");
  if (routeFact) facts = facts ? `${facts} · ${routeFact}` : routeFact;
  if (start.cwd) {
    const home = foldHome(start.cwd);
    if (home) facts = facts ? `${facts} · ${home}` : home;
  }
  return { short, facts };
}

/// /Users/me/x -> ~/x, /home/me/x -> ~/x; anything else as is.
export function foldHome(cwd: string): string {
  const len = cwd.length;
  let i = 0;
  while (i < len && cwd.charCodeAt(i) === 47 /* / */) i += 1;
  let rootEnd: number;
  if (
    i + 5 < len &&
    cwd.charCodeAt(i) === 85 /* U */ &&
    cwd.charCodeAt(i + 1) === 115 /* s */ &&
    cwd.charCodeAt(i + 2) === 101 /* e */ &&
    cwd.charCodeAt(i + 3) === 114 /* r */ &&
    cwd.charCodeAt(i + 4) === 115 /* s */ &&
    cwd.charCodeAt(i + 5) === 47 /* / */
  ) {
    rootEnd = i + 5;
  } else if (
    i + 4 < len &&
    cwd.charCodeAt(i) === 104 /* h */ &&
    cwd.charCodeAt(i + 1) === 111 /* o */ &&
    cwd.charCodeAt(i + 2) === 109 /* m */ &&
    cwd.charCodeAt(i + 3) === 101 /* e */ &&
    cwd.charCodeAt(i + 4) === 47 /* / */
  ) {
    rootEnd = i + 4;
  } else {
    return cwd;
  }
  let userStart = rootEnd + 1;
  while (userStart < len && cwd.charCodeAt(userStart) === 47) userStart += 1;
  if (userStart >= len) return cwd;
  let userEnd = userStart;
  while (userEnd < len && cwd.charCodeAt(userEnd) !== 47) userEnd += 1;
  let restStart = userEnd;
  while (restStart < len && cwd.charCodeAt(restStart) === 47) restStart += 1;
  if (restStart >= len) return "~";
  let end = len;
  while (end > restStart && cwd.charCodeAt(end - 1) === 47) end -= 1;
  const dbl = cwd.indexOf("//", restStart);
  if (dbl < 0 || dbl >= end) return `~/${cwd.slice(restStart, end)}`;
  let out = "~";
  let segStart = restStart;
  while (segStart < end) {
    const slash = cwd.indexOf("/", segStart);
    const segEnd = slash < 0 || slash > end ? end : slash;
    if (segEnd > segStart) out += `/${cwd.slice(segStart, segEnd)}`;
    segStart = segEnd + 1;
    while (segStart < end && cwd.charCodeAt(segStart) === 47) segStart += 1;
  }
  return out;
}
