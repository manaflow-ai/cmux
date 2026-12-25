/** Presentation of the two agent-mesh notifications that arrive in a transcript.
 *
 * The daemon owns the message text and (in the new protocol) the structured details.  This
 * module only turns that payload into the short collapsed line and its disclosure body.  Keeping
 * the result in a WeakMap matters for the virtualized transcript: unchanged rows are handed back
 * by the snapshot reducer and must not be reparsed on every render.
 */

import { withoutRelayHead, withoutRelayLabel } from "./relayEnvelope";
import { bareSender } from "./senderIdentity";
import type { ThreadNotice } from "./inboxNotice";

export type LaneNoticeKind = "report" | "inbox";
export type LaneNoticeVerdict = "SHIP" | "BLOCK" | "FIX" | "HOLD";

export type LaneNoticeDelivery = {
  readonly sender: string;
  /// The key the sender's chat is asked for by (inboxNotice.ts `senderKey`), when acpmux recorded
  /// who sent it; else `sender`.
  readonly lookup?: string;
  readonly text: string;
  readonly promptId?: string;
  /// acpmux could not verify its sender (senderIdentity.ts): the line's subtle marker.
  readonly unverified?: true;
  /// Its sender's harness family, from its sender record.
  readonly harness?: string;
  /// Its sender's session, from its sender record (the thread's may name another sender's).
  readonly session?: string;
  /// When acpmux recorded it (ms).
  readonly at?: number;
};
export type LaneNoticeThread = {
  readonly id: string;
  readonly sender: string;
  /// The newest sender as acpmux recorded it (inboxNotice.ts `SenderRef`), for a row with no
  /// messages to ask for that chat by.
  readonly senderRecord?: { readonly session?: string; readonly label?: string };
  /// The newest sender's key (`LaneNoticeDelivery.lookup`).
  readonly lookup?: string;
  readonly preview?: string;
  /// The newest message whole, for a thread with no messages (inboxNotice.ts `newest`).
  readonly newest?: string;
  readonly messages?: readonly LaneNoticeDelivery[];
  readonly label?: string;
  readonly promptIds?: readonly string[];
  readonly fromSession?: string;
  readonly fromHarness?: string;
  readonly count?: number;
  /// acpmux could not verify the newest sender (senderIdentity.ts).
  readonly unverified?: true;
  /// The tool's notice the thread is (inboxNotice.ts `ThreadNotice`): one line for its messages.
  readonly notice?: ThreadNotice;
};

export type LaneNotice = {
  readonly kind: LaneNoticeKind;
  readonly preview: string;
  readonly body: string;
  readonly details?: string;
  readonly verdict?: LaneNoticeVerdict;
  readonly threads?: readonly LaneNoticeThread[];
};

export type LaneNoticePayload = {
  readonly name: string;
  readonly text: string;
  readonly raw: string;
  readonly details?: unknown;
  /** The sender's chat (its chip on the line), which a report's `details.session` names again. */
  readonly sessionId?: string;
  /** True when acpmux has classified this payload as a lane report. */
  readonly report?: boolean;
  /** A person's own words (`IncomingMessage.fromPerson`): never a notice. */
  readonly fromPerson?: boolean;
  /** A tool's notice (agentNotice.ts): its own row, never a report or an inbox notice. */
  readonly notice?: unknown;
  /** Structured inbox threads from acpmux's inbox_notice payload. */
  readonly noticeThreads?: readonly { readonly id: string; readonly sender: string }[];
};

const parsed = new WeakMap<object, LaneNotice | undefined>();

const REPORT_HEAD = /^(?:\[[^\]\n]+\]\s*)?lane report:\s*turn\s+(\d+)\s+ended,\s*([^.!\n]+)\.?/i;
/// Its tail: `· turn N, STATE`, a state with its reason after a colon too (`blocked: …`).
const NEW_TURN_TAIL = /(?:^|\s)·\s*turn\s+\d+\s*,\s*[\w -]+(?::[^\n]*)?$/i;
/// The state the header's tail names (`idle`, `blocked: …`, `waiting on …`).
const NEW_TURN_STATE = /(?:^|\s)·\s*turn\s+\d+\s*,\s*(.+?)\s*$/i;
const REVIEW = /Review\s*\([^)]*\):\s*(SHIP|BLOCK|FIX|HOLD)\s+at\s+([0-9a-f]{40})(?![0-9a-f])/i;
const NEW_VERDICT = /^\s*(SHIP|BLOCK|FIX|HOLD)\s+at\s+([0-9a-f]{12,40})(?![0-9a-f])/i;
const FINDING = /^\s*\[P([123])\]\s+(.+)$/i;
const INBOX_HEAD = /^(?:\[inbox\]\s+)?New messages from other agents(?:\s+in\s+\d+\s+threads?)?\.?/i;
/// A thread named in the text, `(thread ID)`: an id may hold spaces (`topic:picker plan`).
const THREAD = /\(thread\s+([^)\n]*[^)\s])\s*\)/gi;
const FOOTER = /^\s*\(?acpmux sends this[^\n]*\)?\s*$/i;

