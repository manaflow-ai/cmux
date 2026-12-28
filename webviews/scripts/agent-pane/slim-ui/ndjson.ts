// Parses and slices raw `acpmux` session `.ndjson` logs (`events/000001.ndjson`) as well as
// JSON-RPC `_acpmux/event` and `session/update` notification recordings into normalized
// `EventRecord` arrays plus a matching `acpmux` session summary.
import fs from "node:fs";
import path from "node:path";

export type SlimEventRecord = {
  sessionId: string;
  seq: number;
  at: number;
  dir: string;
  kind: string;
  msg: Record<string, unknown>;
};

export type SlimSessionSummary = {
  sessionId: string;
  cwd: string;
  title: string;
  harness: string;
  family?: string;
  model?: string;
  status: "idle" | "running" | "ready";
  steering: boolean;
  queued: number;
  queue: Array<{ id: string; prompt: string; promptId?: string; at?: number }>;
  turnCount: number;
  lastSeq: number;
  updatedAt: number;
  turn?: {
    turnId: string;
    promptId: string;
    startedAt: number;
    prompt: string;
  };
  availableCommands?: Record<string, unknown>;
};

export type SliceSpec = {
  mode: "auto" | "seq" | "index";
  start?: number;
  end?: number;
};

export type LoadedNdjson = {
  sourcePath?: string;
  events: SlimEventRecord[];
  totalParsed: number;
  skippedLines: number;
  session: SlimSessionSummary;
  slice?: SliceSpec;
};

const DEFAULT_SESSION_ID = "0190a000-0000-7000-8000-00000000511a";
const DEFAULT_BASE_AT = Date.UTC(2026, 11, 18, 4, 0, 0);

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/**
 * Parses a slice specification:
 * - `A..B` (inclusive range, auto-matches `seq` when present in range, else 1-based record index)
 * - `A..` (from A to end)
 * - `..B` (from start to B)
 * - `N` (single record N..N)
 * - `seq:A..B` (explicit `seq` range)
 * - `idx:A..B` (explicit 1-based record index range)
 */
export function parseSliceSpec(raw: string): SliceSpec {
  const trimmed = raw.trim();
  if (!trimmed) throw new Error("empty --slice specification");
  let mode: SliceSpec["mode"] = "auto";
  let body = trimmed;
  if (body.startsWith("seq:")) {
    mode = "seq";
    body = body.slice(4);
  } else if (body.startsWith("idx:")) {
    mode = "index";
    body = body.slice(4);
  }

  const parseBound = (token: string): number => {
    if (!/^\d+$/.test(token)) throw new Error(`invalid --slice bound "${token}" in "${raw}"`);
    const value = Number(token);
    if (!Number.isSafeInteger(value) || value < 1) throw new Error(`--slice bound must be >= 1 in "${raw}"`);
    return value;
  };

  if (body.includes("..")) {
    const parts = body.split("..");
    if (parts.length !== 2) throw new Error(`invalid --slice range "${raw}"`);
    const [left, right] = parts;
    const start = left ? parseBound(left) : undefined;
    const end = right ? parseBound(right) : undefined;
    if (start === undefined && end === undefined) throw new Error(`--slice "${raw}" needs at least one bound`);
    if (start !== undefined && end !== undefined && start > end) {
      throw new Error(`--slice start (${start}) cannot exceed end (${end})`);
    }
    return { mode, start, end };
  }

  const single = parseBound(body);
  return { mode, start: single, end: single };
}

/**
 * Normalizes one parsed JSON object from an `.ndjson` recording into a `SlimEventRecord`.
 * Supports:
 * 1. Raw `acpmux` `events/000001.ndjson` lines: `{ seq, at, dir, kind, msg, sessionId? }`
 * 2. JSON-RPC `_acpmux/event` envelopes: `{ jsonrpc: "2.0", method: "_acpmux/event", params: { ... } }`
 * 3. JSON-RPC `session/update` notifications: `{ jsonrpc: "2.0", method: "session/update", params: { update, _meta?, sessionId? } }`
 */
