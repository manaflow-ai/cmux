// l10n-allow-file: the chat simulator's sanitizer, not shipped UI.
// The chat simulator's sanitizer (sim/README.md "Replaying a real chat"): turns a real session's
// records (~/.acpmux/sessions/<id>/events/*.ndjson) into a fixture that is safe to commit. It keeps
// the chat's shape (which records, in what order, how far apart, how long each text is, where its
// lines and Markdown marks fall) and drops everything it said: every word and number becomes a
// stand-in of the same length, picked by a hash, so an id that recurs (a toolCallId, a promptId)
// maps to the same stand-in everywhere and the reducer still pairs a call with its result.
//
// Kept verbatim: only short enum-like values under the keys the reducer branches on (`kind`,
// `status`, `sessionUpdate`, `state`, ...). Dropped: the agent's own stdin (`out` records) and the
// harness's per-token noise, which the pane never reads.
import type { EventRecord } from "../eventRecord";
import { SIM_SESSION, SIM_START } from "./script";

/** Keys whose short, enum-like string values stay as they are: the reducer branches on them. */
const KEEP_KEYS = new Set([
  "kind",
  "dir",
  "sessionUpdate",
  "status",
  "state",
  "type",
  "method",
  "jsonrpc",
  "stopReason",
  "actor",
  "display",
  "severity",
  "mode",
  "role",
  "tool",
  "origin",
  "trigger",
  "control",
  "priority",
  "level",
  "reason",
  "weight",
  "fromRole",
  "transport",
]);
const ENUM = /^[A-Za-z0-9][A-Za-z0-9_.\-/]{0,39}$/;

/** Record kinds the pane never reads: the harness's token stream and control chatter. */
const DROP_KINDS = new Set([
  "claude.system.thinking_tokens",
  "claude.stream_event",
  "claude.control_request",
  "claude.control_response",
  "claude.stdin",
  "claude.tool_progress",
  "claude.command_lifecycle",
  "claude.system.hook_started",
  "claude.system.hook_response",
  "claude.assistant",
  "claude.user",
  "claude.system.status",
  "claude.result.success",
  "_acpmux/claude/tool_gate",
  "usage_update",
  "config_option_update",
  // The session's own labels and settings: names and hosts, no chat.
  "tags",
  "config",
  "created",
]);

/** The record kinds a fixture leaves out (`--drift` does not count them as missing). */
export const DROPPED: ReadonlySet<string> = DROP_KINDS;

const WORDS =
  "the a and to of in it is for on that this with as at by from run test file fix read check build line call step part note".split(
    " ",
  );

const DIGITS = "0123456789";
const WORD_TOKEN_RE = /[\p{L}\p{N}_]+/gu;
const ID_KEY_RE = /id$/i;
const ID_UNSAFE_RE = /[/\\\s~]/;
const ID_TOKEN_RE = /[\p{L}\p{N}]+/gu;
const HAS_DIGIT_RE = /\d/;
const SAFE_KEY_RE = /^[A-Za-z_$][A-Za-z0-9_$]{0,40}$/;

function hash(value: string): number {
  let h = 0x811c9dc5 | 0;
  for (let index = 0; index < value.length; index += 1) {
    h = Math.imul(h ^ value.charCodeAt(index), 0x01000193);
  }
  return h >>> 0;
}

function isAsciiDigits(token: string): boolean {
  const len = token.length;
  if (len === 0) return false;
  for (let i = 0; i < len; i += 1) {
    const c = token.charCodeAt(i);
    if (c < 48 || c > 57) return false;
  }
  return true;
}

const STAND_IN_CACHE_MAX = 4_096;
const standInCache = new Map<string, string>();

/** A stand-in for one word or number: same length, same kind of characters, picked by its hash. */
function standIn(token: string): string {
  const cached = standInCache.get(token);
  if (cached !== undefined) return cached;
  const h = hash(token);
  const len = token.length;
  let result: string;
  if (isAsciiDigits(token)) {
    let out = "";
    for (let index = 0; index < len; index += 1) out += DIGITS[(h >>> (index % 28)) % 10]!;
    result = out;
  } else {
    let out = "";
    let pick = h | 0;
    while (out.length < len) {
      out += WORDS[(pick >>> 0) % WORDS.length];
      pick = Math.imul(pick ^ out.length, 0x01000193);
    }
    if (out.length > len) out = out.slice(0, len);
    const first = token.charCodeAt(0);
    result = first >= 65 && first <= 90 ? out[0]!.toUpperCase() + out.slice(1) : out;
  }
  if (standInCache.size >= STAND_IN_CACHE_MAX) standInCache.delete(standInCache.keys().next().value!);
  standInCache.set(token, result);
  return result;
}

/** Markup the pane reads in a prompt's text to tell what it is (conversation/incomingMessage.ts: another
 *  agent's message, a task notification, a reminder, an inbox notice) and a client's kind
 *  (`acpmux-cli#`): kept as they are, so a scrubbed incoming message is still drawn as one. */
