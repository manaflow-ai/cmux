import type { EventRecord } from "./eventRecord";
import { type Translate, translate } from "./i18n";
import { type WireEntry } from "./wire";
import { UI_PICK_HEADER } from "./composer/uiPickModel";

/** Rows rendered per view; the newest are kept. */
export const SHOWN_ROWS = 500;

const pad2 = (value: number): string => (value < 10 ? `0${value}` : String(value));
const pad3 = (value: number): string => (value < 10 ? `00${value}` : value < 100 ? `0${value}` : String(value));

/** `acp-<session8>-<yyyyMMdd-HHmmss>.jsonl` in local time; `acp-<time>.jsonl` without a session. */
export function exportFileName(sessionId: string | undefined, at: Date): string {
  const stamp = `${at.getFullYear()}${pad2(at.getMonth() + 1)}${pad2(at.getDate())}-${pad2(at.getHours())}${pad2(at.getMinutes())}${pad2(at.getSeconds())}`;
  const prefix = sessionId?.slice(0, 8);
  return prefix ? `acp-${prefix}-${stamp}.jsonl` : `acp-${stamp}.jsonl`;
}

export type InspectorRow = {
  key: string;
  at: number;
  dir: string;
  kind: string;
  name: string;
  latencyMs?: number;
  size?: number;
  body: string;
  /** The elements this message points at (Point at Element picks it carries), in order; unset when none. */
  pointed?: string[];
};

/// The first line of a native element's report (the native half of Point at Element: tabs, panes and
/// sidebar rows, UIPointerNativeElement.report). Its second line is `<kind>: <title>`.
export const NATIVE_PICK_HEADER = "cmux native UI element";

/// How far past a report's first line its element line is looked for, in characters.
const PICK_LINE_WINDOW = 400;

