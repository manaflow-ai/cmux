// Why a prompt was not sent, as the person can act on it (Leo 2026-10-21: a failed send read
// "Not sent: trust.pending: answer the trust question for the folder first", and every failed
// message had its own Retry, Edit, Remove and Details). The cause comes from the refusal's
// reason and code (direct.ts copies acpmux's `data.reason` and `data.code` onto the error and the
// prompt's delivery), never from its words; the words and the code stay for Details.
import { translate } from "./i18n";
import { PrefixFlatCache } from "./conversation/prefixFlatMap";
import { DATE } from "./conversation/turns";
import type { ComposerAttachment } from "./attachments";
import type { AcpmuxRow } from "./model";
import { errorMessage } from "./transportErrors";
import { peerLinkFailure, peerLinkLine } from "./hostLine";

/// The causes the failure card names in its own words, with their own way out.
export type SendCause =
  | "trust-pending"
  | "trust-untrusted"
  | "pane"
  | "too-large"
  | "host-away"
  | "attachment"
  | "other";

type CauseFields = { code?: unknown; reason?: unknown } | null | undefined;

const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);

/// The cause of a refusal, or of a failed prompt's delivery record.
export function sendCause(fields: CauseFields): SendCause {
  const reason = text(fields?.reason);
  if (reason === "attachment.failed") return "attachment";
  // The reasons acpmux's trust gate writes (trust_gate.rs), as isTrustRefusal reads them.
  if (reason === "trust.pending") return "trust-pending";
  if (reason === "trust.untrusted") return "trust-untrusted";
  // More than one message carries (`rpc::MAX_MESSAGE_BYTES`): the same prompt is refused again.
  if (reason === "message.too_large") return "too-large";
  // A request the pane's host would not take is the pane's bug, not something the person did.
  const code = text(fields?.code);
  if (code === "transport.intent_invalid") return "pane";
  // acpmux was still starting or reconnecting when the send's wait for it ran out
  // (sendWhenReady.ts): a plain sentence and Retry, never the transport's words or restart advice.
  if (code === "native.not_connected" || code === "native.timed_out") return "host-away";
  return "other";
}

/// A trust cause: Trust folder fixes it, and Retry waits while the folder's question is open.
export const isTrustCause = (cause: SendCause) => cause === "trust-pending" || cause === "trust-untrusted";

/// A failed upload needs replacement. A prompt too large to send is refused again, so its way
/// out is Edit (Leo, 2026-10-31: "this is completely hardlocked bc of message size").
export const retryHelps = (cause: SendCause) => cause !== "too-large" && cause !== "attachment";

/// Whether a send that did not get there goes again by itself, its row keeping the pending look
/// (PendingSteer.tsx) with no Not sent line, until it does (Leo, 2026-11-24: "i dont ever want to see these, it should
/// just fix itself automtically. recovery for this stuff is wack"). Yes for every failure of the way
/// there: no answer from acpmux in time (`timeout`), the pane's link to it (`native.*`, a closed
/// socket), the chat's machine link (`peer_unreachable`), acpmux or the agent too busy for now. A
/// prompt that goes again keeps its prompt id, which acpmux runs once, so a copy it took already
/// runs no second turn. No for a refusal that would come back the same (too large, the folder's
/// trust question, a request the pane got wrong, a gesture, any other refusal): its row says why in
/// one line.
export function sendRetriesItself(
  fields: { code?: unknown; reason?: unknown; error?: unknown } | null | undefined,
): boolean {
  if (!fields) return false;
  const reason = text(fields.reason);
  if (reason === "trust.pending" || reason === "trust.untrusted" || reason === "message.too_large") return false;
  const code = text(fields.code);
  if (code === "transport.intent_invalid") return false;
  if (code === "native.not_connected" || code === "native.timed_out") return true;
  // acpmux ran out of its answer bound while it prepared the prompt (rpc.rs `deadline_exceeded`,
  // `retryable`): the same prompt goes on the next try (Leo, 2026-11-30: "and this doesnt disappear").
  if (reason === "deadline_exceeded") return true;
  if (code === "timeout" || code === "transport.closed" || code?.startsWith("native.")) return true;
  if (reason === "peer_unreachable" || reason === "peer_disconnected") return true;
  const errText = text(fields.error);
  if (errText && errText.startsWith("peer") && peerLinkFailure(errText)) return true;
  if ((code !== undefined && BUSY_CODE.test(code)) || (reason !== undefined && BUSY_CODE.test(reason))) return true;
  return errText !== undefined && CLOSED_WORDS.test(errText);
}
/// A refusal for want of room right now, which passes by itself: an overloaded provider, a busy host.
const BUSY_CODE = /overload|capacity|rate_limit|busy|unavailable/i;

