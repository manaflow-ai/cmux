// Another agent's message that waits in the chat's queue is not the person's prompt (Leo,
// 2026-10-25: "I don't know why these things are queued up. It's kind of strange."). It never
// draws as a composer-queue row: the transcript shows it at once as the message it is (its
// received line, IncomingMessageCard.tsx), in the one group of messages that wait
// (pendingMessages.ts), never under a "Read after this turn" (Leo, 2026-10-29: "why do you
// guys keep doing this nonsense with the red after this turn?"). Its ⋯ menu is a message's,
// not the person's queue row's: Deliver now, Copy, Dismiss (QueuedMessageCard.tsx). Once acpmux
// starts it, the queue drops it and the prompt's own row is its card, delivered. Pending prompts
// the person can edit are drawn by ComposerQueue.tsx.
// acpmux's inbox notice (provenance `inbox_notice`) is no prompt of the person's either (Leo,
// 2026-11-03, on one drawn as a queued prompt with Steer, × and a trash can: "have it be rendered
// differently than just a regular queued message. we don't really wanna be cancelling agent back and
// forth messages 99% of the time"): it joins the same group as its threads, each its sender's line
// (laneNoticeBatches.ts `flattenInboxRows`), and goes in when the turn ends as the queue drains.
// A guest's prompt is not the owner's either (design/chat-multiplayer.md, "Held message card"): it
// draws here as a message from that person, held with Approve and Decline while it waits for the
// owner (acpmux `awaitingOwner`), then with the queue's label once approved.
import { TRANSIENT_SHOW_MS, useSettledItems } from "../afterDelay";
import { inlineToken, withoutAttachedFileNotes, type ComposerAttachment } from "../attachments";
import { attachmentPath } from "../fileAttachmentModel";
import { isGuest } from "../multiplayer/participants";
import { inboxText } from "./inboxNotice";
import { QUEUED_MESSAGE, type AcpmuxRow, type AcpmuxSnapshot, type QueuedPromptImage } from "../model";

type QueuedEntry = AcpmuxSnapshot["queue"][number];

/// Whether a queue entry is another agent's message (direct.ts `queuedMessage` named its sender),
/// or acpmux's inbox notice of such messages (direct.ts `queuedInbox`).
export const isAgentEntry = (entry: QueuedEntry) => entry.message !== undefined || entry.inbox !== undefined;

/// Whether a queue entry is a guest's prompt: held for the owner, or a guest's the owner approved.
/// A teammate's prompt stays a pending prompt under their name (ComposerQueue.tsx).
export const isHeldEntry = (entry: QueuedEntry) =>
  entry.awaitingOwner === true || (entry.author !== undefined && isGuest(entry.author));

/// Whether a queue entry draws as a received message.
const isReceivedEntry = (entry: QueuedEntry) =>
  entry.message !== undefined ||
  entry.inbox !== undefined ||
  entry.awaitingOwner === true ||
  (entry.author !== undefined && isGuest(entry.author));

/// Whether a queue entry is acpmux's own prompt to the chat's agent (a surge digest, a subagent's
/// resume, a cut turn's continuation: model.ts `system`, acpmux hub/queue_origin.rs). Leo,
/// 2026-11-24: "why would a user steer or whatever on these? they should be separated out from the
/// user visible steer ui area. maybe not even interactable?" It draws as a quiet note apart from the
/// steer rows, with none of the person's actions (ComposerQueue.tsx `SystemNotes`).
export const isSystemEntry = (entry: QueuedEntry) => entry.system !== undefined || entry.retry !== undefined;

/// The person's own queued prompts, in the queue's order.
export function ownQueue(queue: AcpmuxSnapshot["queue"]): AcpmuxSnapshot["queue"] {
  const len = queue.length;
  let out: QueuedEntry[] | undefined;
  for (let i = 0; i < len; i += 1) {
    const entry = queue[i]!;
    if (
      entry.message !== undefined ||
      entry.inbox !== undefined ||
      entry.system !== undefined ||
      entry.retry !== undefined ||
      entry.awaitingOwner === true ||
      (entry.author !== undefined && isGuest(entry.author))
    ) {
      if (out === undefined) out = queue.slice(0, i);
    } else if (out !== undefined) {
      out.push(entry);
    }
  }
  return out ?? queue;
}

