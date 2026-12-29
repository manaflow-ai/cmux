import { translate } from "../i18n";
import { sameJson } from "../sameJson";
import type { SubagentRetryNotice } from "../subagents/retryState";
import { queuedAuthor, type Participant } from "../multiplayer/participants";
import type {
  AcpmuxRow,
  PromptImage,
  PromptContentPart,
  QueuedPrompt,
  QueuedPromptImage,
  PromptDelivery,
  PromptDeliveryHop,
} from "../model";
import {
  attachmentBlocks,
  attachmentSource,
  promptBlocks,
  promptText,
  type AttachmentSource,
  type ComposerAttachment,
} from "../attachments";
import { inlinePrompt, recordedPromptParts, stripFileDisplay } from "../inlinePrompt";
import { knownImageSize } from "../conversation/imageEntries";
import { shownPrompt } from "../pastedText";
import { frameTextOf, imageNames } from "../composer/videoPrompt";
import { incomingPrompt, type IncomingContext, type IncomingMessage } from "../conversation/incomingMessage";
import type { InboxNotice } from "../conversation/inboxNotice";
import { withoutRelayEnvelope, withoutRelayLabel, withoutRelayLabelOfMessage } from "../conversation/relayEnvelope";
import { bareSender, provenanceAuthenticated } from "../conversation/senderIdentity";

export function failedSteerDelivery(delivery: PromptDelivery, error: string): PromptDelivery {
  return { ...delivery, state: "failed", failedAt: Date.now(), hop: "acpmux", error };
}

/// A rebuild may start before a refusal that released this prompt ID.
/// The earlier echo must never claim the later resubmission's row.
export function priorPromptKey(key: string | undefined, seq: number): string | undefined {
  if (key?.startsWith("user-") && Number(key.slice(5)) > seq) return undefined;
  return key;
}

/// A rejected steer cannot carry a later resubmission into a hidden row.
/// Keep its original echo by the notice, without the waiting badge.
export function retireRefusedSteer(
  id: string,
  rows: Map<string, AcpmuxRow>,
  steers: Map<string, string>,
  prompts: Map<string, string>,
  waiting: readonly { rowId: string; promptId?: string }[],
  late: string[],
): [typeof waiting, string[]] {
  const key = steers.get(id);
  if (!key) return [waiting, late];
  steers.delete(id);
  if (prompts.get(id) === key) prompts.delete(id);
  const row = rows.get(key);
  if (row?.steer) {
    rows.set(key, {
      ...row,
      steer: undefined,
      steerOverReply: undefined,
      steerPromptId: undefined,
      version: row.version + 1,
    });
  }
  let nextWaiting = waiting;
  for (let i = 0; i < waiting.length; i += 1) {
    if (waiting[i]!.rowId === key) {
      nextWaiting = waiting.filter((w) => w.rowId !== key);
      break;
    }
  }
  let nextLate = late;
  for (let i = 0; i < late.length; i += 1) {
    if (late[i] === key) {
      nextLate = late.filter((rowId) => rowId !== key);
      break;
    }
  }
  return [nextWaiting, nextLate];
}

/// A refused correction after a restart can be missing context. Its daemon
/// diagnostic is for logs. Give the same resend advice on both delivery paths.
export function refusalMessage(msg: { errorCode?: unknown; error?: unknown }, queued: boolean): string {
  if (msg.errorCode === "correction_unconfirmed") return translate("queue.correctionUnconfirmed");
  if (msg.errorCode === "correction_incomplete") return translate("queue.correctionIncomplete");
  const reason = typeof msg.error === "string" && msg.error ? msg.error : translate("transport.refused");
  return queued ? translate("queue.promptRefused", { reason }) : reason;
}