/// The bytes an attachment puts in the prompt: its base64 or its text.
const promptBytes = (attachment: ComposerAttachment) => (attachment.data?.length ?? 0) + (attachment.text?.length ?? 0);

/// A prompt too large to send: the attachment that takes the most of it, by name, when one does.
function tooLargeText(attachments: readonly ComposerAttachment[]): string {
  let largest: ComposerAttachment | undefined;
  let maxBytes = 0;
  for (let i = 0; i < attachments.length; i++) {
    const attachment = attachments[i]!;
    const bytes = promptBytes(attachment);
    if (bytes > maxBytes) {
      maxBytes = bytes;
      largest = attachment;
    }
  }
  return largest
    ? translate("prompt.failure.tooLargeFile", { name: largest.name })
    : translate("prompt.failure.tooLarge");
}

/// The pane's connection to the agent was closed when it sent: the browser's own words ("WebSocket is
/// not open: readyState 3 (CLOSED)") or the bridge's `transport.closed`, which read as "The app refused
/// this request". Both say the connection is not open, and Retry is the way on (new-user journeys, F4).
const CLOSED_WORDS = /WebSocket is (?:not open|closed)|readyState \d|\bsocket (?:is )?closed\b/i;
function connectionClosed(error: unknown, fields: { code?: unknown } | undefined): boolean {
  if (text(fields?.code) === "transport.closed") return true;
  const message = error instanceof Error ? error.message : typeof error === "string" ? error : undefined;
  return message !== undefined && CLOSED_WORDS.test(message);
}

/// The failed prompt's one sentence. `retried`: a Retry that was refused again says "Still"
/// (hq#2569 item 5), so the click visibly did something. `attachments`: the prompt's, so a prompt
/// too large to send names the one to take out.
export function failedSendText(
  error: unknown,
  retried: boolean,
  attachments: readonly ComposerAttachment[] = [],
): string {
  const fields = error && typeof error === "object" ? (error as { code?: unknown; reason?: unknown }) : undefined;
  if (fields?.reason === "credentials.claude_login_busy") return translate("prompt.failure.claudeLoginBusy");
  switch (sendCause(fields)) {
    case "trust-pending":
      return translate("prompt.failure.trustPending");
    case "trust-untrusted":
      return translate("prompt.failure.trustUntrusted");
    case "pane":
      // The pane's bug, not the person's: logged for its report, as errorMessage logs it.
      console.error("agent pane: the host refused a request", error);
      // retry-prompt-ok: "Not sent. Try again.": sending the prompt again is a paid model request.
      return translate(retried ? "prompt.failure.paneAgain" : "prompt.failure.pane");
    case "too-large":
      return tooLargeText(attachments);
    case "host-away":
      // A kept prompt that waited for the agent service is quiet: "Not sent" and its Retry, never
      // that the service is slow or that the message is kept (Leo, 2026-11-12: "STOP F---ING
      // SHOWING THESE F---ING MESSAGES"). The host line already says when the service is away.
      return translate("prompt.failure.hostAway");
    default:
      break;
  }
  // A refusal for want of a gesture names that (the generic refusal's text is about a pick):
  // posted input is never the person's (cx-ocdz), and the Retry click is.
  // A chat's machine that is not reachable is said in plain words, never as acpmux's own text (a
  // `peer_unreachable:` code, its link state and a command to run; hostLine.ts).
  const peer = peerLinkFailure(error);
  const reason =
    text(fields?.code) === "transport.gesture_required"
      ? translate("prompt.gestureReason")
      : peer
        ? peerLinkLine(peer, translate)
        : connectionClosed(error, fields)
          ? translate("error.notOpen")
          : withoutCode(errorMessage(error), text(fields?.reason) ?? text(fields?.code));
  return translate(retried ? "prompt.stillNotSent" : "prompt.notSent", {
    reason: reason || translate("transport.refused"),
  });
}

