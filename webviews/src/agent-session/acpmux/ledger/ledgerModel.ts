// Costs (ledger/LedgerScreen.tsx): what agents spent on this machine, from acpmux's `_acpmux/ledger`
// (an index folded at each turn, so a read never scans a log). One totals strip, a range, a
// group-by, and rows ranked by cost with a bar each. Every cost says where it came from: the agent
// reported it, it was priced from acpmux's price table (whose version the page shows), or no price
// was known for the model. Beside the cost: what cache reads saved and how much of the input they
// were, and a CSV of the rows shown, for an audit or a spreadsheet. Save writes the same range and
// grouping to a file, as that CSV or as JSON (`ledgerJson`), every row the read returned.
import { intl } from "../../../ui/intl";

export const LEDGER_RANGES = ["24h", "7d", "30d", "all"] as const;
export type LedgerRange = (typeof LEDGER_RANGES)[number];

/// What rows group by: a session each, or one of acpmux's rollups. There is no machine grouping:
/// this ledger is one machine's (acpmux never forwards `_acpmux/ledger` to a peer), so `person` is
/// this machine's login and name (`user@machine`) and machines group in a team view.
/// `account`: the sign-in a chat ran on (its Claude profile or preset), so spend on an API key and
/// on a subscription read apart.
export const LEDGER_GROUPS = [
  "session",
  "workspace",
  "repo",
  "pr",
  "day",
  "person",
  "vendor",
  "model",
  "account",
] as const;
export type LedgerGroup = (typeof LEDGER_GROUPS)[number];
export type LedgerRollupDim = Exclude<LedgerGroup, "session">;

const HOUR_MS = 3_600_000;
const DAY_MS = 24 * HOUR_MS;
const RANGE_MS: Record<LedgerRange, number | undefined> = {
  "24h": DAY_MS,
  "7d": 7 * DAY_MS,
  "30d": 30 * DAY_MS,
  all: undefined,
};

/// How many session rows one read asks for (acpmux's own default).
export const LEDGER_ROW_LIMIT = 200;
/// How many Save asks for: acpmux's most, so a file holds every session of a busy month.
export const LEDGER_EXPORT_LIMIT = 5000;

export type LedgerTotals = {
  costUsd: number;
  harnessCostUsd: number;
  tableCostUsd: number;
  unpricedTurns: number;
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheWriteTokens: number;
  /// Of `cacheWriteTokens`, the hour-long writes (priced at their own tier); 0 from an older acpmux.
  cacheWrite1hTokens: number;
  /// What cache reads saved against the input price, at acpmux's price table.
  cacheSavedUsd: number;
  turns: number;
  toolCalls: number;
  wallMs: number;
  sessions: number;
};

/// Tokens in: what the agent sent that was not a cache read (uncached input plus cache writes).
/// Cache reads are the same context sent again; counted in, a long chat's input reads as many
/// times what it is.
export const tokensIn = (totals: LedgerTotals) => totals.inputTokens + totals.cacheWriteTokens;

/// The share of all input, 0 to 1, that was read from cache; undefined with no input at all.
export function cacheShare(totals: LedgerTotals): number | undefined {
  const all = totals.inputTokens + totals.cacheReadTokens + totals.cacheWriteTokens;
  return all > 0 ? totals.cacheReadTokens / all : undefined;
}

export type LedgerSession = LedgerTotals & {
  sessionId: string;
  title: string;
  harness?: string;
  vendor?: string;
  models: string[];
  workspaceId?: string;
  repo?: string;
  branch?: string;
  pullRequests: string[];
  person?: string;
  account?: string;
  createdAt?: number;
  lastAt?: number;
};

export type LedgerRollup = LedgerTotals & { key: string; label?: string };

export type LedgerReply = {
  priceTable?: { version: string; currency: string };
  range: { since?: number; until?: number };
  totals: LedgerTotals;
  rows: LedgerSession[];
  rollups: Partial<Record<LedgerRollupDim, LedgerRollup[]>>;
};

const ROLLUP_GROUPS: readonly LedgerRollupDim[] = LEDGER_GROUPS.filter(
  (group): group is LedgerRollupDim => group !== "session",
);

/// The read for `range` ending `now`: every rollup the page offers, in one request.
export function ledgerParams(
  range: LedgerRange,
  now: number,
  limit: number = LEDGER_ROW_LIMIT,
): Record<string, unknown> {
  const span = RANGE_MS[range];
  // All time starts at 0: acpmux reads a missing `since` as its default window, not as no start.
  return {
    since: span !== undefined ? now - span : 0,
    until: now,
    limit,
    groupBy: ROLLUP_GROUPS.slice(),
  };
}