/// A queue row's entry. acpmux's ask to resume a failed subagent (`retry`) comes from its `queued`
/// record (`subagentRetryNotice`) or a listing (`listedRetry`); every rebuild of the entry passes it on.
export function queuedEntry(
  id: string,
  prompt: string,
  next: boolean,
  sending = false,
  images?: readonly QueuedPromptImage[],
  message?: IncomingMessage,
  author?: Participant,
  inlineParts?: PromptContentPart[],
  retry?: SubagentRetryNotice,
  hold: Hold = {},
  inbox?: InboxNotice,
): QueuedPrompt {
  return {
    id,
    prompt,
    ...(next ? { next } : {}),
    ...(sending ? { sending } : {}),
    ...(images?.length ? { images: [...images] } : {}),
    ...(message ? { message } : {}),
    ...(inbox && !message ? { inbox } : {}),
    ...(author ? { author } : {}),
    ...(inlineParts?.length ? { inlineParts } : {}),
    ...(retry && !message && !inbox && !author ? { retry } : {}),
    ...(hold.awaitingOwner ? { awaitingOwner: true } : {}),
    ...(hold.revision !== undefined ? { revision: hold.revision } : {}),
    ...(hold.awaitingOwner && hold.updating ? { updating: true } : {}),
    ...(hold.awaitingOwner && hold.listedRevision !== undefined ? { listedRevision: hold.listedRevision } : {}),
    ...(hold.awaitingOwner && hold.turnId ? { turnId: hold.turnId } : {}),
  };
}

/// The provenance kinds acpmux sets on its own prompts to the chat's agent (acpmux
/// hub/queue_origin.rs `ACPMUX_KINDS`, which lists them as `origin: "acpmux"`): a record the pane reads
/// before a listing says so draws as one already.
const ACPMUX_KINDS: ReadonlySet<string> = new Set([
  "surge_digest",
  "subagent_retry",
  "subagent_resume",
  "turn_cap",
  "announcement",
  "auto_resume",
  "offer_result",
]);

/// Which of acpmux's own prompts a `queued` record is (its `_meta.provenance` kind), or undefined
/// for the person's prompt and another agent's message.
export function systemKindOf(msg: { _meta?: { provenance?: unknown } } | undefined): string | undefined {
  const kind = (msg?._meta?.provenance as { kind?: unknown } | undefined)?.kind;
  return typeof kind === "string" && ACPMUX_KINDS.has(kind) ? kind : undefined;
}

/// `entry` as acpmux's own prompt of `kind` (model.ts `system`), or as it is without one. acpmux's
/// own words for the agent read as its tooling line (incomingMessage.ts `tooling`, #66461: a surge
/// digest folds as a call in the transcript); queued, that line is still acpmux's prompt, never an
/// agent's message, so it leaves the steer rows as every acpmux prompt does (#54401).
export function withSystem(entry: QueuedPrompt, kind: string | undefined): QueuedPrompt {
  if (!kind || entry.inbox || entry.author) return entry;
  if (entry.message && !acpmuxToolingLine(entry.message)) return entry;
  const { message: _ownLine, ...prompt } = entry;
  return { ...prompt, system: kind };
}

function acpmuxToolingLine(message: NonNullable<QueuedPrompt["message"]>): boolean {
  return message.tooling === true && message.name === "acpmux" && !message.sessionId;
}

/// `entry` with `from`'s Stop hold (`heldByStop`): an entry rebuilt from a record or a list keeps it
/// while it is still another agent's message. An edit makes it the person's (hub/queue_edit.rs), and
/// a person's Stop holds only other agents' messages.
export function keepStopHold(entry: QueuedPrompt, from: QueuedPrompt | undefined): QueuedPrompt {
  return from?.heldByStop && !entry.heldByStop && entry.message ? { ...entry, heldByStop: true } : entry;
}

/// A guest's prompt's hold (acpmux `awaitingOwner`, `revision`). THE RULE: a held prompt is
/// approvable only when the pane holds its authoritative record (a `queued` / `queue_updated`
/// record, or a read of one) for its current revision. `revision` is set only from such a record,
/// with that record's text, images and parts; a listing (acpmux's queue list, a 200-character
/// preview) never sets it, whatever its preview looks like. `listedRevision` is the newest revision
/// acpmux named anywhere; `updating` (not approvable) holds while the record the pane has is older
/// than it, or there is none.
type Hold = {
  awaitingOwner?: boolean;
  revision?: number;
  updating?: boolean;
  listedRevision?: number;
  turnId?: string;
};
const heldHold = (
  awaitingOwner: boolean | undefined,
  revision: number | undefined,
  listedRevision: number,
  turnId: string | undefined,
): Hold => ({
  awaitingOwner,
  revision,
  ...(listedRevision >= 0 ? { listedRevision } : {}),
  ...(turnId ? { turnId } : {}),
  updating: awaitingOwner === true && (revision === undefined || listedRevision > revision),
});
/// The hold an authoritative record carries (`queued`, `queue_updated`): its revision is the text's.
export const holdOf = (msg: any, had?: Hold): Hold => {
  const revision = typeof msg?.revision === "number" ? msg.revision : had?.revision;
  const awaitingOwner = typeof msg?.awaitingOwner === "boolean" ? msg.awaitingOwner : had?.awaitingOwner;
  const turnId = typeof msg?.turnId === "string" && msg.turnId ? msg.turnId : had?.turnId;
  return heldHold(awaitingOwner, revision, Math.max(revision ?? -1, had?.listedRevision ?? -1), turnId);
};
/// The hold a listing names: never a record. It only says which revision is current (a list older
/// than the record the pane holds names a lower one, which changes nothing).
function listedHold(entry: any, had: QueuedPrompt | undefined): Hold {
  const awaitingOwner = typeof entry?.awaitingOwner === "boolean" ? entry.awaitingOwner : had?.awaitingOwner;
  const listed = typeof entry?.revision === "number" ? entry.revision : -1;
  const turnId = typeof entry?.turnId === "string" && entry.turnId ? entry.turnId : had?.turnId;
  return heldHold(
    awaitingOwner,
    had?.revision,
    Math.max(listed, had?.listedRevision ?? -1, had?.revision ?? -1),
    turnId,
  );
}