/// acpmux's own prompts waiting in the queue, in its order: the notes apart from the steer rows.
export function systemQueue(queue: AcpmuxSnapshot["queue"]): AcpmuxSnapshot["queue"] {
  const out: QueuedEntry[] = [];
  for (let i = 0; i < queue.length; i += 1) {
    const entry = queue[i]!;
    if ((entry.system !== undefined || entry.retry !== undefined) && !isReceivedEntry(entry)) out.push(entry);
  }
  return out;
}

/// Whether a queue entry shows at once. A person's prompt does: one the person just sent is a whole
/// queued row in the frame the composer clears (Leo, 2026-11-11; test/agent-pane-queue-collapse),
/// and a held one waits on someone (the folder's trust, a waking machine, the owner), never on the
/// turn. So does another agent's message a Stop holds: it waits for the person, not for a batch.
const showsAtOnce = (entry: QueuedEntry) =>
  (!isAgentEntry(entry) && !isSystemEntry(entry)) || entry.heldByStop === true;

const entryKey = (entry: QueuedEntry) => entry.id;

/// The queue as the pane draws it, the composer's queue rows and the transcript's waiting card
/// alike (App.tsx): another agent's message or acpmux's inbox notice that comes and goes within
/// TRANSIENT_SHOW_MS (queued at a turn's end and started in the next batch) never paints (Leo,
/// 2026-11-17: "i also dont like seeing the flicker flash of the Queued blah blah blah something").
/// The queue there when chat `scope` first draws shows at once; the same array comes back while
/// nothing shown changed.
export function useShownQueue(
  queue: AcpmuxSnapshot["queue"],
  scope: unknown,
  ms: number = TRANSIENT_SHOW_MS,
): AcpmuxSnapshot["queue"] {
  return useSettledItems(queue, entryKey, scope, ms, showsAtOnce) as AcpmuxSnapshot["queue"];
}

/// The transcript row id of queued message `promptId`.
export const queuedMessageRowId = (promptId: string) => `queued-message-${promptId}`;

// One row object per queue entry object: a memoized row draws again only when its entry changed
// (acpmux replaced it: an edit, its images named). The version counts those changes.
const rowsByEntry = new WeakMap<QueuedEntry, AcpmuxRow>();
let version = 0;

/// The queue's agent messages and guests' prompts as transcript rows (kind `QUEUED_MESSAGE`), in the
/// queue's order. The same entries give the same array back, so the transcript's rows keep their identity.
export function queuedMessageRows(queue: AcpmuxSnapshot["queue"], last?: readonly AcpmuxRow[]): readonly AcpmuxRow[] {
  let rows: AcpmuxRow[] | undefined;
  let sameAsLast = last !== undefined;
  let rowCount = 0;
  for (let i = 0; i < queue.length; i += 1) {
    const entry = queue[i]!;
    const held = entry.awaitingOwner === true || (entry.author !== undefined && isGuest(entry.author));
    if (!held && entry.message === undefined && !entry.inbox?.threads.length) continue;
    // The first message may explain a Stop hold, once for the run.
    const lead = rowCount === 0;
    let row = rowsByEntry.get(entry);
    if (!row || Boolean(row.queuedMessage?.lead) !== lead) {
      const person = held ? entry.author : undefined;
      const message = held
        ? { name: person?.name ?? "", text: entry.prompt, raw: entry.prompt, fromPerson: true as const }
        : entry.message;
      // An inbox notice draws as its threads, each another agent's line, never its text for the agent.
      // One that names no thread (direct.ts `mergeQueue`) has nothing to draw.
      const notice = !message && !held && entry.inbox?.threads.length ? entry.inbox : undefined;
      const qm: NonNullable<AcpmuxRow["queuedMessage"]> = { promptId: entry.id };
      if (entry.next) qm.next = true;
      if (lead) qm.lead = true;
      if (entry.heldByStop) qm.heldByStop = true;
      if (person) qm.person = person;
      if (entry.awaitingOwner) {
        qm.held = true;
        if (entry.revision !== undefined) qm.revision = entry.revision;
        // Approvable only with its record at the current revision (direct.ts Hold): the one place
        // the card learns it may offer Approve.
        if (entry.updating || entry.revision === undefined) qm.updating = true;
      }
      row = {
        id: queuedMessageRowId(entry.id),
        version: ++version,
        at: 0,
        kind: QUEUED_MESSAGE,
        text: message ? message.text : inboxText(notice!),
        incoming: message ? { kind: "message", message } : { kind: "inbox", notice: notice! },
        queuedMessage: qm,
        untyped: true,
      };
      if (entry.images?.length) row.images = entry.images;
      // A held prompt's other attachments (documents, audio, links), drawn on its card.
      if (held && entry.inlineParts?.length) row.inlineParts = entry.inlineParts;
      rowsByEntry.set(entry, row);
    }
    if (sameAsLast) {
      if (rowCount < last!.length && last![rowCount] === row) {
        rowCount += 1;
        continue;
      }
      sameAsLast = false;
      rows = last!.slice(0, rowCount);
    }
    if (rows === undefined) rows = [];
    rows.push(row);
    rowCount += 1;
  }
  if (sameAsLast) {
    if (rowCount === last!.length) return last!;
    return last!.slice(0, rowCount);
  }
  return rows ?? [];
}

