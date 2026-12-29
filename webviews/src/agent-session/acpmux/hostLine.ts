// What the line above the composer says when the pane cannot reach its chat, and when it says it.
//
// Leo, 2026-10-30, on a red card that read "peer_unreachable: <host> (reconnecting, last seen 10s
// ago: WebSocket protocol error: Handshake not finished); the request was not sent; run `acpmux host
// ls` and retry after the peer reconnects": "it was literally just loading. Then it gave me that red
// message, like I could have done something. But no, it was just a slow connection.
// So, like, that's not the right time to be showing that kind of message."
//
// So: a chat whose machine is connecting, reconnecting or slow shows nothing (the prompt stays in
// the composer and goes once the machine answers); a line shows only once the person can act on
// it, and then in plain words. acpmux's own words (a `snake_case:` code, link state, a CLI command
// to run) are for its CLI and logs: the composer never shows them, only its Details disclosure does.
import type { Translate } from "./i18n";
import { NativeError } from "./nativeError";
import { knownRefusalText } from "./transportErrors";

/// How long a chat's machine may stay unreachable (reconnecting, or never reached yet) before the
/// pane says so. acpmux never stops reconnecting a peer; two minutes without a link means the machine
/// is really gone (asleep, off the network), not a slow connection, so the person may want to act.
export const PEER_LINK_DEADLINE_MS = 120_000;

export type PeerLinkFailure = {
  /// The machine's name, when acpmux says it (a forwarded refusal names none, `redact.rs`).
  peer?: string;
  /// The machine's link state when the request failed (`peer_link.rs` `PeerState::as_str`).
  peerState?: string;
};

const UNICODE_WS = /\s/;

function isWordChar(c: number): boolean {
  return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 95;
}

function isSpaceAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c < 128) return c === 32 || (c >= 9 && c <= 13);
  return UNICODE_WS.test(text[index]!);
}

/// acpmux's reasons for a request that failed because the chat's machine is not reachable now
/// (`peer_link.rs` `unreachable_error`, `peer.rs` `fail_link_requests`). The daemon keeps
/// reconnecting such a machine on its own.
function isPeerLinkReason(reason: unknown): boolean {
  return reason === "peer_unreachable" || reason === "peer_disconnected";
}

function isCodedPeerLinkMessage(message: string): boolean {
  const len = message.length;
  if (len < 16 || !message.startsWith("peer")) return false;
  const sep = message.charCodeAt(4);
  if (sep !== 95 && sep !== 32) return false;
  if (message.startsWith("unreachable", 5)) return len === 16 || !isWordChar(message.charCodeAt(16));
  if (len >= 17 && message.startsWith("disconnected", 5)) return len === 17 || !isWordChar(message.charCodeAt(17));
  return false;
}

function parseDescribedPeer(message: string): { peer: string; peerState: string } | undefined {
  if (!message.startsWith("peer_unreachable: ")) return undefined;
  const len = message.length;
  let i = 18;
  while (i < len) {
    const c = message.charCodeAt(i);
    if (c === 40 || c === 59 || isSpaceAt(message, i)) break;
    i += 1;
  }
  if (i === 18 || i + 2 >= len || message.charCodeAt(i) !== 32 || message.charCodeAt(i + 1) !== 40) return undefined;
  const stateStart = i + 2;
  let j = stateStart;
  while (j < len) {
    const c = message.charCodeAt(j);
    if (c < 97 || c > 122) break;
    j += 1;
  }
  if (j === stateStart || (j < len && isWordChar(message.charCodeAt(j)))) return undefined;
  return { peer: message.slice(18, i), peerState: message.slice(stateStart, j) };
}

function fieldsOf(error: unknown): Record<string, unknown> | undefined {
  return error && typeof error === "object" ? (error as Record<string, unknown>) : undefined;
}

/// The request failed because the chat's machine is not reachable now (acpmux `peer_unreachable` or
/// `peer_disconnected`), read from the error's reason (direct.ts copies `data.reason` there), its
/// data, or acpmux's message code; undefined for every other failure.
export function peerLinkFailure(error: unknown): PeerLinkFailure | undefined {
  const fields = fieldsOf(error);
  const data = fields ? fieldsOf(fields.data) : undefined;
  const reason = typeof fields?.reason === "string" ? fields.reason : data?.reason;
  const message = typeof fields?.message === "string" ? fields.message : typeof error === "string" ? error : "";
  if (!isPeerLinkReason(reason) && !isCodedPeerLinkMessage(message)) return undefined;
  const dataPeer = typeof data?.peer === "string" && data.peer ? data.peer : undefined;
  const dataState = typeof data?.peerState === "string" && data.peerState ? data.peerState : undefined;
  // A bridge that kept only the message still says the machine and its link state there
  // (`peer_link.rs` `describe`: `peer_unreachable: NAME (STATE, last seen …)`).
  let peer = dataPeer;
  let peerState = dataState;
  if (!peer || !peerState) {
    const described = parseDescribedPeer(message);
    if (described) {
      if (!peer) peer = described.peer;
      if (!peerState) peerState = described.peerState;
    }
  }
  const failure: PeerLinkFailure = {};
  if (peer) failure.peer = peer;
  if (peerState) failure.peerState = peerState;
  return failure;
}