/// A `queued` record that is another agent's message, as its received line reads it once it runs
/// (conversation/incomingMessage.ts), else as acpmux's `fromAgent` names it (`acpmux send --from`),
/// its text without a leading "[name]" or "From name:" that only repeats the sender. Undefined for
/// the person's own prompt. `preview`: the text is a queue list's one-line preview, which acpmux may
/// cut inside the broker's label; a record's text is the whole message.
export function queuedMessage(msg: any, context?: IncomingContext, preview = false): IncomingMessage | undefined {
  const text = String(msg?.text ?? "");
  const incoming = incomingPrompt(text, msg, context, preview);
  // acpmux's own prompt (a surge digest, a turn cap: `tooling`) draws as acpmux's line once it runs,
  // but queued it is no other agent's message: it stays acpmux's own row (`system`, withSystem),
  // out of the person's steer rows and the received cards.
  if (incoming?.kind === "message") return incoming.message.tooling ? undefined : incoming.message;
  // The list's `fromAgent` is the name acpmux shows the agent, an unverified one with its suffix
  // (conversation/senderIdentity.ts): the line names it bare and marks it.
  const sender = bareSender(typeof msg?.fromAgent === "string" ? msg.fromAgent : "");
  const name = sender.name;
  if (!name) return undefined;
  const lead = queuedText(text, msg, preview).trimStart();
  const named = [`[${name}]`, `From ${name}:`].find((prefix) => lead.toLowerCase().startsWith(prefix.toLowerCase()));
  const harness = typeof msg?.fromHarness === "string" && msg.fromHarness.trim() ? msg.fromHarness.trim() : undefined;
  return {
    name,
    ...(harness ? { harness } : {}),
    ...(sender.declared ? { unverified: true as const } : {}),
    text: (named ? lead.slice(named.length) : lead).trim(),
    raw: text,
  };
}

/// A queued message's text without the broker's label (conversation/relayEnvelope.ts): a preview
/// cut inside it reads as none of it; a whole message keeps words that only start like one, and
/// loses a head with no closing line only when acpmux proved its sender (a relay record or a stamped
/// session, senderIdentity.ts `provenanceAuthenticated`). Anyone can type a head, so a sender named
/// in `fromAgent` alone gets only a whole closed label left out.
function queuedText(text: string, msg: any, preview: boolean): string {
  if (preview) return withoutRelayLabel(text);
  const provenance = msg?._meta?.provenance;
  const relayed = provenanceAuthenticated(
    provenance && typeof provenance === "object"
      ? provenance
      : msg?.fromRelay
        ? { fromRelay: msg.fromRelay }
        : undefined,
  );
  return relayed ? withoutRelayLabelOfMessage(text) : withoutRelayEnvelope(text);
}

/// A `queued` record that is acpmux's inbox notice (provenance `inbox_notice`), as its threads.
/// Undefined for any other prompt. acpmux's queue list names no provenance, so a notice the pane
/// has only that list of shows as a queue row until its record is read.
export function queuedInbox(msg: any, context?: IncomingContext): InboxNotice | undefined {
  const incoming = incomingPrompt(String(msg?.text ?? ""), msg, context);
  return incoming?.kind === "inbox" ? incoming.notice : undefined;
}

