// Team (History > Team, behind the `team-audit` experiment): the team's agent spend from the turns
// teammates share, summed by cmux-platform (`GET /v1/usage/audit`) and read through this Mac's
// acpmux with its cmux sign-in (`_acpmux/team_audit`). A team admin sees every teammate; anyone
// else their own turns. Counts and times only; a cost is shown as time (agent and machine time).
import { intl } from "../../../ui/intl";
import {
  USAGE_EXPORT_GROUPS,
  USAGE_PRIVACY_LEVELS,
  type UsageExportMeasures,
  type UsageExportTotals,
  type UsageGroup,
  type UsagePrivacy,
} from "./usageExport";

/// Whole UTC days ending today: the platform sums by day.
export const TEAM_AUDIT_RANGES = ["7d", "30d", "90d"] as const;
export type TeamAuditRange = (typeof TEAM_AUDIT_RANGES)[number];
const RANGE_DAYS: Record<TeamAuditRange, number> = { "7d": 7, "30d": 30, "90d": 90 };

export const TEAM_AUDIT_GROUPS = ["person", "repo", "model", "harness", "machine", "day"] as const;
export type TeamAuditGroup = (typeof TEAM_AUDIT_GROUPS)[number];

const VALID_GROUP_SET: ReadonlySet<unknown> = new Set<string>([...TEAM_AUDIT_GROUPS, ...USAGE_EXPORT_GROUPS]);
const VALID_PRIVACY_SET: ReadonlySet<unknown> = new Set<string>(USAGE_PRIVACY_LEVELS);
const HIT_RATE_OPTIONS: Intl.NumberFormatOptions = { style: "percent", maximumFractionDigits: 0 };
const DAY_LABEL_OPTIONS: Intl.DateTimeFormatOptions = {
  month: "short",
  day: "numeric",
  weekday: "short",
  timeZone: "UTC",
};
const DAY_LABEL_CACHE_LIMIT = 512;
const DAY_LABEL_CACHE_EPOCH_MS = 60_000;
const dayLabelCache = new Map<string, string>();
let dayLabelCacheEpoch = 0;

/// The platform's key for turns from a client that does not send the field a grouping reads.
export const TEAM_AUDIT_NONE = "none";

export type TeamAuditTotals = UsageExportMeasures & {
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheWriteTokens: number;
  /// Cache reads over all input, 0 to 1; null with no input.
  cacheHitRate: number | null;
  turns: number;
  toolCalls: number;
  wallMs: number;
  sessions: number;
  /// Cloud machine running time, where the platform joins it (person and day rows, the totals).
  machineMs?: number;
};

export type TeamAuditRow = TeamAuditTotals & { key: string; label?: string };

export type TeamAuditReply = {
  scope: "team" | "self";
  range: { since: string; until: string };
  /// An audit's grouping, or an export's (usageExport.ts).
  groupBy: UsageGroup;
  totals: TeamAuditTotals & UsageExportTotals;
  rows: TeamAuditRow[];
  /// The team's privacy level, with an export answer only.
  privacy?: UsagePrivacy;
};

/// What one read answered: the audit, or why there is none.
export type TeamAuditAnswer =
  | { kind: "ready"; reply: TeamAuditReply }
  | { kind: "signedOut" }
  | { kind: "off" }
  | { kind: "notShared" }
  | { kind: "failed"; message?: string };

/// What a CSV download answered.
export type TeamAuditSaved = { kind: "saved"; path: string } | Exclude<TeamAuditAnswer, { kind: "ready" }>;

const DAY_MS = 86_400_000;
const utcDay = (ms: number) => new Date(ms).toISOString().slice(0, 10);

function hasOwnKeys(record: Record<string, string>): boolean {
  for (const key in record) {
    if (Object.hasOwn(record, key)) return true;
  }
  return false;
}

/// The read for `range` ending today (UTC) grouped by `group`; `csv` asks for the file instead. A
/// drill-down's slice goes as `where` (an export read only: usageExport.ts).
export function teamAuditParams(
  range: TeamAuditRange,
  group: UsageGroup,
  now: number,
  format: "json" | "csv" = "json",
  where?: Record<string, string>,
): Record<string, unknown> {
  const params: Record<string, unknown> = {
    since: utcDay(now - (RANGE_DAYS[range] - 1) * DAY_MS),
    until: utcDay(now),
    groupBy: group,
    format,
  };
  if (where && hasOwnKeys(where)) params.where = where;
  return params;
}