const STRUCTURE = new RegExp(
  [
    String.raw`<\/?[a-z][\w-]*(?=[\s/>]|&gt;)`, // a tag's name (not an email: <name@host>) (<task-notification>, </system-reminder>)
    String.raw`(?<=<[\w-]+[^>]*\s)[\w-]+(?==)`, // an attribute's name
    String.raw`\[(?:cmux agent message|agent message|inbox|from|notice from)\b`,
    String.raw`\b(?:of|from|From|New messages from other agents|Another Claude session|A peer session|sent a message|while you were working|Request interrupted|Subagent hand-back|cmux agent message)\b`,
    String.raw`^acpmux(?:-cli|-peer|-outbox)?#?`,
    String.raw`^acp:`,
    String.raw`^(?:pane|acpmux|cli|mobile|cloud)$`,
  ].join("|"),
  "g",
);

/** Every run of letters or digits replaced; spaces, line breaks, punctuation (Markdown) and the markup the
 *  pane parses kept. */
function scrubIdToken(token: string): string {
  return HAS_DIGIT_RE.test(token) ? standIn(token) : token;
}

export function scrubText(value: string): string {
  if (!value) return "";
  STRUCTURE.lastIndex = 0;
  let match = STRUCTURE.exec(value);
  if (!match) return value.replace(WORD_TOKEN_RE, standIn);
  let out = "";
  let at = 0;
  while (match !== null) {
    const raw = match[0];
    if (raw.length === 0) {
      STRUCTURE.lastIndex += 1;
    } else {
      if (match.index > at) out += value.slice(at, match.index).replace(WORD_TOKEN_RE, standIn);
      out += raw;
      at = match.index + raw.length;
    }
    match = STRUCTURE.exec(value);
  }
  if (at === 0) return value.replace(WORD_TOKEN_RE, standIn);
  if (at < value.length) out += value.slice(at).replace(WORD_TOKEN_RE, standIn);
  return out;
}

/** Strings longer than this keep their first part only (a tool's output: the pane draws its first lines). */
const MAX_TEXT = 1_200;

function scrub(value: unknown, key: string | undefined): unknown {
  if (typeof value === "string") {
    if (key && KEEP_KEYS.has(key) && ENUM.test(value)) return value;
    // Who sent an incoming message, as the pane reads it (incomingMessage.ts): a named agent, or a
    // session by id after `acp:`.
    if (key === "from" && value === "fromAgent") return value;
    // An id's word parts are its kind (`bg-done-`, `call-`, `toolu_`): only the parts with a digit (the
    // unique part) are replaced. An id holding a path or spaces (a hook's `/home/…/hooks.json:exec-…`)
    // is text: every word of it is replaced.
    if (key === "sessionId") return SIM_SESSION;
    if (key && ID_KEY_RE.test(key) && value.length <= 120 && !ID_UNSAFE_RE.test(value))
      return value.replace(ID_TOKEN_RE, scrubIdToken);
    return scrubText(value.length > MAX_TEXT && key !== "text" ? value.slice(0, MAX_TEXT) : value);
  }
  if (Array.isArray(value)) {
    const out: unknown[] = [];
    for (let i = 0; i < value.length; i += 1) out.push(scrub(value[i], key));
    return out;
  }
  if (value && typeof value === "object") {
    const out: Record<string, unknown> = {};
    for (const [name, item] of Object.entries(value)) {
      const safeName = SAFE_KEY_RE.test(name) ? name : scrubText(name);
      out[safeName] = scrub(item, name);
    }
    return out;
  }
  return value;
}

export type SanitizeOptions = {
  /** Keep only records with seq in [from, to]. */
  from?: number;
  to?: number;
  /** Keep at most this many records (after the range). */
  limit?: number;
};

/// A real session's records, made safe to commit: see the file header.
export function sanitizeRecords(records: readonly EventRecord[], options: SanitizeOptions = {}): EventRecord[] {
  const from = options.from ?? 0;
  const to = options.to ?? Number.POSITIVE_INFINITY;
  const kept: EventRecord[] = [];
  for (let i = 0; i < records.length; i += 1) {
    const record = records[i]!;
    if (record.dir !== "out" && !DROP_KINDS.has(record.kind) && record.seq >= from && record.seq <= to) {
      kept.push(record);
    }
  }
  if (kept.length > 1) kept.sort((a, b) => a.seq - b.seq);
  const limit = options.limit ?? Number.POSITIVE_INFINITY;
  const count = kept.length > limit ? limit : kept.length;
  const first = count > 0 ? kept[0]!.at : 0;
  const out: EventRecord[] = [];
  for (let index = 0; index < count; index += 1) {
    const record = kept[index]!;
    out.push({
      sessionId: SIM_SESSION,
      seq: index + 1,
      at: SIM_START + (record.at - first),
      dir: record.dir,
      kind: record.kind,
      msg: scrub(record.msg, undefined) as Record<string, any>,
    });
  }
  return out;
}

/// Reads NDJSON records (one per line; blank and broken lines skipped).
export function parseRecords(text: string): EventRecord[] {
  const out: EventRecord[] = [];
  let start = 0;
  const len = text.length;
  while (start <= len) {
    const nl = text.indexOf("\n", start);
    const end = nl === -1 ? len : nl;
    const line = text.slice(start, end);
    if (line.trim()) {
      try {
        const record = JSON.parse(line) as EventRecord;
        if (typeof record.seq === "number" && typeof record.kind === "string") out.push(record);
      } catch {
        // A torn last line of a live chunk: skip it.
      }
    }
    if (nl === -1) break;
    start = nl + 1;
  }
  return out;
}