/// The images a `queued` or `queue_updated` record names (`images`, in its prompt's order), each
/// with its bytes as a data URL when the record's `prompt` carries them, so its row draws them
/// without reading them back. acpmux names only the images it could keep: the bytes go with the
/// names only when the two lists match.
export function recordImages(msg: any): QueuedPromptImage[] {
  const named = promptImages(msg?.images);
  const rawPrompt = msg?.prompt;
  if (!Array.isArray(rawPrompt) || named.length === 0) return named;
  const blocks: any[] = [];
  for (let i = 0; i < rawPrompt.length; i += 1) {
    const block = rawPrompt[i];
    if (block?.type === "image" && typeof block.data === "string") blocks.push(block);
  }
  if (blocks.length !== named.length) return named;
  const out: QueuedPromptImage[] = [];
  for (let i = 0; i < named.length; i += 1) {
    const image = named[i]!;
    out.push({ ...image, src: `data:${image.mimeType};base64,${blocks[i].data}` });
  }
  return out;
}

/// The inline parts of a prompt queued by this pane before acpmux echoes its `queued` record:
/// inline-placed prompts already have `inlineParts`, and strip-mode prompts still carry their
/// non-image attachments (linked images, files, PDFs, audio, videos) so the queued row draws them
/// instead of a blank strip.
export function queuedInlineParts(
  attachments: readonly ComposerAttachment[],
  inlineParts?: PromptContentPart[],
): PromptContentPart[] | undefined {
  if (inlineParts?.length) return inlineParts;
  if (!attachments.length) return undefined;
  const parts: PromptContentPart[] = [];
  for (const attachment of attachments) {
    if (attachment.kind === "image" || attachment.kind === "pasted") continue;
    const kind = attachment.kind === "link" || attachment.kind === "text" ? "file" : attachment.kind;
    const text = attachment.kind === "text" ? promptText("", [attachment]) : undefined;
    const blocks = text ? [{ type: "text" as const, text }] : attachmentBlocks(attachment);
    const first = blocks[0];
    if (!first) continue;
    parts.push({
      kind,
      attachmentId: attachment.id,
      name: attachment.name,
      ...(attachment.mimeType ? { mimeType: attachment.mimeType } : {}),
      ...(attachment.size > 0 ? { size: attachment.size } : {}),
      ...(text ? { text } : {}),
      ...(attachment.pageCount ? { pageCount: attachment.pageCount } : {}),
      ...("uri" in first ? { uri: first.uri } : {}),
      ...(attachment.video
        ? { video: attachment.video, width: attachment.video.width, height: attachment.video.height }
        : {}),
      ...(attachment.source ? { source: attachment.source } : {}),
    } as PromptContentPart);
  }
  return parts.length ? parts : undefined;
}

/// The images of a prompt this pane sends, from the composer's attachments: its queue row shows
/// them from the send on, before acpmux names them.
export function attachedImages(attachments: readonly ComposerAttachment[]): QueuedPromptImage[] {
  const images: QueuedPromptImage[] = [];
  for (let i = 0; i < attachments.length; i += 1) {
    const attachment = attachments[i]!;
    if (attachment.kind !== "image" || !attachment.data) continue;
    const src = `data:${attachment.mimeType};base64,${attachment.data}`;
    // Its size from its header, so the row is laid out at the thumbnail's shape from the send
    // (inlinePrompt.ts does the same for a placed image).
    const size = knownImageSize(src);
    const image: QueuedPromptImage = {
      id: attachment.id,
      attachmentId: attachment.id,
      mimeType: attachment.mimeType,
      name: attachment.name,
      src,
      local: true,
    };
    if (size) {
      image.width = size.width;
      image.height = size.height;
    }
    if (attachment.source) image.source = attachment.source;
    images.push(image);
  }
  return images;
}

/// `images` named by acpmux, each keeping the bytes the pane already had for it.
function withKnownBytes(images: QueuedPromptImage[], known: readonly QueuedPromptImage[] | undefined) {
  if (!known?.length || !images.length) return images;
  const bytes = new Map<string, string>();
  // The source each image's `queued` record named, which acpmux's list does not carry: by
  // occurrence, since byte-identical images share an id but not a source.
  const sources = new Map<string, (AttachmentSource | undefined)[]>();
  for (let i = 0; i < known.length; i += 1) {
    const image = known[i]!;
    if (image.src) bytes.set(image.id, image.src);
    let bucket = sources.get(image.id);
    if (!bucket) {
      bucket = [];
      sources.set(image.id, bucket);
    }
    bucket.push(image.source);
  }
  const seen = new Map<string, number>();
  const out: QueuedPromptImage[] = [];
  for (let i = 0; i < images.length; i += 1) {
    const image = images[i]!;
    const at = seen.get(image.id) ?? 0;
    seen.set(image.id, at + 1);
    const src = bytes.get(image.id);
    const source = image.source ?? sources.get(image.id)?.[at];
    out.push(src || source ? { ...image, ...(src ? { src } : {}), ...(source ? { source } : {}) } : image);
  }
  return out;
}

