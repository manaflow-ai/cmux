// The label the lane-gh broker puts around a lane VM's message (leo-workspace
// machines/lane-gh-broker.json, action send): `[message N from VM/LANE (an agent, not Leo), relayed
// by the lane-gh broker; its text ends at "[end of message N]"]`, the text, then `[end of message
// N]`, with a fresh nonce N. The label is for the agent, which must not read a lane's words as
// Leo's; the transcript draws the message as its sender's card and leaves the label out (Leo,
// 2026-11-05: "It probably shouldn't be displaying it in that kind of raw way. Like we don't need to
// render it like this, in either here nor the iOS thing."). The prompt the agent got is unchanged
// (`raw`). The iOS chat reads the same form (CmuxMobileAgentChat RelayEnvelope.swift).

import { bareSender } from "./senderIdentity";

export type RelayEnvelope = {
  /// The broker's nonce for this message.
  id: string;
  /// The sending lane, as the broker names it: `VM/LANE`, bare of an older acpmux's suffix.
  sender: string;
  /// The label's sender carried that suffix: acpmux could not verify it (senderIdentity.ts).
  declared?: true;
  /// Who relayed it (`the lane-gh broker`).
  relay: string;
  /// The message as the lane wrote it.
  body: string;
};

// The sender may carry the suffix an older acpmux wrote into a name it could not verify
// (senderIdentity.ts): " (self-declared, unauthenticated)".
const HEAD =
  /^\[message ([A-Za-z0-9_-]{4,64}) from ([^\n()[\]]{1,160}?(?: \(self-declared, unauthenticated\))?) \(an agent, not Leo\), relayed by ([^\n;[\]]{1,80}); its text ends at "\[end of message \1\]"\]$/;
/// The head alone, at the start of a one-line preview (an inbox thread's).
const HEAD_PREFIX =
  /^\[message ([A-Za-z0-9_-]{4,64}) from [^\n()[\]]{1,160}?(?: \(self-declared, unauthenticated\))? \(an agent, not Leo\), relayed by [^\n;[\]]{1,80}; its text ends at "\[end of message \1\]"\]\s*/;