/// Whether a failure of the chat's machine link is said after it has lasted `failingForMs`: never
/// while the machine is slow, restarting or asleep, else once it has been unreachable past
/// ``PEER_LINK_DEADLINE_MS``.
///
/// `asleep`: the account says the machine is a Cloud machine that is paused or resuming
/// (cloudMachines.ts `cloudMachineAsleep`). That is not a machine that is gone: it is never said,
/// however long it lasts, since a send wakes it (Cloud machines pause on their own when idle and
/// between tool calls, cmux-platform docs/agent-turn-sleep.md).
export function peerLinkFailureShows(failure: PeerLinkFailure, failingForMs: number, asleep = false): boolean {
  if (asleep) return false;
  const state = failure.peerState;
  /// A peer link state in which the machine is on its way up or merely slow, never gone
  /// (`peer_link.rs` `PeerState`): `connecting` is acpmux's first attempt, still in flight;
  /// `degraded` is an open socket whose handshake has not finished or a ping that went unanswered;
  /// `restarting` is a daemon that announced its restart and reconnects at once. The pane never says
  /// anything while a machine is in one of these. (A first attempt that failed is `offline`, and a
  /// link lost after it was up is `reconnecting`: those are said past the deadline.)
  if (state === "connecting" || state === "degraded" || state === "restarting") return false;
  return failingForMs >= PEER_LINK_DEADLINE_MS;
}

/// acpmux's own words, which the composer never shows: a `snake_case:` or `dotted.code:` prefix
/// (`peer_unreachable: …`, `spawn.failed: …`), a command in backticks, or an instruction to run one.
const RAW_CODE = /(^|[\s(])[a-z][a-z0-9]*(?:[._][a-z0-9]+)+:/;
const CLI_TEXT = /`[^`]+`|\b(?:run|try) (?:`|acpmux\b|cmux\b)|\bacpmux (?:host|peer|doctor|ls|status|web)\b/i;
const PROTOCOL_TEXT = /\b(?:WebSocket protocol|JSON-RPC|errno|ECONN[A-Z]+|EPIPE|ETIMEDOUT)\b/;

/// Whether `text` carries acpmux's or the transport's own words: a code, a CLI command or protocol
/// detail. Such text goes behind the line's Details, never on it.
export function isRawDaemonText(text: string): boolean {
  if (text.indexOf(":") !== -1 && (text.indexOf("_") !== -1 || text.indexOf(".") !== -1) && RAW_CODE.test(text)) {
    return true;
  }
  return CLI_TEXT.test(text) || PROTOCOL_TEXT.test(text);
}

/// The plain line for a chat whose machine is not reachable, naming the machine when it is known.
export function peerLinkLine(failure: PeerLinkFailure, t: Translate, machineName?: string): string {
  const machine = failure.peer ?? machineName;
  return machine ? t("host.peerUnreachable", { machine }) : t("host.peerUnreachableUnnamed");
}

export type HostLineText = {
  /// The one plain line.
  line: string;
  /// The failure in acpmux's own words, shown only behind the line's Details; absent when the line
  /// already says all of it.
  detail?: string;
};

function trimFast(value: string): string {
  if (value.length === 0) return value;
  const first = value.charCodeAt(0);
  const last = value.charCodeAt(value.length - 1);
  return first > 32 && first < 128 && last > 32 && last < 128 ? value : value.trim();
}

/// The line for a failure the pane says, in plain words. The chat's machine is named when acpmux or
/// the handshake names it (`machineName`). Only words already written for the person stand on the
/// line: the app's localized refusal (a native reply with its code, AgentPaneStrings.swift
/// `userMessage`: "Quit cmux NIGHTLY, then try again."), the pane's own (a chat too large to open, a
/// refusal transportErrors.ts words). Anything else ("Failed to fetch", "Error: …", acpmux's codes,
/// commands and protocol text) reads "Can't reach the agent service." and waits behind Details.
export function hostLineText(error: unknown, message: string, t: Translate, machineName?: string): HostLineText {
  const peer = peerLinkFailure(error) ?? (error !== message ? peerLinkFailure(message) : undefined);
  const raw = trimFast(message);
  if (peer) {
    const line = peerLinkLine(peer, t, machineName);
    return raw && raw !== line ? { line, detail: raw } : { line };
  }
  if (!raw) return { line: t("host.unavailable") };
  const written =
    raw === t("host.tooLarge") ||
    raw === knownRefusalText(error) ||
    // Only the app's handshake refusal (AgentPaneHandshakeReply.swift, code host_unavailable) carries
    // a localized line; other coded native errors (a protocol failure's `native.invalid_request`) keep
    // their raw text, so they go behind Details.
    (error instanceof NativeError && error.code === "host_unavailable" && error.message === raw);
  if (written && !isRawDaemonText(raw)) return { line: raw };
  return { line: t("host.unavailable"), detail: raw };
}