function normalizeEventObject(
  raw: Record<string, unknown>,
  fallbackSeq: number,
  fallbackSessionId: string,
): SlimEventRecord | undefined {
  // Format 2: JSON-RPC `_acpmux/event` envelope
  if (raw.method === "_acpmux/event" && isRecord(raw.params)) {
    return normalizeEventObject(raw.params, fallbackSeq, fallbackSessionId);
  }

  // Format 3: JSON-RPC `session/update` notification
  if (raw.method === "session/update" && isRecord(raw.params) && isRecord(raw.params.update)) {
    const params = raw.params;
    const update = params.update as Record<string, unknown>;
    const meta = isRecord(params._meta) && isRecord(params._meta.acpmux) ? params._meta.acpmux : undefined;
    const seq = typeof meta?.seq === "number" && Number.isFinite(meta.seq) ? meta.seq : fallbackSeq;
    const at = typeof meta?.at === "number" && Number.isFinite(meta.at) ? meta.at : DEFAULT_BASE_AT + seq * 10;
    const sessionId = typeof params.sessionId === "string" && params.sessionId ? params.sessionId : fallbackSessionId;
    const kind =
      typeof update.sessionUpdate === "string" && update.sessionUpdate ? update.sessionUpdate : "session/update";
    return {
      sessionId,
      seq,
      at,
      dir: "in",
      kind,
      msg: {
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: typeof params.sessionId === "string" ? params.sessionId : "agent-1",
          update,
          ...(params._meta ? { _meta: params._meta } : {}),
        },
      },
    };
  }

  // Format 1: Raw `SessionEvent` line (`events/000001.ndjson`)
  if (typeof raw.kind === "string") {
    const seq = typeof raw.seq === "number" && Number.isFinite(raw.seq) ? raw.seq : fallbackSeq;
    const at = typeof raw.at === "number" && Number.isFinite(raw.at) ? raw.at : DEFAULT_BASE_AT + seq * 10;
    const dir = typeof raw.dir === "string" && raw.dir ? raw.dir : "mux";
    const sessionId = typeof raw.sessionId === "string" && raw.sessionId ? raw.sessionId : fallbackSessionId;
    const msg = isRecord(raw.msg) ? raw.msg : {};
    return { sessionId, seq, at, dir, kind: raw.kind, msg };
  }

  return undefined;
}

/** Parses `.ndjson` text into normalized `SlimEventRecord[]`. */
export function parseNdjsonEvents(
  raw: string,
  options: { sessionId?: string } = {},
): { events: SlimEventRecord[]; skippedLines: number } {
  const defaultSessionId = options.sessionId ?? DEFAULT_SESSION_ID;
  const events: SlimEventRecord[] = [];
  let skippedLines = 0;
  let detectedSessionId: string | undefined = options.sessionId;

  for (const line of raw.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    let parsed: unknown;
    try {
      parsed = JSON.parse(trimmed);
    } catch {
      skippedLines += 1;
      continue;
    }
    if (!isRecord(parsed)) {
      skippedLines += 1;
      continue;
    }
    const normalized = normalizeEventObject(parsed, events.length + 1, detectedSessionId ?? defaultSessionId);
    if (!normalized) {
      skippedLines += 1;
      continue;
    }
    if (!detectedSessionId && normalized.sessionId !== defaultSessionId) {
      detectedSessionId = normalized.sessionId;
    }
    events.push(normalized);
  }

  // Ensure every event shares one consistent sessionId when the log omitted it on some lines.
  const finalSessionId = detectedSessionId ?? defaultSessionId;
  for (const event of events) {
    event.sessionId = finalSessionId;
  }

  return { events, skippedLines };
}

/** Slices normalized events according to `SliceSpec` and ensures strictly increasing `seq`. */
export function sliceEvents(events: readonly SlimEventRecord[], spec?: SliceSpec): SlimEventRecord[] {
  if (!spec || events.length === 0) return events.map((event, index) => ({ ...event, seq: index + 1 }));

  let useSeq = spec.mode === "seq";
  if (spec.mode === "auto") {
    const seqs = events.map((event) => event.seq);
    const minSeq = Math.min(...seqs);
    const maxSeq = Math.max(...seqs);
    const startInSeq = spec.start === undefined || (spec.start >= minSeq && spec.start <= maxSeq);
    const endInSeq = spec.end === undefined || (spec.end >= minSeq && spec.end <= maxSeq);
    // Use `seq` matching when the requested bounds overlap the file's actual `seq` range.
    useSeq = startInSeq && endInSeq;
  }

  const selected = useSeq
    ? events.filter((event) => {
        if (spec.start !== undefined && event.seq < spec.start) return false;
        if (spec.end !== undefined && event.seq > spec.end) return false;
        return true;
      })
    : events.filter((_, index) => {
        const oneBased = index + 1;
        if (spec.start !== undefined && oneBased < spec.start) return false;
        if (spec.end !== undefined && oneBased > spec.end) return false;
        return true;
      });

  // Re-index seq from 1..N so `AcpmuxDirectClient` sees a contiguous, hole-free page.
  return selected.map((event, index) => ({
    ...event,
    seq: index + 1,
  }));
}

