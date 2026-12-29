import type { AcpmuxTurnRetry } from "../model";
import type { Translate } from "../i18n";

/// A rate limit or an overloaded model, for an acpmux older than `line` (hub/turn_retry.rs
/// `retry_line` makes the same test): the model answered and is busy, not out of reach.
const BUSY = /\b(?:rate.?limit|overloaded|too many requests|capacity)\b/i;

/// The bound an unreachable model's retries wait before the line says so, for an acpmux older than
/// `showAfterMs` (hub/turn_retry.rs `UNAVAILABLE_QUIET_MS`).
const UNAVAILABLE_QUIET_MS = 10_000;

const SERVER_LEAD_RE = /^(\p{L}+ [^\s:]+)(: \S[\s\S]*)$/u;
const WORD_LEAD_RE = /^(\p{L}+)( \S[\s\S]*)$/u;

function retryWords(raw: string | undefined): string | undefined {
  if (raw === undefined || raw.length === 0) return raw;
  return raw.includes("_") ? raw.replaceAll("_", " ") : raw;
}

/// What the live line says while the harness retries a failed model request (acpmux
/// `turn_retrying`): one calm line whose words stay the same from one retry to the next, "Model API
/// unavailable, retrying…" or, for a full or rate-limited model, "Waiting for capacity". What
/// failed, the retry's count and the harness's raw error go to its tooltip (`detail`: "Can't reach
/// api.anthropic.com · retrying (1 of 14) · 502 server error"). Leo, 2026-11-26, flagged as very
/// bad the line that said all of it at once and cut off the cause ("Can't reach ... · retrying (1
/// of 14) · retrying now · 502 ser..."). No count, countdown or error on the line, so nothing on it
/// changes while the harness retries.
export function retryParts(t: Translate, retry: AcpmuxTurnRetry): { label: string; detail?: string } {
  const words = retryWords(retry.error);
  const label = t(retryBusyWithWords(retry, words) ? "capacity.live" : "turn.live.retry.unavailable");
  // A connection failure acpmux classified (hub/outage.rs) names what it could not reach.
  const outage = retry.cause
    ? t(retry.cause === "dns" ? "turn.live.retry.outage.dns" : "turn.live.retry.outage.host", {
        host: retry.host ?? t("turn.live.retry.outage.theApi"),
      })
    : undefined;
  const count =
    retry.attempt === undefined
      ? undefined
      : retry.maxRetries === undefined
        ? t("turn.live.retry.attemptOnly", { attempt: retry.attempt })
        : t("turn.live.retry.attempt", { attempt: retry.attempt, max: retry.maxRetries });
  let error = "";
  if (retry.errorStatus !== undefined) {
    error = words ? `${retry.errorStatus} ${words}` : String(retry.errorStatus);
  } else if (words) {
    error = words;
  }
  let detail = outage ?? "";
  if (count) detail = detail ? `${detail} · ${count}` : count;
  if (error) detail = detail ? `${detail} · ${error}` : error;
  return detail ? { label, detail } : { label };
}

/// Whether the harness retries because the model is busy (a rate limit, an overload), not out of
/// reach: acpmux says (`line`); an older one's record is read the way it reads it.
function retryBusyWithWords(retry: AcpmuxTurnRetry, words: string | undefined): boolean {
  if (retry.line !== undefined) return retry.line === "busy";
  if (retry.cause) return false;
  if (retry.errorStatus === 429 || retry.errorStatus === 529) return true;
  return words ? BUSY.test(words) : false;
}

function retryBusy(retry: AcpmuxTurnRetry): boolean {
  if (retry.line !== undefined) return retry.line === "busy";
  if (retry.cause) return false;
  if (retry.errorStatus === 429 || retry.errorStatus === 529) return true;
  const words = retryWords(retry.error);
  return words ? BUSY.test(words) : false;
}