/// The line a send that went back to the composer says in the transcript, or nothing. A send that
/// waited for the agent service and gave up (`host-away`: acpmux restarting, the app's connection
/// going) says nothing there: its words are back in the composer, the pane's own host line says
/// the service is away, and acpmux may well have the prompt already (its journal sends a lost one
/// again under the same id), so "Not sent yet" was wrong as often as right (Leo, 2026-11-12:
/// "Stop showing these messages"). A failed row keeps its sentence and Retry.
export function heldSendNotice(error: unknown, attachments: readonly ComposerAttachment[] = []): string | undefined {
  const fields = error && typeof error === "object" ? (error as { code?: unknown; reason?: unknown }) : undefined;
  if (sendCause(fields) === "host-away") return undefined;
  return failedSendText(error, false, attachments);
}

/// acpmux words a refusal `<code>: <words>`: the words without the code the error already names.
function withoutCode(message: string, code: string | undefined): string {
  if (!code || message.length <= code.length || message.charCodeAt(code.length) !== 58 || !message.startsWith(code)) {
    return message;
  }
  return message.slice(code.length + 1).trim() || message;
}

/// Failed prompts in a row that failed for the same cause: one card, under the last of them.
export type FailedRun = { rowIds: readonly string[] };

const failedPrompt = (row: AcpmuxRow) => row.kind === "user" && row.failed === true && !row.received && !row.incoming;
type Failure = { id: string; key: string; joins: boolean };
const NO_FAILURE: readonly Failure[] = [];
const failedReads = new PrefixFlatCache<AcpmuxRow, Failure>((row, index, rows) => {
  if (!failedPrompt(row)) return NO_FAILURE;
  let before = index - 1;
  while (before >= 0 && rows[before]!.kind === DATE) before -= 1;
  return [{ id: row.id, key: runKey(row), joins: before >= 0 && failedPrompt(rows[before]!) }];
});

/// What makes two failures the same: acpmux's reason and the code, else the refuser's own words.
function runKey(row: AcpmuxRow): string {
  const delivery = row.delivery;
  if (delivery) {
    const { reason, code, error } = delivery;
    if (reason || code) return `${reason ?? ""}\u0000${code ?? ""}`;
    if (error !== undefined) return `\u0001${error}`;
  }
  return `\u0001${row.error ?? row.id}`;
}

/// The run each failed prompt of the transcript is in. Only date lines may sit between two
/// prompts of a run; any other row (a reply, a sent prompt) ends it. `previous` comes back when
/// the runs are the same, so the card's context does not change on every streamed snapshot.
export function failedRuns(
  rows: readonly AcpmuxRow[],
  previous?: ReadonlyMap<string, FailedRun>,
): ReadonlyMap<string, FailedRun> {
  // Only the failed prompts, from a pass that reads only the rows a snapshot changed
  // (conversation/prefixFlatMap.ts); each says whether it follows another with only date lines between.
  const items = failedReads.read(rows).items;
  if (items.length === 0) return previous && previous.size === 0 ? previous : new Map<string, FailedRun>();
  const runs = new Map<string, FailedRun>();
  let run: { key: string; rowIds: string[] } | undefined;
  for (let i = 0; i < items.length; i++) {
    const failure = items[i]!;
    if (!failure.joins) run = undefined;
    if (run?.key !== failure.key) run = { key: failure.key, rowIds: [] };
    run.rowIds.push(failure.id);
    runs.set(failure.id, run);
  }
  if (previous && previous.size === runs.size) {
    let same = true;
    for (const [id, entry] of runs) {
      const was = previous.get(id)?.rowIds;
      const cur = entry.rowIds;
      if (!was || was.length !== cur.length) {
        same = false;
        break;
      }
      for (let j = 0; j < cur.length; j++) {
        if (was[j] !== cur[j]) {
          same = false;
          break;
        }
      }
      if (!same) break;
    }
    if (same) return previous;
  }
  return runs;
}