function buildQueuedImageAttachment(image: QueuedPromptImage, src: string | undefined): ComposerAttachment {
  const attachment: ComposerAttachment = {
    id: image.id,
    kind: "image",
    name: image.name ?? "image",
    mimeType: image.mimeType,
    size: 0,
  };
  if (src?.startsWith("data:")) attachment.data = src.slice(src.indexOf(",") + 1);
  if (image.source) attachment.source = image.source;
  return attachment;
}

/// A queued prompt's images as the composer's attachments, each with its bytes (the entry's own, else
/// read by its acpmux id), for Edit message, which takes the prompt back into the composer whole.
export function queuedAttachments(
  images: readonly QueuedPromptImage[] | undefined,
  readImage?: (id: string) => Promise<string | undefined>,
): Promise<ComposerAttachment[]> {
  if (!images || images.length === 0) return Promise.resolve([]);
  let needsRead = false;
  if (readImage) {
    for (let i = 0; i < images.length; i += 1) {
      if (images[i]!.src === undefined) {
        needsRead = true;
        break;
      }
    }
  }
  if (!needsRead) {
    const out: ComposerAttachment[] = [];
    for (let i = 0; i < images.length; i += 1) {
      const image = images[i]!;
      out.push(buildQueuedImageAttachment(image, image.src));
    }
    return Promise.resolve(out);
  }
  return Promise.all(
    images.map(async (image): Promise<ComposerAttachment> => {
      const src = image.src ?? (readImage ? await readImage(image.id) : undefined);
      return buildQueuedImageAttachment(image, src);
    }),
  );
}

/// Whether an image of the prompt could not be read back (no local copy, and the read failed): taking
/// the prompt into the composer then would lose it, so Edit message leaves it in the queue.
export function lacksImageBytes(attachments: readonly ComposerAttachment[]): boolean {
  for (let i = 0; i < attachments.length; i += 1) {
    const attachment = attachments[i]!;
    if (attachment.kind === "image" && !attachment.data) return true;
  }
  return false;
}