/// How long a send waits for acpmux before its row says it is still sending, and before it fails
/// (plans/cmux-next/composer-delivery-DESIGN.md): `failMs` on a connection with no native relay
/// journal, `localFailMs` on one to this Mac's acpmux (a busy session's acknowledgement may be slow,
/// and the page cannot see whether the journal kept the prompt). Tests shorten them.
/// `hostWaitMs`: how long a prompt waits for an acpmux that is starting or reconnecting
/// (sendWhenReady.ts): with no end, as long as its chat is shown and its client open. A machine
/// that rebooted comes back in minutes, and the prompt goes then by itself, never "Not sent" and
/// Retry (Leo, 2026-11-12: "try what? no, it should just automatically do stuff"). Tests shorten it.
/// `resendShowMs`: how long a connection waits with no word at all of a prompt the host's outbox
/// sends again on it before its row says "Not sent" again (direct.ts `awaitResent`): a quiet
/// window each outbox word (`_cmux/prompt_resend`) opens again, never a deadline on a send that
/// progresses; one on the wire waits up to `localFailMs`.
export const deliveryTiming = {
  slowMs: 10_000,
  failMs: 60_000,
  localFailMs: 300_000,
  hostWaitMs: Number.POSITIVE_INFINITY,
  resendShowMs: 30_000,
};

export const DELIVERY_RANK: Record<PromptDelivery["state"], number> = {
  sending: 0,
  delivered: 1,
  read: 2,
  failed: 3,
};

/// The hop a refused or failed send stopped at: a transport error is the pane's connection to
/// acpmux (a missing gesture is the host's refusal, so acpmux's hop), a failure after acpmux took
/// the prompt is the agent's turn, anything else is acpmux's answer.
export function deliveryHop(code: string | undefined, taken: boolean): PromptDeliveryHop {
  if (taken) return "agent";
  if (code?.startsWith("transport.") && code !== "transport.gesture_required") return "connection";
  return "acpmux";
}

const MULTI_SPACE = /\s{2,}|[\r\n\t\f\v\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]/;
const oneLine = (text: string) => {
  const trimmed = text.trim();
  if (!trimmed || !MULTI_SPACE.test(trimmed)) return trimmed;
  return trimmed.replace(/\s+/g, " ");
};

/// acpmux's queue (a session's `queue`, in order) over the one the pane has. acpmux lists each
/// prompt's preview (its first 200 characters on one line), so a prompt the pane read whole from
/// its `queued` record keeps its whole text, and one sent now stays next. A prompt's author is the
/// one acpmux lists, else the one its newest `queued` or `queue_updated` record named (`authors`, by
/// prompt id: null when that record named none), else the one the pane had: an attach's page can
/// hold a teammate's edit without the `queued` record before it.
/// A queue list's `subagentRetry` (acpmux `QueuedSubagentRetry`) as a row's resume.
function listedRetry(raw: unknown): SubagentRetryNotice | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const { agentId, name, error } = raw as Record<string, unknown>;
  const text = (value: unknown) => (typeof value === "string" && value.trim() ? value.trim() : undefined);
  const [a, n, e] = [text(agentId), text(name), text(error)];
  if (!a && !n) return undefined;
  return { ...(n ? { name: n } : {}), ...(a ? { agentId: a } : {}), ...(e ? { error: e } : {}) };
}

/// The listing's resume, keeping the name and error the pane recovered for the same agent (from the
/// `queued` record's words) where the listing names none: a resume queued before acpmux put them
/// in its provenance lists only the agent id.
function withRecovered(
  listed: SubagentRetryNotice | undefined,
  had: SubagentRetryNotice | undefined,
): SubagentRetryNotice | undefined {
  if (!listed || !had || !listed.agentId || listed.agentId !== had.agentId) return listed;
  const name = listed.name ?? had.name;
  const error = listed.error ?? had.error;
  return { ...listed, ...(name ? { name } : {}), ...(error ? { error } : {}) };
}