const record = (value: unknown) =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
const num = (value: unknown) => (typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : 0);
const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);

/// The export's optional measures (usageExport.ts), each kept only when it is a real count.
const EXPORT_MEASURES = [
  "agentMinutes",
  "ciMinutes",
  "prsLanded",
  "vmVcpuSeconds",
  "vmGibSeconds",
  "costAsTimeMinutes",
  "foldedPeople",
  "minutesPerPr",
] as const;

function applyExportMeasures(target: TeamAuditTotals & UsageExportTotals, body: Record<string, unknown>): void {
  for (let i = 0; i < EXPORT_MEASURES.length; i += 1) {
    const name = EXPORT_MEASURES[i]!;
    const value = body[name];
    if (typeof value === "number" && Number.isFinite(value) && value >= 0) target[name] = value;
  }
  if (body.outlier === true) target.outlier = true;
}

function readTotals(value: unknown): TeamAuditTotals & UsageExportTotals {
  const body = record(value);
  if (!body) {
    return {
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      cacheWriteTokens: 0,
      cacheHitRate: null,
      turns: 0,
      toolCalls: 0,
      wallMs: 0,
      sessions: 0,
    };
  }
  const rate = body.cacheHitRate;
  const out: TeamAuditTotals & UsageExportTotals = {
    inputTokens: num(body.inputTokens),
    outputTokens: num(body.outputTokens),
    cacheReadTokens: num(body.cacheReadTokens),
    cacheWriteTokens: num(body.cacheWriteTokens),
    cacheHitRate: typeof rate === "number" && Number.isFinite(rate) && rate >= 0 && rate <= 1 ? rate : null,
    turns: num(body.turns),
    toolCalls: num(body.toolCalls),
    wallMs: num(body.wallMs),
    sessions: num(body.sessions),
  };
  if (typeof body.machineMs === "number" && Number.isFinite(body.machineMs) && body.machineMs >= 0) {
    out.machineMs = body.machineMs;
  }
  applyExportMeasures(out, body);
  return out;
}

function readRow(body: Record<string, unknown>, key: string, label: string | undefined): TeamAuditRow {
  const rate = body.cacheHitRate;
  const out: TeamAuditRow & UsageExportTotals = {
    inputTokens: num(body.inputTokens),
    outputTokens: num(body.outputTokens),
    cacheReadTokens: num(body.cacheReadTokens),
    cacheWriteTokens: num(body.cacheWriteTokens),
    cacheHitRate: typeof rate === "number" && Number.isFinite(rate) && rate >= 0 && rate <= 1 ? rate : null,
    turns: num(body.turns),
    toolCalls: num(body.toolCalls),
    wallMs: num(body.wallMs),
    sessions: num(body.sessions),
    key,
  };
  if (typeof body.machineMs === "number" && Number.isFinite(body.machineMs) && body.machineMs >= 0) {
    out.machineMs = body.machineMs;
  }
  applyExportMeasures(out, body);
  if (label) out.label = label;
  return out;
}

function readStatus(body: Record<string, unknown>): Exclude<TeamAuditAnswer, { kind: "ready" }> {
  switch (body.status) {
    case "signedOut":
      return { kind: "signedOut" };
    case "off":
      return { kind: "off" };
    case "notShared":
      return { kind: "notShared" };
    default: {
      const message = text(body.message);
      return message ? { kind: "failed", message } : { kind: "failed" };
    }
  }
}

/// acpmux's answer, read defensively: anything but `ok` with an audit is one of the reasons.
export function readTeamAudit(value: unknown): TeamAuditAnswer {
  const body = record(value);
  const audit = body ? record(body.audit) : undefined;
  if (!body || body.status !== "ok" || !audit) return readStatus(body ?? {});
  const range = record(audit.range);
  const groupBy = VALID_GROUP_SET.has(audit.groupBy) ? (audit.groupBy as UsageGroup) : "person";
  const privacy = VALID_PRIVACY_SET.has(audit.privacy) ? (audit.privacy as UsagePrivacy) : undefined;
  const rows: TeamAuditRow[] = [];
  if (Array.isArray(audit.rows)) {
    for (let i = 0; i < audit.rows.length; i += 1) {
      const row = record(audit.rows[i]);
      if (!row) continue;
      const key = text(row.key);
      if (!key) continue;
      rows.push(readRow(row, key, text(row.label)));
    }
  }
  const reply: TeamAuditReply = {
    scope: audit.scope === "team" ? "team" : "self",
    range: { since: range ? (text(range.since) ?? "") : "", until: range ? (text(range.until) ?? "") : "" },
    groupBy,
    totals: readTotals(audit.totals),
    rows,
  };
  if (privacy) reply.privacy = privacy;
  return { kind: "ready", reply };
}