const FIRST_SENTENCE_RE = /^(.+?[.!?])(?:\s|$)/;
const MULTI_SPACE_RE = /\s+/g;
const LAST_WORD_RE = /\s+\S*$/;
const LEADING_TAG_RE = /^\s*\[[^\]\n]+\]\s*/;
const HEADER_SIG_RE = /^\[([^\]\n]+)\]\s*/;
const LAST_MSG_RE = /^\s*Last message:\s*/i;
const META_LINE_RE = /^(?:Session:|Commits named:)/i;
const SKIP_BODY_RE = /^Session:|^Commits named:|^\(?(?:acpmux sends this)/i;
const IDLE_RE = /^idle$/i;

function firstSentence(text: string): string {
  let line = "";
  const len = text.length;
  let start = 0;
  while (true) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    const part = text.slice(start, end).trim();
    if (part) {
      line = part;
      break;
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  const sentence = FIRST_SENTENCE_RE.exec(line)?.[1] ?? line;
  const compact = sentence.trim().replace(MULTI_SPACE_RE, " ");
  if (compact.length <= 120) return compact;
  return compact.slice(0, 120).replace(LAST_WORD_RE, "").trim() || compact.slice(0, 120);
}

/// What a report's Details hold that its card does not already show, as plain lines (never JSON):
/// an empty field (`commits: []`) is no fact, and the session is the sender's chip on the line
/// (IncomingMessageCard.tsx `SenderChip`), which opens that chat. Nothing left: no Details at all
/// (Leo, on Details showing `{"commits": [], "session": "01a2…"}`: "idk what this output is
/// supposed to be trying to do").
function detailsText(value: unknown, legacy: string[], sessionId: string | undefined): string | undefined {
  if (typeof value === "string" && value.trim()) return value.trim();
  if (value && typeof value === "object" && !Array.isArray(value)) {
    const lines: string[] = [];
    for (const [key, field] of Object.entries(value as Record<string, unknown>)) {
      if (field === null || field === undefined || field === "" || field === false) continue;
      if (Array.isArray(field) && !field.length) continue;
      // The lane's session is the line's chip: acpmux sends the sender's own id here.
      if ((key === "session" || key === "sessionId") && sessionId !== undefined) continue;
      const label = DETAIL_LABEL[key] ?? key;
      const shown = Array.isArray(field)
        ? field.map((item) => (typeof item === "string" ? item : JSON.stringify(item))).join(" ")
        : typeof field === "object"
          ? JSON.stringify(field)
          : String(field);
      lines.push(`${label}: ${shown}`);
    }
    return lines.length ? lines.join("\n") : undefined;
  }
  return legacy.length ? legacy.join("\n") : undefined;
}

// l10n-allow: the daemon's protocol field names, as its older text named them, not translated UI labels.
const DETAIL_LABEL: Record<string, string> = { session: "Session", sessionId: "Session", commits: "Commits" };

function reportNotice(message: LaneNoticePayload, legacy: boolean): LaneNotice {
  const text = message.text;
  const lines = text.split("\n");
  const review = REVIEW.exec(text) ?? NEW_VERDICT.exec(text.replace(LEADING_TAG_RE, ""));
  const verdict = review?.[1]?.toUpperCase() as LaneNotice["verdict"] | undefined;
  const sha = review?.[2]?.slice(0, 12);
  let p1 = 0;
  let p2 = 0;
  let p3 = 0;
  let lastMessage: string | undefined;
  let firstBody: string | undefined;
  const legacyDetails: string[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    if (legacy && verdict && line.includes("[")) {
      const m = FINDING.exec(line);
      if (m) {
        const level = m[1];
        if (level === "1") p1 += 1;
        else if (level === "2") p2 += 1;
        else if (level === "3") p3 += 1;
      }
    }
    if (legacy && !verdict) {
      if (lastMessage === undefined && LAST_MSG_RE.test(line)) {
        lastMessage = line.replace(LAST_MSG_RE, "");
      }
      if (i > 0 && firstBody === undefined) {
        const trimmed = line.trim();
        if (trimmed && !SKIP_BODY_RE.test(trimmed) && !FOOTER.test(trimmed)) firstBody = line;
      }
    }
    if (META_LINE_RE.test(line) || FOOTER.test(line)) legacyDetails.push(line);
  }
  let countText = "";
  if (p1) countText = `${p1} P1`;
  if (p2) countText = countText ? `${countText}, ${p2} P2` : `${p2} P2`;
  if (p3) countText = countText ? `${countText}, ${p3} P3` : `${p3} P3`;

  const header = lines[0] ?? "";
  const signature = HEADER_SIG_RE.exec(header);
  const title = signature?.[1] === message.name ? header.slice(signature[0].length) : header;
  // These are the daemon's protocol tokens, not translated UI labels.
  const preview =
    legacy && verdict
      ? `${verdict} at ${sha}${countText ? ` · ${countText}` : ""}`
      : legacy
        ? firstSentence(lastMessage ?? firstBody ?? title)
        : title.replace(NEW_TURN_TAIL, "").trim();
  // acpmux's report (hub/lane_reports.rs `Report::text`): its first line is the line's preview and
  // its turn and state, its next the reply's excerpt. Opened, the card says each once: no header
  // again, no excerpt that only repeats the headline, and the state only when it is news (a lane
  // that is not just idle).
  const state = legacy ? undefined : NEW_TURN_STATE.exec(title)?.[1]?.trim();
  const normalizedPreview = legacy ? "" : preview.replace(MULTI_SPACE_RE, " ").trim();
  const bodyLines: string[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const mapped =
      i === 0
        ? legacy
          ? ""
          : state === undefined
            ? title
            : IDLE_RE.test(state)
              ? ""
              : `${state.charAt(0).toUpperCase()}${state.slice(1)}.`
        : lines[i]!.replace(LAST_MSG_RE, "");
    if (!legacy && i > 0 && mapped.replace(MULTI_SPACE_RE, " ").trim() === normalizedPreview) continue;
    if (META_LINE_RE.test(mapped) || FOOTER.test(mapped)) continue;
    bodyLines.push(mapped);
  }
  // A report of its headline alone says it once in its card too.
  const body = bodyLines.join("\n").trim() || (legacy ? "" : preview);
  const details = detailsText(message.details, legacyDetails, message.sessionId);
  return {
    kind: "report",
    preview,
    body,
    ...(verdict ? { verdict } : {}),
    ...(details ? { details } : {}),
  };
}

const INBOX_LINE_RE =
  /^-\s+(?:\[blocker\]\s+)?(\d+)\s+new\s+in\s+(.+?)\s+from\s+(.+?)(?:\s*:\s*(.*?))?\s*\(thread\s+([^)\n]*[^)\s])\s*\)/i;