/// Restores a queued prompt's text and attachments (both inline base64 images and linked images /
/// file attachments from `inlineParts`) for Edit (cancel-edit) and ArrowUp (pull-all).
export async function queuedPromptRestore(
  entry: Pick<QueuedEntry, "id" | "prompt" | "images" | "inlineParts">,
  readImage?: (id: string) => Promise<string | undefined>,
): Promise<{ text: string; attachments: ComposerAttachment[]; unavailable?: string }> {
  const parts = entry.inlineParts;
  if (!parts?.length) {
    return {
      text: withoutAttachedFileNotes(entry.prompt),
      attachments: await queuedAttachments(entry.images, readImage),
    };
  }
  let byId: Map<string, QueuedPromptImage> | undefined;
  let usedImageIds: Set<string> | undefined;
  const entryImages = entry.images;
  if (entryImages && entryImages.length > 0) {
    byId = new Map();
    usedImageIds = new Set();
    for (let i = 0; i < entryImages.length; i += 1) {
      const image = entryImages[i]!;
      byId.set(image.id, image);
    }
  }
  let imageBlockIndices: Set<number> | undefined;
  let companionByBlockIndex: Map<number, (typeof parts)[number]> | undefined;
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    if (part.kind === "image" && part.blockIndex !== undefined) {
      if (imageBlockIndices === undefined) imageBlockIndices = new Set();
      imageBlockIndices.add(part.blockIndex);
    } else if (part.kind === "file" && part.companionOf !== undefined) {
      if (companionByBlockIndex === undefined) companionByBlockIndex = new Map();
      if (!companionByBlockIndex.has(part.companionOf)) companionByBlockIndex.set(part.companionOf, part);
    }
  }
  const attachments: ComposerAttachment[] = [];
  let text = "";
  let sawTextPart = false;
  let sawPlaced = false;
  for (let index = 0; index < parts.length; index += 1) {
    const part = parts[index]!;
    if (part.kind === "text") {
      sawTextPart = true;
      text += withoutAttachedFileNotes(part.text);
      continue;
    }
    if (part.kind === "file" && part.text && !part.uri) {
      // A strip-mode attachment summary can contain a file's text but no typed text.
      // The queue's prompt already holds the question and the file in this case.
      sawPlaced ||= part.placed === true;
      text += part.text;
      continue;
    }
    if (
      part.kind === "file" &&
      part.companionOf !== undefined &&
      imageBlockIndices !== undefined &&
      imageBlockIndices.has(part.companionOf)
    ) {
      continue;
    }
    if (part.kind === "image") {
      if (usedImageIds !== undefined) usedImageIds.add(part.id);
      const known = byId?.get(part.id);
      const src = part.src ?? known?.src ?? (readImage ? await readImage(part.id) : undefined);
      const companion =
        part.blockIndex === undefined || companionByBlockIndex === undefined
          ? undefined
          : companionByBlockIndex.get(part.blockIndex);
      const id = part.attachmentId ?? part.id;
      const placed = part.placed === true;
      const companionPath = companion?.kind === "file" && companion.uri ? attachmentPath(companion.uri) : undefined;
      const companionName = companion?.kind === "file" ? companion.name : undefined;
      const attachment: ComposerAttachment = {
        id,
        kind: "image",
        name: part.name ?? known?.name ?? "image",
        mimeType: part.mimeType,
        size: 0,
      };
      if (placed) attachment.inline = true;
      if (src?.startsWith("data:")) attachment.data = src.slice(src.indexOf(",") + 1);
      if (companionPath) {
        attachment.originalPath = companionPath;
        attachment.originalName = companionName;
      }
      const source = part.source ?? known?.source;
      if (source) attachment.source = source;
      attachments.push(attachment);
      if (placed) {
        sawPlaced = true;
        text += inlineToken(id);
      }
      continue;
    }
    if (part.kind === "file" && part.uri) {
      const path = attachmentPath(part.uri);
      if (!path) return { text: entry.prompt, attachments: [], unavailable: part.name };
      const id = part.attachmentId ?? `queued-${entry.id}-${index}`;
      const placed = part.placed === true;
      const attachment: ComposerAttachment = {
        id,
        kind: "link",
        name: part.name,
        mimeType: part.mimeType ?? "",
        size: part.size ?? 0,
        path,
      };
      if (placed) attachment.inline = true;
      if (part.video) attachment.video = part.video;
      if (part.source) attachment.source = part.source;
      attachments.push(attachment);
      if (placed) {
        sawPlaced = true;
        text += inlineToken(id);
      }
      continue;
    }
    if (part.kind === "pasted" && part.text) {
      const id = part.attachmentId ?? `queued-${entry.id}-${index}`;
      const placed = part.placed === true;
      const attachment: ComposerAttachment = {
        id,
        kind: "pasted",
        name: part.name,
        mimeType: "text/plain",
        size: part.text.length,
        text: part.text,
      };
      if (placed) attachment.inline = true;
      attachments.push(attachment);
      if (placed) {
        sawPlaced = true;
        text += inlineToken(id);
      }
      continue;
    }
    // A summary of a document or audio block contains no original bytes. Never
    // report a partial draft as safe to dequeue (also covers unknown file parts).
    return { text: entry.prompt, attachments: [], unavailable: part.name };
  }
  if (entryImages && entryImages.length > 0 && usedImageIds !== undefined) {
    let extraImages: QueuedPromptImage[] | undefined;
    for (let i = 0; i < entryImages.length; i += 1) {
      const image = entryImages[i]!;
      if (!usedImageIds.has(image.id)) {
        if (extraImages === undefined) extraImages = [];
        extraImages.push(image);
      }
    }
    if (extraImages) {
      attachments.unshift(...(await queuedAttachments(extraImages, readImage)));
    }
  }
  const finalText = sawTextPart || sawPlaced ? text : withoutAttachedFileNotes(entry.prompt) || text;
  return { text: finalText, attachments };
}