/// A CSV download's answer: the file's path, or why none was written.
export function readTeamAuditSaved(value: unknown): TeamAuditSaved {
  const body = record(value) ?? {};
  const path = text(body.path);
  return body.status === "saved" && path ? { kind: "saved", path } : readStatus(body);
}

/// Tokens in, as History > Costs counts them: uncached input plus cache writes, never cache reads.
export const auditTokensIn = (totals: TeamAuditTotals) => totals.inputTokens + totals.cacheWriteTokens;

/// A hit rate as a whole percent in the page's language; a dash when there was no input.
export function formatHitRate(rate: number | null, locale?: string): string {
  if (rate === null) return "–";
  return intl.NumberFormat(locale, HIT_RATE_OPTIONS).format(rate);
}

function isIsoDayKey(key: string): boolean {
  if (key.length !== 10 || key.charCodeAt(4) !== 45 || key.charCodeAt(7) !== 45) return false;
  for (let i = 0; i < 10; i += 1) {
    if (i === 4 || i === 7) continue;
    const c = key.charCodeAt(i);
    if (c < 48 || c > 57) return false;
  }
  return true;
}

function parseIsoDayNoonUtc(key: string): number {
  const year =
    (key.charCodeAt(0) - 48) * 1000 +
    (key.charCodeAt(1) - 48) * 100 +
    (key.charCodeAt(2) - 48) * 10 +
    (key.charCodeAt(3) - 48);
  const month = (key.charCodeAt(5) - 48) * 10 + (key.charCodeAt(6) - 48);
  const day = (key.charCodeAt(8) - 48) * 10 + (key.charCodeAt(9) - 48);
  if (month < 1 || month > 12 || day < 1 || day > 31) return Date.parse(`${key}T12:00:00Z`);
  const ms = Date.UTC(year, month - 1, day, 12);
  // Guard against calendar rollovers like 2026-02-31 where Date.parse returns NaN.
  if (day > 28) {
    const check = new Date(ms);
    if (check.getUTCMonth() !== month - 1 || check.getUTCDate() !== day) return Date.parse(`${key}T12:00:00Z`);
  }
  return ms;
}

/// What a row's key reads as: a day as a date, a machine that is the person's own as its label, the
/// platform's `none` as `none` (localized by the screen), anything else as the key.
export function auditRowLabel(group: UsageGroup, row: TeamAuditRow, locale?: string): string {
  if (group === "day" && isIsoDayKey(row.key)) {
    const now = Date.now();
    if (now - dayLabelCacheEpoch >= DAY_LABEL_CACHE_EPOCH_MS || dayLabelCache.size >= DAY_LABEL_CACHE_LIMIT) {
      if (dayLabelCache.size > 0) dayLabelCache.clear();
      dayLabelCacheEpoch = now;
    }
    const cacheKey = `${locale ?? ""}\u0000${row.key}`;
    const cached = dayLabelCache.get(cacheKey);
    if (cached !== undefined) return cached;
    const formatted = intl.DateTimeFormat(locale, DAY_LABEL_OPTIONS).format(parseIsoDayNoonUtc(row.key));
    dayLabelCache.set(cacheKey, formatted);
    return formatted;
  }
  return row.label ?? row.key;
}

/// Whether the reply has anything to show: a row with turns or machine time.
export function auditHasRows(reply: TeamAuditReply): boolean {
  const rows = reply.rows;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.turns > 0 || (row.machineMs ?? 0) > 0) return true;
  }
  return false;
}

/// Whether any row carries machine time, so the column is shown.
export function auditHasMachineTime(reply: TeamAuditReply): boolean {
  if (reply.totals.machineMs !== undefined) return true;
  const rows = reply.rows;
  for (let i = 0; i < rows.length; i += 1) {
    if (rows[i]!.machineMs !== undefined) return true;
  }
  return false;
}