const record = (value: unknown) =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
const num = (value: unknown) => (typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : 0);
const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);

function readTotals(value: unknown): LedgerTotals {
  const body = record(value) ?? {};
  return {
    costUsd: num(body.costUsd),
    harnessCostUsd: num(body.harnessCostUsd),
    tableCostUsd: num(body.tableCostUsd),
    unpricedTurns: num(body.unpricedTurns),
    inputTokens: num(body.inputTokens),
    outputTokens: num(body.outputTokens),
    cacheReadTokens: num(body.cacheReadTokens),
    cacheWriteTokens: num(body.cacheWriteTokens),
    cacheWrite1hTokens: num(body.cacheWrite1hTokens),
    cacheSavedUsd: num(body.cacheSavedUsd),
    turns: num(body.turns),
    toolCalls: num(body.toolCalls),
    wallMs: num(body.wallMs),
    sessions: num(body.sessions),
  };
}

function strings(value: unknown): string[] {
  if (!Array.isArray(value) || value.length === 0) return [];
  const out: string[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const each = value[i];
    if (typeof each === "string" && each.length > 0) out.push(each);
  }
  return out;
}

/// Reads acpmux's answer; a malformed row is dropped, a missing number reads as zero.
export function readLedger(value: unknown): LedgerReply {
  const body = record(value);
  const table = record(body?.priceTable);
  const rangeObj = record(body?.range);
  const rows: LedgerSession[] = [];
  const rawRows = body?.rows;
  if (Array.isArray(rawRows)) {
    for (let i = 0; i < rawRows.length; i += 1) {
      const row = record(rawRows[i]);
      const sessionId = text(row?.sessionId);
      if (!row || !sessionId) continue;
      const entry: LedgerSession = {
        ...readTotals(row),
        sessionId,
        title: text(row.title) ?? sessionId,
        models: strings(row.models),
        pullRequests: strings(row.pullRequests),
      };
      const harness = text(row.harness);
      if (harness) entry.harness = harness;
      const vendor = text(row.vendor);
      if (vendor) entry.vendor = vendor;
      const workspaceId = text(row.workspaceId);
      if (workspaceId) entry.workspaceId = workspaceId;
      const repo = text(row.repo);
      if (repo) entry.repo = repo;
      const branch = text(row.branch);
      if (branch) entry.branch = branch;
      const person = text(row.person);
      if (person) entry.person = person;
      const account = text(row.account);
      if (account) entry.account = account;
      if (typeof row.createdAt === "number") entry.createdAt = row.createdAt;
      if (typeof row.lastAt === "number") entry.lastAt = row.lastAt;
      rows.push(entry);
    }
  }
  const rollups: LedgerReply["rollups"] = {};
  const rawRollups = record(body?.rollups);
  if (rawRollups) {
    for (let d = 0; d < ROLLUP_GROUPS.length; d += 1) {
      const dim = ROLLUP_GROUPS[d]!;
      const list = rawRollups[dim];
      if (!Array.isArray(list)) continue;
      const parsed: LedgerRollup[] = [];
      for (let i = 0; i < list.length; i += 1) {
        const rollup = record(list[i]);
        const key = typeof rollup?.key === "string" ? rollup.key : undefined;
        if (!rollup || key === undefined) continue;
        const entry: LedgerRollup = { ...readTotals(rollup), key };
        const label = text(rollup.label);
        if (label) entry.label = label;
        parsed.push(entry);
      }
      rollups[dim] = parsed;
    }
  }
  const range: LedgerReply["range"] = {};
  if (rangeObj) {
    if (typeof rangeObj.since === "number") range.since = rangeObj.since;
    if (typeof rangeObj.until === "number") range.until = rangeObj.until;
  }
  const reply: LedgerReply = {
    range,
    totals: readTotals(body?.totals),
    rows,
    rollups,
  };
  const tableVersion = text(table?.version);
  if (tableVersion) {
    reply.priceTable = { version: tableVersion, currency: text(table?.currency) ?? "USD" };
  }
  return reply;
}

/// Where a row's cost came from: all reported by the agent, all priced from the table, none
/// priced (no price known for its model), or a mix. `unpriced` alongside a cost says some turns
/// had no price, so the cost is a floor.
export type CostSource = "harness" | "table" | "mixed" | "unpriced" | "none";