/** Synthesizes an `acpmux` `Session` summary from an event stream. */
export function summarizeEvents(
  events: readonly SlimEventRecord[],
  overrides: Partial<SlimSessionSummary> = {},
): SlimSessionSummary {
  const sessionId = overrides.sessionId ?? events[0]?.sessionId ?? DEFAULT_SESSION_ID;
  let title = overrides.title ?? "Slim UI replay";
  let harness = overrides.harness ?? "codex";
  let turnCount = 0;
  let running = false;
  let activePrompt = "";
  let activePromptId = "p-1";
  let activeTurnId = "turn-1";
  let activeTurnAt = events[0]?.at ?? DEFAULT_BASE_AT;
  let availableCommands: Record<string, unknown> | undefined;

  for (const event of events) {
    if (event.kind === "user_message" && event.dir === "mux") {
      const text = typeof event.msg.text === "string" ? event.msg.text.trim() : "";
      if (text && turnCount === 0 && !overrides.title) title = text.slice(0, 72);
      if (event.msg.steer !== true) {
        turnCount += 1;
        activePrompt = text;
        activePromptId = typeof event.msg.promptId === "string" ? event.msg.promptId : `p-${turnCount}`;
        activeTurnId = typeof event.msg.turnId === "string" ? event.msg.turnId : `turn-${turnCount}`;
        activeTurnAt = event.at;
      }
    } else if (event.kind === "turn_started") {
      running = true;
      activeTurnAt = event.at;
    } else if (event.kind === "turn_end" || event.kind === "turn_result") {
      running = false;
    } else if (event.kind === "status" && typeof event.msg.status === "string") {
      running = event.msg.status === "running";
    } else if (event.kind === "available_commands_update") {
      const params = isRecord(event.msg.params) ? event.msg.params : undefined;
      const update = params && isRecord(params.update) ? params.update : undefined;
      if (update) availableCommands = update;
    } else if (event.kind === "session_info_update") {
      const params = isRecord(event.msg.params) ? event.msg.params : undefined;
      const update = params && isRecord(params.update) ? params.update : undefined;
      const meta = update && isRecord(update._meta) ? update._meta : undefined;
      if (meta && "claude" in meta && !overrides.harness) harness = "claude";
      else if (meta && "codex" in meta && !overrides.harness) harness = "codex";
    }
  }

  const lastAt = events[events.length - 1]?.at ?? DEFAULT_BASE_AT;
  const status = overrides.status ?? (running ? "running" : "idle");
  return {
    sessionId,
    cwd: overrides.cwd ?? "/Users/dev/project",
    title,
    harness,
    family: overrides.family ?? harness,
    model: overrides.model ?? (harness === "claude" ? "claude-sonnet" : "gpt-6-astra"),
    status,
    steering: overrides.steering ?? true,
    queued: overrides.queued ?? 0,
    queue: overrides.queue ?? [],
    turnCount: overrides.turnCount ?? Math.max(1, turnCount),
    lastSeq: overrides.lastSeq ?? events.length,
    updatedAt: overrides.updatedAt ?? lastAt,
    ...(status === "running"
      ? {
          turn: overrides.turn ?? {
            turnId: activeTurnId,
            promptId: activePromptId,
            startedAt: activeTurnAt,
            prompt: activePrompt || title,
          },
        }
      : {}),
    ...(availableCommands ? { availableCommands } : {}),
  };
}

/** Loads, parses, and optionally slices an `.ndjson` file from disk. */
export function loadNdjsonFile(filePath: string, sliceSpecRaw?: string): LoadedNdjson {
  const resolved = path.resolve(filePath);
  const raw = fs.readFileSync(resolved, "utf8");
  const parsed = parseNdjsonEvents(raw);
  const slice = sliceSpecRaw ? parseSliceSpec(sliceSpecRaw) : undefined;
  const events = sliceEvents(parsed.events, slice);
  const baseName = path.basename(resolved);
  const session = summarizeEvents(events, {
    title: slice ? `${baseName} [${sliceSpecRaw}]` : baseName,
  });
  return {
    sourcePath: resolved,
    events,
    totalParsed: parsed.events.length,
    skippedLines: parsed.skippedLines,
    session,
    slice,
  };
}