/// The start of a head, whether or not it closes after it.
const HEAD_START = /^\[message [A-Za-z0-9_-]{4,64} from /;

const RELAY_PREFIX = "[message ";
const CLOSING_PREFIX = "[end of message ";
const WS_CHAR = /\s/;

// Two-generation bounded string caches: O(1) read with ZERO Map mutations on hit,
// bounded RAM (<= 2 * 256 entries, <= 4096 chars per key).
const CACHE_GEN_LIMIT = 256;
const CACHE_MAX_KEY_LEN = 4096;
let labelCurr = new Map<string, string>();
let labelPrev = new Map<string, string>();
let msgLabelCurr = new Map<string, string>();
let msgLabelPrev = new Map<string, string>();

function cacheGetLabel(key: string): string | undefined {
  const hit = labelCurr.get(key);
  if (hit !== undefined) return hit;
  const old = labelPrev.get(key);
  if (old !== undefined) {
    if (labelCurr.size >= CACHE_GEN_LIMIT) {
      labelPrev = labelCurr;
      labelCurr = new Map();
    }
    labelCurr.set(key, old);
  }
  return old;
}

function cacheSetLabel(key: string, value: string): void {
  if (key.length > CACHE_MAX_KEY_LEN) return;
  if (labelCurr.size >= CACHE_GEN_LIMIT) {
    labelPrev = labelCurr;
    labelCurr = new Map();
  }
  labelCurr.set(key, value);
}

function cacheGetMsgLabel(key: string): string | undefined {
  const hit = msgLabelCurr.get(key);
  if (hit !== undefined) return hit;
  const old = msgLabelPrev.get(key);
  if (old !== undefined) {
    if (msgLabelCurr.size >= CACHE_GEN_LIMIT) {
      msgLabelPrev = msgLabelCurr;
      msgLabelCurr = new Map();
    }
    msgLabelCurr.set(key, old);
  }
  return old;
}

function cacheSetMsgLabel(key: string, value: string): void {
  if (key.length > CACHE_MAX_KEY_LEN) return;
  if (msgLabelCurr.size >= CACHE_GEN_LIMIT) {
    msgLabelPrev = msgLabelCurr;
    msgLabelCurr = new Map();
  }
  msgLabelCurr.set(key, value);
}

function firstNonWsIndex(text: string): number {
  const len = text.length;
  if (len === 0) return 0;
  const c0 = text.charCodeAt(0);
  if (c0 > 32 && c0 < 128) return 0;
  let i = 0;
  while (i < len) {
    const c = text.charCodeAt(i);
    if (c <= 32) {
      if (c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12) {
        i += 1;
        continue;
      }
      return i;
    }
    if (c < 128) return i;
    if (!WS_CHAR.test(text[i]!)) return i;
    i += 1;
  }
  return len;
}

/// Validates a full broker envelope without allocating a `RelayEnvelope` object or invoking `bareSender`.
function envelopeBody(text: string): string | undefined {
  const trimmed = text.trim();
  const headEnd = trimmed.indexOf("\n");
  if (headEnd < 0) return undefined;
  const head = HEAD.exec(trimmed.slice(0, headEnd).trimEnd());
  if (!head) return undefined;
  const closing = `${CLOSING_PREFIX}${head[1]}]`;
  if (!trimmed.endsWith(closing)) return undefined;
  const bodyEnd = trimmed.length - closing.length;
  if (bodyEnd <= headEnd || trimmed.charCodeAt(bodyEnd - 1) !== 10) return undefined;
  return trimmed.slice(headEnd + 1, bodyEnd).trim();
}

/// The message in `text` when the whole of it is one broker label, closed by its own nonce on the
/// last line; undefined for anything else, which then reads as written. A closing line inside the
/// text never ends it: only the last line does.
export function relayEnvelope(text: string): RelayEnvelope | undefined {
  const start = firstNonWsIndex(text);
  if (start >= text.length || text.charCodeAt(start) !== 91 || !text.startsWith(RELAY_PREFIX, start)) {
    return undefined;
  }
  const trimmed = start === 0 ? text.trimEnd() : text.trim();
  const headEnd = trimmed.indexOf("\n");
  if (headEnd < 0) return undefined;
  const head = HEAD.exec(trimmed.slice(0, headEnd).trimEnd());
  if (!head) return undefined;
  const id = head[1]!;
  const closing = `${CLOSING_PREFIX}${id}]`;
  if (!trimmed.endsWith(closing)) return undefined;
  const bodyEnd = trimmed.length - closing.length;
  // The closing marker is a line of its own; one written inline is the body's own text.
  if (bodyEnd <= headEnd || trimmed.charCodeAt(bodyEnd - 1) !== 10) return undefined;
  const sender = bareSender(head[2]!);
  const env: RelayEnvelope = {
    id,
    sender: sender.name,
    relay: head[3]!.trim(),
    body: trimmed.slice(headEnd + 1, bodyEnd).trim(),
  };
  if (sender.declared) env.declared = true;
  return env;
}

/// `text` without a broker label around it: the message alone, else `text` as written.
export function withoutRelayEnvelope(text: string): string {
  const start = firstNonWsIndex(text);
  if (start >= text.length || text.charCodeAt(start) !== 91 || !text.startsWith(RELAY_PREFIX, start)) {
    return text;
  }
  return envelopeBody(text) ?? text;
}

/// `text` after a whole head, without its closing line when it ends with one; undefined when no
/// whole head starts it.
function afterHead(text: string): string | undefined {
  if (text.charCodeAt(0) !== 91 || !text.startsWith(RELAY_PREFIX)) return undefined;
  const head = HEAD_PREFIX.exec(text);
  if (!head) return undefined;
  const rest = text.slice(head[0].length).trim();
  const closing = `${CLOSING_PREFIX}${head[1]}]`;
  return rest.endsWith(closing) ? rest.slice(0, -closing.length).trim() : rest;
}

/// A one-line preview without the broker's head before the message's first words, nor its
/// closing line after them (a preview of a short message holds both). A preview cut inside the head
/// (acpmux cuts a thread's preview at 120 characters, and a head runs longer: Leo, 2026-11-07, on
/// three "[message 7f70dca3 from … relayed by the lane-gh broker; its te…" lines) holds none of the
/// message: it reads as nothing, and the line falls back to the message itself or its own words.
/// Only a preview is read so: a whole message that starts like a head keeps its words
/// (withoutRelayLabelOfMessage).
export function withoutRelayHead(preview: string): string {
  if (preview.charCodeAt(0) !== 91 || !preview.startsWith(RELAY_PREFIX)) return preview;
  return afterHead(preview) ?? (HEAD_START.test(preview) && !preview.includes('"]') ? "" : preview);
}

/// Single-pass strip for `withoutRelayLabel` / `withoutRelayLabelOfMessage` avoiding double head parsing.
function stripRelayLabel(text: string, start: number, allowCutHead: boolean): string {
  const trimmed = start === 0 ? text.trimEnd() : text.trim();
  const nl = trimmed.indexOf("\n");
  if (nl >= 0) {
    const head = HEAD.exec(trimmed.slice(0, nl).trimEnd());
    if (head) {
      const closing = `${CLOSING_PREFIX}${head[1]}]`;
      if (trimmed.endsWith(closing)) {
        const bodyEnd = trimmed.length - closing.length;
        if (bodyEnd > nl && trimmed.charCodeAt(bodyEnd - 1) === 10) {
          return trimmed.slice(nl + 1, bodyEnd).trim();
        }
      }
      if (start === 0) {
        const rest = text.slice(nl + 1).trim();
        return rest.endsWith(closing) ? rest.slice(0, -closing.length).trim() : rest;
      }
      return text;
    }
  }
  if (start !== 0) return text;
  const after = afterHead(text);
  if (after !== undefined) return after;
  if (allowCutHead && HEAD_START.test(text) && !text.includes('"]')) return "";
  return text;
}

/// Text that may hold the broker's label whole, or only its head, or a head cut short (a queued
/// message's or a chat's preview, which acpmux cuts to a line): the message alone, else nothing
/// when the cut left none of it.
export function withoutRelayLabel(text: string): string {
  const c0 = text.charCodeAt(0);
  if (c0 !== 91 && c0 > 32 && c0 < 128) return text;
  const cached = cacheGetLabel(text);
  if (cached !== undefined) return cached;
  const start = firstNonWsIndex(text);
  if (start >= text.length || text.charCodeAt(start) !== 91 || !text.startsWith(RELAY_PREFIX, start)) {
    return text;
  }
  const res = stripRelayLabel(text, start, true);
  cacheSetLabel(text, res);
  return res;
}

/// A whole message (a transcript row's, never a preview) without the broker's label: the label
/// whole, or a whole head with no closing line (a record cut after it), is left out; anything else,
/// a message whose own words start "[message 1234 from ", reads as written.
export function withoutRelayLabelOfMessage(text: string): string {
  const c0 = text.charCodeAt(0);
  if (c0 !== 91 && c0 > 32 && c0 < 128) return text;
  const cached = cacheGetMsgLabel(text);
  if (cached !== undefined) return cached;
  const start = firstNonWsIndex(text);
  if (start >= text.length || text.charCodeAt(start) !== 91 || !text.startsWith(RELAY_PREFIX, start)) {
    return text;
  }
  const res = stripRelayLabel(text, start, false);
  cacheSetMsgLabel(text, res);
  return res;
}