export function mergeQueue(
  current: readonly QueuedPrompt[],
  listed: readonly any[],
  authors?: ReadonlyMap<string, Participant | null>,
  edited?: ReadonlySet<string>,
): QueuedPrompt[] {
  const known = new Map<string, QueuedPrompt>();
  for (let i = 0; i < current.length; i += 1) {
    const entry = current[i]!;
    known.set(entry.id, entry);
  }
  // A background finish waiting for its turn is never a queued card (bgDoneNotice.ts), whichever
  // listing brings it back (an attach, a reload, a session change).
  const merged: QueuedPrompt[] = [];
  for (let idx = 0; idx < listed.length; idx += 1) {
    const entry = listed[idx];
    const id = String(entry?.promptId ?? "");
    if (id.startsWith("bg-done-")) continue;
    merged.push(
      (() => {
        const preview = String(entry?.prompt ?? entry?.preview ?? "");
        const had = known.get(id);
        // A held prompt keeps its record's content whatever the list's preview says (THE RULE, Hold).
        const heldRecord = had?.awaitingOwner === true && had.revision !== undefined && entry?.awaitingOwner !== false;
        const previousLine = had && oneLine(had.prompt);
        const whole =
          had !== undefined &&
          (heldRecord ||
            previousLine === preview ||
            (preview.endsWith("…") && previousLine?.startsWith(preview.slice(0, -1)) === true));
        // acpmux lists its images (after a reload or a restart too); one that lists none (an older
        // acpmux) keeps those the pane had.
        const listedImages = Array.isArray(entry?.images)
          ? withKnownBytes(promptImages(entry.images), had?.images)
          : had?.images;
        // The `queued` record the pane read names the sender, while its text is still the one listed
        // (an edit the pane missed makes it the person's, as acpmux does). The list's `fromAgent`
        // says so too: null is the person's (an edit past the preview's cut leaves its head the
        // same), and a name is an agent's, also for a row the pane never read the record of (a
        // reload). An older acpmux lists none.
        const listed = entry?.fromAgent;
        // Keep the complete queue record here: when `fromAgent` is absent, the
        // sender lives in `_meta.provenance` and `queuedMessage` must see it.
        // Override only the text with acpmux's current preview; a stale full
        // prompt would make the provenance branch look like an edit.
        // An agent's message the person edited, or a prompt acpmux could not attribute, lists null
        // but its provenance (acpmux `QueuedPromptSummary.provenance`): its card names that sender.
        const listedProvenance =
          entry?.provenance && typeof entry.provenance === "object" ? (entry.provenance as unknown) : undefined;
        const kept = whole ? had.message : undefined;
        const needListedMessage = listed === null ? listedProvenance !== undefined : kept === undefined;
        const listedMessage = needListedMessage
          ? queuedMessage(
              {
                ...entry,
                text: preview,
                fromAgent: listed,
                fromHarness: entry?.fromHarness,
                ...(listedProvenance ? { _meta: { ...entry?._meta, provenance: listedProvenance } } : {}),
              },
              undefined,
              true,
            )
          : undefined;
        // A queue listing may carry the full provenance even when its compatibility `fromAgent`
        // field is absent. Preserve that parsed agent message; only an explicit null says that the
        // prompt is the person's own. Without this, a queued agent_message was rendered as a plain
        // user prompt until it left the queue, so its received card (and reply actions) disappeared.
        const readMessage = listed === null ? (listedProvenance ? listedMessage : undefined) : (kept ?? listedMessage);
        // acpmux's own prompt (a surge digest, a resume) is read from its provenance as a "from acpmux"
        // message; it is a system row (`system`, below), not an agent's message card.
        const message =
          needListedMessage &&
          readMessage === listedMessage &&
          !edited?.has(id) &&
          systemKindOf({ _meta: { provenance: listedProvenance } })
            ? undefined
            : readMessage;
        // acpmux's inbox notice: the threads acpmux lists (`inboxNotice`, its provenance), else those its
        // `queued` record named while the text is the same. An edit makes it the person's (hub/queue.rs
        // drops the provenance), so it keeps none. A notice whose record the pane never read (a chat
        // reopened on a recent page) drew as the person's queued prompt under "Paused after an error"
        // (Leo, 2026-11-05: "Why is the thing still queued? ... don't show these kinds of things").
        // One that names no thread, or from an acpmux that lists none (its `[inbox]` text from acpmux),
        // is still no prompt of the person's: no thread to draw, and no queue row.
        const listedInbox =
          entry?.inboxNotice && typeof entry.inboxNotice === "object"
            ? (queuedInbox({ text: preview, _meta: { provenance: entry.inboxNotice } }) ?? { threads: [] })
            : !("inboxNotice" in (entry ?? {})) && entry?.client === "acpmux" && preview.startsWith("[inbox] ")
              ? (had?.inbox ?? { threads: [] })
              : undefined;
        const inbox =
          message || edited?.has(id)
            ? undefined
            : (listedInbox ?? (whole && !("inboxNotice" in (entry ?? {})) ? had.inbox : undefined));
        // A list that names the field says whose it is, null the owner's (acpmux lists it for every
        // prompt once it serves authors); an older acpmux lists none, and the records read decide.
        const hold = listedHold(entry, had);
        // Text, images and parts of a held prompt are its record's, together (never a list's images
        // under a record's text).
        const heldKeepsRecord = heldRecord && hold.awaitingOwner === true;
        const author =
          entry && typeof entry === "object" && "author" in entry
            ? queuedAuthor(entry.author)
            : authors?.has(id)
              ? (authors.get(id) ?? undefined)
              : had?.author;
        const built = queuedEntry(
          id,
          whole ? had.prompt : preview,
          had?.next === true,
          false,
          // A held prompt's images are its text's: the record the pane holds while it keeps that text.
          heldKeepsRecord ? had?.images : listedImages,
          message,
          author,
          heldKeepsRecord ? had?.inlineParts : (recordedPromptParts(entry, had?.inlineParts) ?? had?.inlineParts),
          // A resume comes from acpmux's word only: the listing's `subagentRetry` (from the prompt's
          // `subagent_retry` provenance, which an edit drops), else, from an acpmux that lists none,
          // the one its `queued` record gave while the text is the same (the preview that text or cut
          // from it). An edit, seen or missed, drops it; a null listing removes it.
          message || inbox || author || edited?.has(id)
            ? undefined
            : "subagentRetry" in (entry ?? {})
              ? withRecovered(listedRetry(entry.subagentRetry), had?.retry)
              : whole && (preview.endsWith("…") || previousLine === preview)
                ? had.retry
                : undefined,
          // A guest's prompt that waits for the owner (acpmux lists `awaitingOwner`; an older one, none).
          hold,
          inbox,
        );
        // acpmux's own prompt (its listed `origin`, hub/queue_origin.rs); an acpmux that lists no
        // origin reads its listed provenance, else leaves what the `queued` record said while the
        // text is the same. An edit makes it the
        // person's.
        const system = edited?.has(id)
          ? undefined
          : entry && typeof entry === "object" && "origin" in entry
            ? entry.origin === "acpmux"
              ? (had?.system ?? (entry.subagentRetry ? "subagent_retry" : "acpmux"))
              : undefined
            : (systemKindOf({ _meta: { provenance: entry?.provenance } }) ?? (whole ? had.system : undefined));
        const classified = withSystem(built, system);
        // Whether a person's Stop holds it, as acpmux lists it (`heldByStop`); listed unheld, it was
        // let go. A list without the field (an older acpmux) keeps what the records said.
        const next =
          entry?.heldByStop === true && entry?.held !== false
            ? { ...classified, heldByStop: true as const }
            : entry?.held === false || entry?.heldByStop === false
              ? classified
              : keepStopHold(classified, had);
        // An entry the list left as it was stays the same object: the transcript keys a waiting message's
        // card by its entry (queuedMessages.ts), so an unchanged one draws nothing again.
        const drawn: QueuedPrompt = whole && !had.previewOnly ? next : { ...next, previewOnly: true };
        return had && sameQueuedEntry(had, drawn) ? had : drawn;
      })(),
    );
  }
  // The chat's own change carries its whole queue each time (a step, its usage): the same entries
  // give the same list back, so nothing that reads the queue sees a change.
  return merged.length === current.length && merged.every((entry, index) => entry === current[index])
    ? (current as QueuedPrompt[])
    : merged;
}