/// How long the retries go on before the live line says so (acpmux's `showAfterMs`): a busy model
/// at once, a model out of reach once it has lasted the shared bound, so a retry that goes through
/// within a few seconds draws nothing at all and the line reads as it did meanwhile. Not behind
/// Quiet Connections: every chat waits it.
export function retryQuietMs(retry: AcpmuxTurnRetry): number {
  return retry.showAfterMs ?? (retryBusy(retry) ? 0 : UNAVAILABLE_QUIET_MS);
}

/// How long a paused answer still reads "Writing"; a longer pause is the agent thinking again.
export const WRITING_MS = 5000;

/// How long a running turn may go with no sign of life (no chunk, call or reply) before its live
/// line stops saying "Thinking" and says "Waiting", timed from the last thing it heard (Leo,
/// 2026-11-12, on a frozen "Thinking 683ms": "the whatever ms gets stuck and becomes false really
/// quickly.... or else gets stale?"). Past WRITING_MS, so a paused reply reads Thinking first.
export const SILENT_MS = 10_000;

function isUnicodeSpace(code: number): boolean {
  return (
    code === 0x00a0 ||
    code === 0xfeff ||
    (code >= 0x2000 && code <= 0x200a) ||
    code === 0x2028 ||
    code === 0x2029 ||
    code === 0x202f ||
    code === 0x205f ||
    code === 0x3000 ||
    code === 0x1680
  );
}

function liveLeadUnicode(label: string, call: boolean): { lead: string; rest: string } | undefined {
  const server = call ? SERVER_LEAD_RE.exec(label) : null;
  if (server) return { lead: server[1]!, rest: server[2]! };
  const word = WORD_LEAD_RE.exec(label);
  return word ? { lead: word[1]!, rest: word[2]! } : undefined;
}

/// The live line's words split as Claude Code words them: the action ("Using repo", "Running",
/// "Sending"), then the rest (": repo grep", " bun test"), both in the line's one muted tone
/// (conversation.css `.cv-worked__lead`; Leo, 2026-11-07: "don't make it white"). An MCP call's
/// action runs to its server's colon (`call`: the line names a call, not a command or a send); any
/// other line's is its first word. Undefined when the line is one word, or in a language whose verb does not lead.
export function liveLead(label: string, leads: boolean, call: boolean): { lead: string; rest: string } | undefined {
  if (!leads) return undefined;
  const len = label.length;
  if (len < 3) return undefined;
  const c0 = label.charCodeAt(0);
  if (c0 >= 0x80) return liveLeadUnicode(label, call);
  if (((c0 | 32) - 97) >>> 0 > 25) return undefined;
  let i = 1;
  while (i < len) {
    const c = label.charCodeAt(i);
    if (((c | 32) - 97) >>> 0 <= 25) {
      i += 1;
      continue;
    }
    if (c === 32) break;
    if (c >= 0x80) return liveLeadUnicode(label, call);
    return undefined;
  }
  if (i + 1 >= len || label.charCodeAt(i) !== 32) return undefined;
  const next = label.charCodeAt(i + 1);
  if (call) {
    let j = i + 1;
    while (j < len) {
      const c = label.charCodeAt(j);
      if (c === 58) {
        if (j > i + 1 && j + 2 < len && label.charCodeAt(j + 1) === 32) {
          const after = label.charCodeAt(j + 2);
          if (
            after !== 32 &&
            (after > 0x20 ? after < 0x00a0 || !isUnicodeSpace(after) : after < 0x09 || after > 0x0d)
          ) {
            return { lead: label.slice(0, j), rest: label.slice(j) };
          }
        }
        break;
      }
      if (c === 32 || (c <= 0x0d && c >= 0x09) || (c >= 0x00a0 && isUnicodeSpace(c))) break;
      j += 1;
    }
  }
  if (next !== 32 && (next > 0x20 ? next < 0x00a0 || !isUnicodeSpace(next) : next < 0x09 || next > 0x0d)) {
    return { lead: label.slice(0, i), rest: label.slice(i) };
  }
  return undefined;
}