export function costSource(
  totals: Pick<LedgerTotals, "harnessCostUsd" | "tableCostUsd" | "unpricedTurns" | "turns">,
): CostSource {
  const reported = totals.harnessCostUsd > 0;
  const priced = totals.tableCostUsd > 0;
  if (reported && priced) return "mixed";
  if (reported) return totals.unpricedTurns > 0 ? "mixed" : "harness";
  if (priced) return totals.unpricedTurns > 0 ? "mixed" : "table";
  return totals.unpricedTurns > 0 ? "unpriced" : "none";
}

/// One drawn row: a session, or one group of a rollup.
export type LedgerLine = {
  key: string;
  label: string;
  /// The line under the label: a session's repo and branch, its models.
  detail?: string;
  totals: LedgerTotals;
  /// This row's cost over the largest row's, 0 to 1: the bar's length.
  share: number;
  source: CostSource;
  /// A session row jumps to its chat.
  sessionId?: string;
};

/// The rows for `group`, most expensive first (ties by turns, then label). A rollup acpmux did not
/// send (an older daemon) is an empty list.
function compareLedgerLines(a: LedgerLine, b: LedgerLine): number {
  return (
    b.totals.costUsd - a.totals.costUsd ||
    b.totals.turns - a.totals.turns ||
    (a.label < b.label ? -1 : a.label > b.label ? 1 : 0)
  );
}

export function ledgerLines(reply: LedgerReply, group: LedgerGroup): LedgerLine[] {
  const lines: LedgerLine[] = [];
  if (group === "session") {
    const src = reply.rows;
    for (let i = 0; i < src.length; i += 1) {
      const row = src[i]!;
      const line: LedgerLine = {
        key: row.sessionId,
        label: row.title,
        totals: row,
        share: 0,
        source: costSource(row),
        sessionId: row.sessionId,
      };
      const detail = sessionDetail(row);
      if (detail) line.detail = detail;
      lines.push(line);
    }
  } else {
    const src = reply.rollups[group];
    if (src) {
      for (let i = 0; i < src.length; i += 1) {
        const rollup = src[i]!;
        lines.push({
          key: rollup.key,
          label: rollup.label ?? rollup.key,
          totals: rollup,
          share: 0,
          source: costSource(rollup),
        });
      }
    }
  }
  lines.sort(compareLedgerLines);
  const top = lines[0]?.totals.costUsd ?? 0;
  if (top > 0) {
    for (let i = 0; i < lines.length; i += 1) {
      const line = lines[i]!;
      const ratio = line.totals.costUsd / top;
      line.share = ratio > 1 ? 1 : ratio;
    }
  }
  return lines;
}

function sessionDetail(row: LedgerSession): string | undefined {
  const loc = row.repo && row.branch ? `${row.repo} · ${row.branch}` : (row.repo ?? row.branch);
  const models = row.models.length > 0 ? row.models.join(", ") : "";
  if (loc && models) return `${loc} · ${models}`;
  return loc || models || undefined;
}

/// Money, in the page's language: cents always, and a positive amount under a cent says so
/// instead of reading as nothing.
export function formatCost(usd: number, locale?: string): string {
  const format = intl.NumberFormat(locale, {
    style: "currency",
    currency: "USD",
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  });
  if (usd > 0 && usd < 0.005) return `<${format.format(0.01)}`;
  return format.format(usd);
}

/// A token or call count, short (1.2K, 3.4M).
export function formatCount(n: number, locale?: string): string {
  return intl.NumberFormat(locale, { notation: "compact", maximumFractionDigits: 1 }).format(n);
}

/// Agent time as hours and minutes, in the page's language.
export function formatDuration(ms: number, locale?: string): string {
  const minutes = Math.round(ms / 60_000);
  const hours = Math.floor(minutes / 60);
  const unit = (value: number, kind: "hour" | "minute") =>
    intl.NumberFormat(locale, { style: "unit", unit: kind, unitDisplay: "narrow" }).format(value);
  if (hours === 0) return unit(minutes, "minute");
  const rest = minutes % 60;
  return rest === 0 ? unit(hours, "hour") : `${unit(hours, "hour")} ${unit(rest, "minute")}`;
}

/// A `day` rollup's key (`YYYY-MM-DD`) as a date in the page's language; any other key as it is.
const DAY_KEY_RE = /^\d{4}-\d{2}-\d{2}$/;