const COMMA_OUTSIDE_PARENS_RE = /,\s*(?![^()]*\))/;
const NEXT_BULLET_RE = /^\s*-\s+/;
const QUOTE_BODY_RE = /^\s*>\s?(.*)$/;
const SIGNED_LINE_RE = /^([^:]+):\s+(.+)$/;
const THREAD_ID_PREFIX_RE = /^(?:from|declared):/;

function inboxNotice(message: LaneNoticePayload): LaneNotice {
  const threads: LaneNoticeThread[] = [...(message.noticeThreads ?? [])];
  const threadIndex = new Map<string, number>();
  const structuredIds = new Set<string>();
  for (let i = 0; i < threads.length; i += 1) {
    const id = threads[i]!.id;
    if (!threadIndex.has(id)) threadIndex.set(id, i);
    structuredIds.add(id);
  }
  // Structured thread ids are authoritative; the text repeats them for older clients.
  const lines = message.text.split("\n");
  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index]!.trim();
    if (!line.startsWith("-")) continue;
    const match = INBOX_LINE_RE.exec(line);
    if (!match) continue;
    const [, countText, , fromText, inlinePreview, rawId] = match;
    const id = rawId!;
    // An older acpmux wrote what it could not verify into the name ("lane (self-declared,
    // unauthenticated)"): the line names it bare and marks it (senderIdentity.ts). That suffix
    // holds a comma, so the senders split only on a comma outside parentheses.
    const rawNames = fromText!.split(COMMA_OUTSIDE_PARENS_RE);
    const senderNames: string[] = [];
    let lastDeclared = false;
    for (let i = 0; i < rawNames.length; i += 1) {
      const parsedSender = bareSender(rawNames[i]!);
      if (parsedSender.name) {
        senderNames.push(parsedSender.name);
        lastDeclared = Boolean(parsedSender.declared);
      }
    }
    const senderSet = senderNames.length > 4 ? new Set(senderNames) : undefined;
    const unverified = lastDeclared ? ({ unverified: true } as const) : {};
    // A thread acpmux named (`noticeThreads`) keeps its sender; the line only repeats it for older
    // clients, so a name read back from it never replaces it.
    const at = threadIndex.get(id);
    const existing = at !== undefined ? threads[at] : undefined;
    const structured = structuredIds.has(id) ? existing?.sender : undefined;
    const lineSender = structured ?? senderNames[senderNames.length - 1] ?? "inbox";
    const deliveries: LaneNoticeDelivery[] = [];
    // A relayed message's preview holds the broker's head first, often cut inside it: the message
    // alone, or nothing when the cut left none of it (relayEnvelope.ts).
    const inline = withoutRelayHead(inlinePreview?.trim() ?? "");
    if (inline) {
      deliveries.push({ sender: lineSender, text: inline, ...unverified });
    } else {
      let current: LaneNoticeDelivery | undefined;
      const flush = () => {
        // A quoted message the broker relayed: the message alone (relayEnvelope.ts).
        if (current) deliveries.push({ ...current, text: withoutRelayLabel(current.text) });
        current = undefined;
      };
      for (let next = index + 1; next < lines.length && !NEXT_BULLET_RE.test(lines[next]!); next += 1) {
        const body = QUOTE_BODY_RE.exec(lines[next]!);
        if (!body) continue;
        const content = body[1]!.trimEnd();
        if (!content.trim()) {
          if (current) current = { ...current, text: `${current.text}\n` };
          continue;
        }
        const signed = SIGNED_LINE_RE.exec(content.trimStart());
        const signer = signed ? bareSender(signed[1]!) : undefined;
        if (signed && signer && (senderSet ? senderSet.has(signer.name) : senderNames.includes(signer.name))) {
          flush();
          current = {
            sender: signer.name,
            text: signed[2]!.trim(),
            ...(signer.declared && ({ unverified: true } as const)),
          };
        } else if (current) {
          current = { ...current, text: `${current.text}\n${content}` };
        } else {
          current = { sender: lineSender, text: content.trim(), ...unverified };
        }
      }
      flush();
    }
    const messages = deliveries.length ? deliveries : existing?.messages;
    const sender =
      structured ??
      messages?.[messages.length - 1]?.sender ??
      senderNames[senderNames.length - 1] ??
      existing?.sender ??
      id.replace(THREAD_ID_PREFIX_RE, "");
    const preview = messages?.[messages.length - 1]?.text ?? existing?.preview;
    const next: LaneNoticeThread = {
      id,
      sender,
      ...(preview ? { preview } : {}),
      ...(messages?.length ? { messages } : {}),
      ...unverified,
    };
    if (at !== undefined) threads[at] = { ...threads[at], ...next };
    else {
      threadIndex.set(id, threads.length);
      threads.push(next);
    }
    // The line's count may exceed the number of preview lines when older clients only expose a
    // single preview. Keep that one delivery; the count remains in the wrapper text.
    void countText;
  }
  if (!threads.length) {
    for (const match of message.text.matchAll(THREAD)) {
      const id = match[1]!;
      if (threadIndex.has(id)) continue;
      const sender = id.replace(THREAD_ID_PREFIX_RE, "").split("/pr:")[0]!;
      threadIndex.set(id, threads.length);
      threads.push({ id, sender });
    }
  }
  // The batch head supplies its localized count. A member previews who wrote, not the harness's instructions.
  let preview: string;
  if (threads.length) {
    const uniqueSenders = new Set<string>();
    for (let i = 0; i < threads.length; i += 1) {
      const s = threads[i]!.sender;
      if (s) uniqueSenders.add(s);
    }
    preview = [...uniqueSenders].join(", ");
  } else {
    preview = firstSentence(message.text);
  }
  return { kind: "inbox", preview, body: message.text.trim(), ...(threads.length ? { threads } : {}) };
}

export function laneNotice(message: LaneNoticePayload): LaneNotice | undefined {
  if (!message || typeof message !== "object") return undefined;
  // A person's own words are never a notice, whatever they look like: a notice shows only part of
  // its text, and a guest's prompt runs whole (incomingMessage.ts `fromPerson`).
  if (message.fromPerson) return undefined;
  // A tool's notice draws its own title and body (IncomingMessageCard.tsx), whatever its text says.
  if (message.notice) return undefined;
  const cached = parsed.get(message as object);
  if (cached !== undefined || parsed.has(message as object)) return cached;
  const text = message.text.trim();
  const legacy = REPORT_HEAD.exec(text);
  const report = Boolean(message.report) || Boolean(legacy) || NEW_TURN_TAIL.test(text.split("\n", 1)[0] ?? "");
  const isInbox = INBOX_HEAD.test(text) || INBOX_HEAD.test(message.raw.trim()) || message.name === "inbox";
  const result = isInbox ? inboxNotice(message) : report ? reportNotice(message, Boolean(legacy)) : undefined;
  parsed.set(message as object, result);
  return result;
}