const UNESCAPE_JSON_RE = /\\(u[0-9a-fA-F]{4}|["\\/bfnrt])/g;
const LINE_SPLIT_RE = /\r\n|\n|\r/;
const COMPONENT_LINE_RE = /^Component: ?(.*)$/;
const NATIVE_LINE_RE = /^([^:]+): (.+)$/;
const JSON_ESCAPES: Record<string, string> = { b: "\b", f: "\f", n: "\n", r: "\r", t: "\t" };

/// JSON string escapes back to their characters, for a report read out of a message's raw JSON text.
function unescapeJson(text: string): string {
  if (!text.includes("\\")) return text;
  return text.replace(UNESCAPE_JSON_RE, (_, code: string) => {
    if (code.charCodeAt(0) === 117 /* u */) return String.fromCharCode(parseInt(code.slice(1), 16));
    return JSON_ESCAPES[code] ?? code;
  });
}

/// The element a report names, from the lines after its first: a webview pick's `Component:`, a
/// native pick's `<kind>: <title>` (as `<kind> "<title>"`).
function pickedName(header: string, rest: string): string | undefined {
  const lines = unescapeJson(rest).split(LINE_SPLIT_RE, 5);
  if (header === UI_PICK_HEADER) {
    const end = Math.min(4, lines.length);
    for (let i = 1; i < end; i += 1) {
      const hit = COMPONENT_LINE_RE.exec(lines[i]!);
      const component = hit?.[1]?.trim();
      if (component) return component !== "unavailable" ? component : undefined;
    }
    return undefined;
  }
  const match = NATIVE_LINE_RE.exec(lines[1]?.trim() ?? "");
  return match ? `${match[1]} "${match[2]}"` : undefined;
}

/// The elements a message points at: each Point at Element report in it (UI_PICK_HEADER for a
/// webview pick, NATIVE_PICK_HEADER for a native one), by the element it names, in order and without
/// repeats. Reads plain text or a message's raw JSON text (where the report's newlines are `\n`).
export function pointedElements(text: string | undefined): string[] {
  if (!text) return [];
  const firstUi = text.indexOf(UI_PICK_HEADER);
  const firstNative = text.indexOf(NATIVE_PICK_HEADER);
  if (firstUi < 0 && firstNative < 0) return [];
  const found: { at: number; name: string }[] = [];
  if (firstUi >= 0) {
    for (let at = firstUi; at >= 0; at = text.indexOf(UI_PICK_HEADER, at + UI_PICK_HEADER.length)) {
      const name = pickedName(UI_PICK_HEADER, text.slice(at, at + UI_PICK_HEADER.length + PICK_LINE_WINDOW));
      if (name) found.push({ at, name });
    }
  }
  if (firstNative >= 0) {
    for (let at = firstNative; at >= 0; at = text.indexOf(NATIVE_PICK_HEADER, at + NATIVE_PICK_HEADER.length)) {
      const name = pickedName(NATIVE_PICK_HEADER, text.slice(at, at + NATIVE_PICK_HEADER.length + PICK_LINE_WINDOW));
      if (name) found.push({ at, name });
    }
  }
  if (found.length === 0) return [];
  if (found.length === 1) return [found[0]!.name];
  if (firstUi >= 0 && firstNative >= 0) found.sort((a, b) => a.at - b.at);
  const seen = new Set<string>();
  const out: string[] = [];
  for (let i = 0; i < found.length; i += 1) {
    const name = found[i]!.name;
    if (!seen.has(name)) {
      seen.add(name);
      out.push(name);
    }
  }
  return out;
}

function withPointed(row: InspectorRow, text: string | undefined): InspectorRow {
  const pointed = pointedElements(text);
  if (pointed.length) row.pointed = pointed;
  return row;
}

/** HH:MM:SS.mmm in local time. */
export function clockTime(at: number): string {
  const date = new Date(at);
  return `${pad2(date.getHours())}:${pad2(date.getMinutes())}:${pad2(date.getSeconds())}.${pad3(date.getMilliseconds())}`;
}

function pretty(text: string | undefined, fallback: unknown): string {
  if (text !== undefined) {
    try {
      return JSON.stringify(JSON.parse(text), null, 2);
    } catch {
      return text;
    }
  }
  return fallback === undefined ? "" : JSON.stringify(fallback, null, 2);
}

type WireRowCache = {
  t: Translate;
  seq: number;
  at: number;
  dir: string;
  kind: string;
  event: string | undefined;
  method: string | undefined;
  id: string | number | undefined;
  text: string | undefined;
  detail: unknown;
  latencyMs: number | undefined;
  size: number | undefined;
  truncated: boolean | undefined;
  row: InspectorRow;
};
const wireRowCache = new WeakMap<WireEntry, WireRowCache>();

type SessionRowCache = {
  t: Translate;
  seq: number;
  at: number;
  dir: string;
  kind: string;
  msg: EventRecord["msg"];
  row: InspectorRow;
};
const sessionRowCache = new WeakMap<EventRecord, SessionRowCache>();

export function wireRow(entry: WireEntry, t: Translate = translate): InspectorRow {
  const cacheable =
    entry.text !== undefined || entry.detail === undefined || typeof entry.detail !== "object" || entry.detail === null;
  if (cacheable) {
    const cached = wireRowCache.get(entry);
    if (
      cached &&
      cached.t === t &&
      cached.seq === entry.seq &&
      cached.at === entry.at &&
      cached.dir === entry.dir &&
      cached.kind === entry.kind &&
      cached.event === entry.event &&
      cached.method === entry.method &&
      cached.id === entry.id &&
      cached.text === entry.text &&
      cached.detail === entry.detail &&
      cached.latencyMs === entry.latencyMs &&
      cached.size === entry.size &&
      cached.truncated === entry.truncated
    ) {
      return cached.row;
    }
  }
  const name =
    entry.kind === "lifecycle"
      ? (entry.event ?? "")
      : entry.method && entry.id !== undefined
        ? `${entry.method} #${entry.id}`
        : entry.method
          ? entry.method
          : entry.id !== undefined
            ? `#${entry.id}`
            : "";
  const body =
    pretty(entry.text, entry.detail) +
    (entry.truncated
      ? `\n${t("inspector.truncated", { shown: entry.text?.length ?? 0, total: entry.size ?? 0 })}`
      : "");
  const row = withPointed(
    {
      key: `w${entry.seq}`,
      at: entry.at,
      dir: entry.dir,
      kind: entry.kind,
      name,
      latencyMs: entry.latencyMs,
      size: entry.size,
      body,
    },
    entry.text,
  );
  if (cacheable) {
    wireRowCache.set(entry, {
      t,
      seq: entry.seq,
      at: entry.at,
      dir: entry.dir,
      kind: entry.kind,
      event: entry.event,
      method: entry.method,
      id: entry.id,
      text: entry.text,
      detail: entry.detail,
      latencyMs: entry.latencyMs,
      size: entry.size,
      truncated: entry.truncated,
      row,
    });
  }
  return row;
}

export function sessionRow(event: EventRecord, t: Translate = translate): InspectorRow {
  const cached = sessionRowCache.get(event);
  if (
    cached &&
    cached.t === t &&
    cached.seq === event.seq &&
    cached.at === event.at &&
    cached.dir === event.dir &&
    cached.kind === event.kind &&
    cached.msg === event.msg
  ) {
    return cached.row;
  }
  const method = typeof event.msg?.method === "string" ? event.msg.method : undefined;
  const rawUpdate = event.msg?.params?.update?.sessionUpdate;
  const update = typeof rawUpdate === "string" ? rawUpdate : undefined;
  const name = method && update ? `${method} ${update}` : method || update || event.kind;
  const body = JSON.stringify(event.msg, null, 2);
  const row = withPointed(
    {
      key: `s${event.seq}`,
      at: event.at,
      dir: event.dir,
      kind: event.kind,
      name: t("inspector.sequence", { name, seq: event.seq }),
      body,
    },
    body,
  );
  sessionRowCache.set(event, {
    t,
    seq: event.seq,
    at: event.at,
    dir: event.dir,
    kind: event.kind,
    msg: event.msg,
    row,
  });
  return row;
}

function rowMatchesNeedle(row: InspectorRow, needle: string): boolean {
  if (row.kind.includes(needle)) return true;
  if (row.name.toLowerCase().includes(needle)) return true;
  if (row.body.toLowerCase().includes(needle)) return true;
  const pointed = row.pointed;
  if (pointed) {
    for (let i = 0; i < pointed.length; i += 1) {
      if (pointed[i]!.toLowerCase().includes(needle)) return true;
    }
  }
  return false;
}

/** The newest `SHOWN_ROWS` rows whose name, kind or body contains `filter` (case-insensitive);
 * with `pointedOnly`, only the rows that point at an element. */
export function visibleRows(rows: InspectorRow[], filter: string, pointedOnly = false): InspectorRow[] {
  const needle = filter.trim().toLowerCase();
  if (!needle && !pointedOnly) return rows.slice(-SHOWN_ROWS);
  const out: InspectorRow[] = [];
  for (let i = rows.length - 1; i >= 0; i -= 1) {
    const row = rows[i]!;
    if (pointedOnly && !row.pointed) continue;
    if (needle && !rowMatchesNeedle(row, needle)) continue;
    out.push(row);
    if (out.length === SHOWN_ROWS) break;
  }
  out.reverse();
  return out;
}