export function groupLabel(group: LedgerGroup, line: LedgerLine, locale?: string): string {
  if (group !== "day" || !DAY_KEY_RE.test(line.key)) return line.label;
  const date = new Date(`${line.key}T12:00:00Z`);
  return intl
    .DateTimeFormat(locale, { month: "short", day: "numeric", weekday: "short", timeZone: "UTC" })
    .format(date);
}

/// The CSV columns after the group and its label, as acpmux names them (`acpmux ledger --csv`).
const CSV_FIELDS = [
  "costUsd",
  "harnessCostUsd",
  "tableCostUsd",
  "unpricedTurns",
  "inputTokens",
  "outputTokens",
  "cacheReadTokens",
  "cacheWriteTokens",
  "cacheWrite1hTokens",
  "cacheSavedUsd",
  "turns",
  "toolCalls",
  "wallMs",
  "sessions",
] as const satisfies readonly (keyof LedgerTotals)[];

/// A CSV field: one line with no tab (a paste splits cells on both, and a split cell would dodge
/// the next rule), never read by a spreadsheet as a formula (a leading `=`, `+`, `-` or `@` gets a
/// `'`), and quoted when it holds a comma or quote.
const CSV_FLAT_RE = /[\t\r\n]/g;
const CSV_FORMULA_RE = /^[=+\-@]/;
const CSV_QUOTE_RE = /[",]/;
const CSV_FIELDS_HEADER = CSV_FIELDS.join(",");

function csvField(value: string): string {
  const flat = value.replace(CSV_FLAT_RE, " ");
  const safe = CSV_FORMULA_RE.test(flat) ? `'${flat}` : flat;
  return CSV_QUOTE_RE.test(safe) ? `"${safe.replaceAll('"', '""')}"` : safe;
}

/// The rows `group` shows as CSV with a header, in the order they show: a session row adds its
/// harness, repository, branch and models.
export function ledgerCsv(reply: LedgerReply, group: LedgerGroup): string {
  const session = group === "session";
  const header = session
    ? `${group},label,harness,repo,branch,models,${CSV_FIELDS_HEADER}`
    : `${group},label,${CSV_FIELDS_HEADER}`;
  let rowsById: Map<string, LedgerSession> | undefined;
  if (session) {
    rowsById = new Map();
    for (let i = 0; i < reply.rows.length; i += 1) {
      const row = reply.rows[i]!;
      rowsById.set(row.sessionId, row);
    }
  }
  const ranked = ledgerLines(reply, group);
  const out: string[] = [header];
  for (let i = 0; i < ranked.length; i += 1) {
    const line = ranked[i]!;
    const t = line.totals;
    let prefix: string;
    if (session) {
      const row = rowsById!.get(line.key);
      prefix = `${csvField(line.key)},${csvField(line.label)},${csvField(row?.harness ?? "")},${csvField(row?.repo ?? "")},${csvField(row?.branch ?? "")},${csvField(row && row.models.length > 0 ? row.models.join(" ") : "")}`;
    } else {
      prefix = `${csvField(line.key)},${csvField(line.label)}`;
    }
    out.push(
      `${prefix},${t.costUsd},${t.harnessCostUsd},${t.tableCostUsd},${t.unpricedTurns},${t.inputTokens},${t.outputTokens},${t.cacheReadTokens},${t.cacheWriteTokens},${t.cacheWrite1hTokens},${t.cacheSavedUsd},${t.turns},${t.toolCalls},${t.wallMs},${t.sessions}`,
    );
  }
  return `${out.join("\n")}\n`;
}

/// What Save writes: `ledgerCsv` for a spreadsheet, `ledgerJson` for a script.
export type LedgerExportKind = "csv" | "json";

type JsonValue = string | number | boolean;

/// Money to a millionth of a dollar: sums of floats never print as 0.30000000000000004.
const money = (usd: number) => Math.round(usd * 1e6) / 1e6;
const iso = (ms: number | undefined) => (ms === undefined ? undefined : new Date(ms).toISOString());
/// The share read from cache to four places, as acpmux's `cacheReadShare24h`.
const share = (totals: LedgerTotals) => {
  const value = cacheShare(totals);
  return value === undefined ? undefined : Math.round(value * 10_000) / 10_000;
};
function writeJsonTotals(out: Record<string, JsonValue>, totals: LedgerTotals): Record<string, JsonValue> {
  out.costUsd = money(totals.costUsd);
  out.costSource = costSource(totals);
  out.harnessCostUsd = money(totals.harnessCostUsd);
  out.tableCostUsd = money(totals.tableCostUsd);
  out.unpricedTurns = totals.unpricedTurns;
  out.inputTokens = totals.inputTokens;
  out.cacheReadTokens = totals.cacheReadTokens;
  out.cacheWriteTokens = totals.cacheWriteTokens;
  const cacheShareValue = share(totals);
  if (cacheShareValue !== undefined) out.cacheShare = cacheShareValue;
  out.cacheSavedUsd = money(totals.cacheSavedUsd);
  out.tokensIn = tokensIn(totals);
  out.outputTokens = totals.outputTokens;
  out.turns = totals.turns;
  out.toolCalls = totals.toolCalls;
  out.wallMs = totals.wallMs;
  out.sessions = totals.sessions;
  return out;
}

/// Sessions the read counted but did not return: grouped by session, a range with more sessions
/// than acpmux's most (`LEDGER_EXPORT_LIMIT`) holds only the most expensive. Undefined when every
/// session is there, and for a rollup, which always holds every group.
export function ledgerShortfall(reply: LedgerReply, group: LedgerGroup): { shown: number; total: number } | undefined {
  if (group !== "session" || reply.totals.sessions <= reply.rows.length) return undefined;
  return { shown: reply.rows.length, total: reply.totals.sessions };
}

/// The range and grouping as JSON for a script: the range, the price table, the totals and every
/// row the read returned (not only the ones on screen), ranked as the page ranks them, each with
/// where its cost came from. An absent field is left out, never null. Grouped by session,
/// `truncated` says whether the read missed sessions and `sessionsTotal` how many there were; the
/// totals always count them all.
export function ledgerJson(reply: LedgerReply, range: LedgerRange, group: LedgerGroup): string {
  let sessions: Map<string, LedgerSession> | undefined;
  if (group === "session") {
    sessions = new Map();
    for (let i = 0; i < reply.rows.length; i += 1) {
      const row = reply.rows[i]!;
      sessions.set(row.sessionId, row);
    }
  }
  const ranked = ledgerLines(reply, group);
  const rows: Record<string, JsonValue>[] = [];
  for (let i = 0; i < ranked.length; i += 1) {
    const line = ranked[i]!;
    const session = line.sessionId && sessions ? sessions.get(line.sessionId) : undefined;
    const item: Record<string, JsonValue> = { key: line.key, label: line.label };
    if (session) {
      if (session.harness !== undefined) item.harness = session.harness;
      if (session.vendor !== undefined) item.vendor = session.vendor;
      if (session.models.length > 0) item.models = session.models.join(" ");
      if (session.repo !== undefined) item.repo = session.repo;
      if (session.branch !== undefined) item.branch = session.branch;
      if (session.pullRequests.length > 0) item.pullRequests = session.pullRequests.join(" ");
      if (session.person !== undefined) item.person = session.person;
      if (session.account !== undefined) item.account = session.account;
      const lastAt = iso(session.lastAt);
      if (lastAt !== undefined) item.lastAt = lastAt;
    }
    writeJsonTotals(item, line.totals);
    rows.push(item);
  }
  const rangeMeta: Record<string, JsonValue> = { name: range };
  const since = iso(reply.range.since);
  if (since !== undefined) rangeMeta.since = since;
  const until = iso(reply.range.until);
  if (until !== undefined) rangeMeta.until = until;
  const body: Record<string, unknown> = {
    range: rangeMeta,
    groupBy: group,
  };
  if (group === "session") {
    body.truncated = ledgerShortfall(reply, group) !== undefined;
    body.sessionsTotal = reply.totals.sessions;
  }
  if (reply.priceTable) body.priceTable = reply.priceTable;
  body.totals = writeJsonTotals({}, reply.totals);
  body.rows = rows;
  return `${JSON.stringify(body, null, 2)}\n`;
}

/// A saved file's name without its extension: `cmux-costs-7d-by-repo-2026-11-09` (the range's end
/// day, UTC).
export function ledgerFileName(reply: LedgerReply, range: LedgerRange, group: LedgerGroup): string {
  const day = reply.range.until !== undefined ? new Date(reply.range.until).toISOString().slice(0, 10) : "";
  return day ? `cmux-costs-${range}-by-${group}-${day}` : `cmux-costs-${range}-by-${group}`;
}