/// Whether two queue entries say the same: their fields, and what their images, message, author and
/// inline parts hold (small records, compared whole).
function sameQueuedEntry(a: QueuedPrompt, b: QueuedPrompt): boolean {
  return (
    a.id === b.id &&
    a.prompt === b.prompt &&
    a.previewOnly === b.previewOnly &&
    a.next === b.next &&
    a.sending === b.sending &&
    a.heldByStop === b.heldByStop &&
    sameJson(a.images, b.images) &&
    sameJson(a.message, b.message) &&
    sameJson(a.inbox, b.inbox) &&
    sameJson(a.author, b.author) &&
    sameJson(a.inlineParts, b.inlineParts) &&
    sameJson(a.retry, b.retry) &&
    a.system === b.system &&
    a.awaitingOwner === b.awaitingOwner &&
    a.revision === b.revision &&
    a.updating === b.updating &&
    a.listedRevision === b.listedRevision &&
    a.turnId === b.turnId
  );
}

/// What a sent prompt goes as (its blocks and inline parts) and what its row shows (text and pasted
/// spans): one shape for a send and for the Not sent row a relaunch draws again (unsentPrompts.ts).
export function sentPromptShape(
  input: string,
  carried: ComposerAttachment[],
  options: Parameters<typeof promptBlocks>[2],
) {
  const blocks = promptBlocks(input, carried, options);
  const inline = inlinePrompt(input, carried);
  const isFrame = frameTextOf(imageNames(blocks));
  const fileDisplay = inline?.display ?? stripFileDisplay(blocks, carried);
  const { text, pasted } = inline
    ? blocks.reduce(
        (shown, block) => {
          // A video's frames note is the agent's; the bubble draws the video's tile.
          if (block.type !== "text" || isFrame(block.text)) return shown;
          if (shown.text) shown.text += "\n";
          const start = shown.text.length;
          shown.text += block.text;
          if (block._meta?.cmux.pasted) shown.pasted.push({ start, end: shown.text.length });
          return shown;
        },
        { text: "", pasted: [] as { start: number; end: number }[] },
      )
    : shownPrompt(promptText(input, carried, options), carried);
  return { blocks, inline, fileDisplay, text, pasted };
}

/// What the bubble of a prompt this pane sent draws before acpmux's echo: its text, its pastes'
/// ranges, its placed parts, its images and the chips a Retry sends again. Every row drawn for a
/// prompt on its way (the client's own send, a new chat's held prompt while its agent starts, a
/// prompt queued offline or behind a starting chat) is this, so its first frame is the bubble the
/// echo then draws: nothing in it pops in or lays out again (#66280: a held row of the text alone
/// drew a paste only seconds later).
export function sentRowContent(
  input: string,
  attachments: ComposerAttachment[],
  options: Parameters<typeof promptBlocks>[2] = { dropped: () => false },
): Pick<AcpmuxRow, "text" | "pasted" | "inlineParts" | "images" | "retryAttachments"> {
  const { inline, text, pasted } = sentPromptShape(input, attachments, options);
  return {
    text,
    ...(pasted.length ? { pasted } : {}),
    ...(inline ? { inlineParts: inline.parts } : {}),
    ...(attachments.length ? { images: attachedImages(attachments), retryAttachments: attachments } : {}),
  };
}

export function settleOptimisticPrompt(
  rows: Map<string, AcpmuxRow>,
  promptRows: Map<string, string>,
  message: any,
  removeRow = true,
): string | undefined {
  const promptId = typeof message?.promptId === "string" ? message.promptId : undefined;
  if (!promptId) return undefined;
  const rowId = promptRows.get(promptId);
  if (removeRow && rowId) rows.delete(rowId);
  promptRows.delete(promptId);
  return rowId;
}

/// The images a `user_message` names (`images: [{id, mimeType, name?, width?, height?}]`),
/// malformed entries left out.
export function promptImages(value: unknown): PromptImage[] {
  if (!Array.isArray(value) || value.length === 0) return [];
  const out: PromptImage[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const image = value[i];
    if (!image || typeof image.id !== "string" || typeof image.mimeType !== "string") continue;
    const item: PromptImage = { id: image.id, mimeType: image.mimeType };
    if (typeof image.name === "string") item.name = image.name;
    if (
      typeof image.width === "number" &&
      Number.isInteger(image.width) &&
      image.width > 0 &&
      typeof image.height === "number" &&
      Number.isInteger(image.height) &&
      image.height > 0
    ) {
      item.width = image.width;
      item.height = image.height;
    }
    const source = attachmentSource(image.source);
    if (source) item.source = source;
    out.push(item);
  }
  return out;
}
