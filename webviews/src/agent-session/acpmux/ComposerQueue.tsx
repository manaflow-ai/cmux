// Prompts waiting for the running turn, listed in the chat transcript. Standalone composers use compact rows: one muted line each, cut
// with an ellipsis, with no header and no number (Leo, 2026-10-21, as ChatGPT and Codex draw them);
// the list's own name ("Queued prompts") says what they are. The list takes its own
// place at the top of the composer form, over its location strip, so the transcript, a question
// waiting for an answer and the pull requests above the composer each keep theirs: none is cut
// off or drawn over, and the transcript scrolls in what is left.
//
// Keyboard first: ↑ on an empty prompt goes to the last row; on a row, ↑/↓ move between rows (↓
// past the last goes back to the prompt), Return edits it in place, ⌥↑/⌥↓ move it in the queue
// and Delete removes it. Esc goes back to the prompt.
//
// Every row shows its actions on hover and while focus is in the row: Steer (its word beside its ↪
// glyph), a pencil that takes the prompt back into the composer to edit, and a trash can that deletes
// it (Leo, 2026-10-21: "I thought we had a trash can"). A held prompt (folder trust) shows the same
// row without Steer. There is no ⋯ menu (2026-11-28): Edit message in place, Open in side chat (where
// the chat can open one) and Turn off queueing (queueing.ts) are in the row's right-click menu. Steer
// is the user's override: it steers the
// prompt into the running turn and stops only its current step, so the agent reads it at once and
// the turn runs on. An agent that cannot steer (Antigravity, Gemini) cannot read it mid-turn, so
// Steer stops the running turn and runs the prompt next (`_acpmux/queue_edit` `steer`): a deliberate Steer
// reaches the model now, never only after the turn (Lucas, 2026-11-28). Only a
// click steers, never a key: a held or repeated key once sent row after row (claude-sr2,
// 2026-10-20). The row's right-click menu has Steer, Edit message, Open in side chat, Turn off
// queueing, the moves and Delete.
//
// Another agent's message waiting in the queue (`message`, direct.ts `queuedMessage`) is not the
// person's prompt, and it is no row here (Leo, 2026-10-25: "I don't know why these things are queued
// up"): the transcript draws it at once as its received card, with its actions in the card's ⋯ menu
// (conversation/queuedMessages.ts). The rows, the fold and its count are the person's prompts alone.
//
// A prompt's images show as small thumbnails under its text (QueuedImages.tsx), each opening the
// image viewer; while it is edited each has a remove control, and Save keeps only the images left
// (Leo, 2026-10-21). A video is one tile, and one row of tiles at most, the rest a "+N".
//
// After a failed turn acpmux pauses the queue: a note above the rows says so, with Resume.
//
// Prompts the pane holds for the folder's trust answer (trustHeld.ts) come last, after one note,
// "Waiting for folder trust", drawn as the paused note is: they can be edited and deleted, and go
// in order after Trust. acpmux does not have them yet, so they cannot steer, move or open a side chat.
//
// A long queue folds (Leo, 2026-10-14): past three of the person's queued prompts it shows the next two and one
// "N more queued" row, which opens the whole list in place and closes it back ("Show less"). The
// fold is a button (aria-expanded) under the list, outside its scrolling, so ↑ from the prompt
// reaches it first and no row runs under it. Opened, the list keeps about its folded height
// (composerStates.css), so the chat above moves one row at most, and scrolls freely: a scroll rests
// where it stops, its end too. It stays open for its chat until closed (not across reloads);
// prompts sent now always show.
import { sameJson } from "./sameJson";
import { observeElementResize, createSharedResizeObserver } from "../../ui/sharedResizeObserver";
import { RESUME_NOTE_DELAY_MS, useAfterDelay } from "./afterDelay";
import React, { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, useEffectEvent } from "react";
import { createPortal } from "react-dom";
import { Icon } from "./icons/Icon";
import { QueuedImages } from "./QueuedImages";
import { queuedFileAttachments, queuedTiles, type QueuedVideo } from "./queuedImagesModel";
import { framesNoteVideo } from "./composer/videoPrompt";
import type { AcpmuxRow, AcpmuxSnapshot, QueueEdit } from "./model";
import { resumePausedQueue } from "./queuePause";
import { withoutAttachedFileNotes, type ComposerAttachment } from "./attachments";
import { usePaneLanguage, type Translate } from "./i18n";
import { ContextMenu, type ContextMenuItem } from "../../ui/ContextMenu";
import { KeyHint } from "../../ui/KeyHint";
import { playSendMorph } from "./conversation/sendMorph";

import { lacksImageBytes, ownQueue, queuedPromptRestore } from "./conversation/queuedMessages";
import { setQueueing, useQueueing } from "./queueing";
import { AuthorChip } from "./multiplayer/Faces";
import { pickedSkillsOf, withSkillDollars, withoutSkillDollars, type SlashCommand } from "./slashCommands";
import { SkillWordsContext, type SkillWords, useSkillWords } from "./conversation/skillWords";
import { answerPreview } from "./conversation/nextStepAsk";
import { withSkillWords } from "./conversation/withSkillWords";
import { claimedReply } from "./conversation/waitingAskStore";
import { type QueuedEntry, shownText, heldReason, uniqueById } from "./composerQueueModel";
import {
  parseAnnotatedPrompt,
  rememberSentAnnotations,
  withRequest,
  withoutAnnotationsBlock,
} from "./annotations/annotationModel";
import { AnnotationChip } from "./annotations/AnnotationChip";
import { UserBubble } from "./conversation/UserBubble";
import { ROW_ICON } from "./conversation/messageActionsModel";
import { sendPromptNow } from "./conversation/pendingSteerModel";
import { PendingActionsRow, useSentNow } from "./conversation/PendingSteer";
import { TurnActionsContext } from "./conversation/turnActions";
import { acpmuxPerf } from "./perf";
import { rovingTabStopProps } from "../../ui/listRowKeyboard";
import { isEditableTarget } from "../../ui/keyStyle";
import { watchPress } from "../../ui/pressRelease";
import { revealControls } from "../../ui/revealCover";
import { focusRoute } from "../../ui/focusRoute";
import { intl } from "../../ui/intl";
import { Tooltip } from "../../ui/Tooltip";
import { noteUnpopOrigin } from "./conversation/unpopMorph";
/** Asks and modals that own keyboard shortcuts while open (Stop & send ⌘↩ yields to them). */
const OPEN_ASK_SELECTOR =
  ".acpmux-permission-ask, .acpmux-permission-panel, .acpmux-question, .acpmux-trust-ask, .acpmux-secret-card, .acpmux-elevation-card, .acpmux-pending-ask";

function hasOpenAsk(node: Element | null | undefined, doc?: Document): boolean {
  const scope = node?.closest(".acpmux-main") ?? node?.ownerDocument ?? doc;
  return Boolean(scope?.querySelector(OPEN_ASK_SELECTOR));
}

/** A queue longer than this folds; folded, it shows `FOLD_SHOWS` prompts. */
const FOLD_AT = 3;
const FOLD_SHOWS = 2;
/** Chats whose long queue is open, for this page's life. */
const openQueues = new Set<string>();

// One `user` row per queued entry object so transcript-rendered queued prompts reuse UserBubble
// (identical bubble, inline/strip attachments, videos, files, and annotations as normal messages)
// without remounting on unrelated composer renders.
const queuedBubbleRows = new WeakMap<QueuedEntry, AcpmuxRow>();
let queuedBubbleVersion = 0;

/// Transcript-rendered queued user bubble: claims any active send morph on its first mount when newly
/// queued, so non-steering harnesses (e.g. Antigravity) share the same smooth send animation as Claude
/// instead of leaving a ghost overlay flickering over the emptied composer text box.
function QueuedTranscriptBubble({
  promptId,
  entering,
  children,
}: {
  promptId: string;
  entering: boolean;
  children: React.ReactNode;
}) {
  const ref = useRef<HTMLDivElement>(null);
  const morphOnMount = useEffectEvent(() => {
    if (entering && ref.current) playSendMorph(ref.current);
  });
  useLayoutEffect(() => {
    morphOnMount();
  }, []);
  return (
    <div ref={ref} className="cv-user" data-queued-prompt-id={promptId}>
      {children}
    </div>
  );
}

function queuedUserRow(entry: QueuedEntry): AcpmuxRow {
  let row = queuedBubbleRows.get(entry);
  if (!row) {
    row = {
      id: `queued-prompt-${entry.id}`,
      version: ++queuedBubbleVersion,
      at: 0,
      kind: "user",
      text: entry.prompt,
      promptId: entry.id,
      queued: entry.id,
      untyped: true,
      ...(entry.author ? { author: entry.author } : {}),
      ...(entry.images?.length ? { images: entry.images } : {}),
      ...(entry.inlineParts?.length ? { inlineParts: entry.inlineParts } : {}),
    };
    queuedBubbleRows.set(entry, row);
  }
  return row;
}

// The list rests on whole rows (captures of 436917b and f1a737b, 2026-10-15). Its height is the bottom of the last row fitting under its cap: the CSS cap folded, the third row's bottom opened; opening lands at the top. A keyboard-focused row scrolls in whole (the paused note with the first). A press never scrolls the list: the row moved before the release, so a click on an edge-cut row hit another or none (Leo, 2026-10-20). An edge-cut row still draws (a blank slot read as a missing prompt).

function offsets(list: HTMLElement, el: Element) {
  const origin = list.getBoundingClientRect().top - list.scrollTop;
  const rect = el.getBoundingClientRect();
  return { top: rect.top - origin, bottom: rect.bottom - origin };
}

/** Sizes the list to whole rows under its cap. */
function fitList(list: HTMLElement) {
  // The list's own window (a test's DOM has no global one).
  const style = list.ownerDocument.defaultView?.getComputedStyle(list);
  if (!style) return;
  const pad = parseFloat(style.paddingBottom) || 0;
  const items = [...list.children].filter((el) => !el.hasAttribute("hidden"));
  const rows = items.filter((el) => el.classList.contains("acpmux-queued"));
  const opened = list.hasAttribute("data-unfolded") && rows.length > 3;
  // Where the list would end after each part: its bottom, or for the last, below the padding (padding under a cut row would show the next row's top).
  const ends = items.map((el, index) => offsets(list, el).bottom + (index === items.length - 1 ? pad : 0));
  let cap = opened ? offsets(list, rows[2]).bottom : parseFloat(style.getPropertyValue("--acpmux-queue-max")) || 132;
  // The paused note and next prompt always show whole, even past the cap.
  if (rows[0]) cap = Math.max(cap, ends[items.indexOf(rows[0])]);
  const fit = ends.filter((end) => end <= cap + 0.5).at(-1) ?? cap;
  const height = `${fit}px`;
  if (list.style.maxHeight !== height) list.style.maxHeight = height;
}

/// The fit-ready marker is a paint boundary, but a gallery/test DOM may lack requestAnimationFrame; keep marker and cleanup deterministic there.
function requestFitFrame(document: Document, callback: FrameRequestCallback): number {
  const view = document.defaultView;
  if (typeof view?.requestAnimationFrame === "function") return view.requestAnimationFrame(callback);
  if (typeof globalThis.requestAnimationFrame === "function") return globalThis.requestAnimationFrame(callback);
  return setTimeout(() => callback(Date.now()), 0) as unknown as number;
}

function cancelFitFrame(document: Document, handle: number): void {
  const view = document.defaultView;
  if (typeof view?.cancelAnimationFrame === "function") view.cancelAnimationFrame(handle);
  else if (typeof globalThis.cancelAnimationFrame === "function") globalThis.cancelAnimationFrame(handle);
  else clearTimeout(handle);
}

/** Scrolls so `row` shows whole, from its top (the paused note's, for the first). */
function reveal(list: HTMLElement, row: HTMLElement) {
  const { top, bottom } = offsets(list, row);
  const view = list.clientHeight;
  let to = list.scrollTop;
  if (top < to - 0.5) {
    const before = row.previousElementSibling;
    const anchor = before && !before.classList.contains("acpmux-queued") ? before : row;
    to = anchor === list.firstElementChild ? 0 : offsets(list, anchor).top;
  } else if (bottom > to + view + 0.5) {
    const starts = [...list.children].map((el) => offsets(list, el).top);
    to = starts.find((start) => start >= bottom - view - 0.5) ?? bottom - view;
  }
  if (Math.abs(to - list.scrollTop) > 0.5) list.scrollTop = to;
}

/// A prompt's videos in order for their tiles (QueuedImages.tsx): a file part's `video`, or after a reload the following frames note (composer/videoPrompt.ts `framesNote`).
function promptVideos(entry: QueuedEntry): QueuedVideo[] | undefined {
  const videos: QueuedVideo[] = [];
  // The last video a file part described; its own note adds nothing.
  let described: string | undefined;
  for (const part of entry.inlineParts ?? []) {
    if (part.kind === "text") {
      const noted = framesNoteVideo(part.text);
      if (noted && noted.name !== described) videos.push(noted);
      if (noted) described = undefined;
    } else if (part.kind !== "image" && part.video) {
      videos.push({ name: part.name, durationMs: part.video.durationMs, frames: part.video.frames.length });
      described = part.name;
    }
  }
  return videos.length ? videos : undefined;
}

/// The most a held list may grow to: the dock's max-height and the pane under its 44px header less the transcript's least room (64px, bottomStack.css), whichever is less. Not the resting cap (--acpmux-queue-max): a row opened under the pointer may pass it so nothing under the pointer moves.
function heldCap(list: HTMLElement, now: number): number {
  const view = list.ownerDocument.defaultView;
  let cap = Infinity;
  const dock = list.closest<HTMLElement>(".acpmux-dock");
  const dockMax = dock ? parseFloat(view?.getComputedStyle(dock).maxHeight ?? "") : NaN;
  if (dock && Number.isFinite(dockMax)) cap = Math.min(cap, now + dockMax - dock.getBoundingClientRect().height);
  const main = list.closest<HTMLElement>(".acpmux-main");
  if (main) cap = Math.min(cap, now + list.getBoundingClientRect().top - (main.getBoundingClientRect().top + 44 + 64));
  return cap;
}

/** Row `id` of `list` by prompt id (no selector escaping: an id may hold any character). */
function rowOf(list: HTMLElement | null | undefined, id: string): HTMLElement | undefined {
  return [...(list?.querySelectorAll<HTMLElement>(":scope > .acpmux-queued") ?? [])].find(
    (row) => row.dataset.promptId === id,
  );
}

/** Sets the row's whole text as tooltip only when its one line is cut off. */
function titleWhenTruncated(event: React.PointerEvent<HTMLElement>, prompt: string) {
  const button = event.currentTarget;
  const text = button.firstElementChild ?? button;
  // Hover actions lie over the text's end (`.ui-reveal-text`), cutting it too. A one-line box's scrollWidth never falls under clientWidth, so fitting text is measured by content width.
  const covered = parseFloat(getComputedStyle(text).getPropertyValue("--ui-reveal-controls-w")) || 0;
  const cut = text.scrollWidth > text.clientWidth || (covered > 0 && contentWidth(text) > text.clientWidth - covered);
  if (cut || text.scrollHeight > text.clientHeight + 1) button.title = prompt;
  else button.removeAttribute("title");
}

/// A queued prompt's words in its row. A skill's `/name`, and the command it starts with, draw as in
/// the prompt's bubble (SkillWord.tsx). An answer to an ask (a card clicked while the turn runs,
/// nextStepAsk.ts `answerPrompt`) reads as the answer, the question it answers muted after it,
/// never its raw `> ` quote (Leo, 2026-11-19: "odd looking").
function QueuedPromptWords({ prompt, skills }: { prompt: string; skills: SkillWords }) {
  const answered = answerPreview(prompt);
  const words = (text: string) =>
    withSkillWords(withoutSkillDollars(text, skills), skills.words, undefined, skills.leading);
  // A quote the card's claims know reads as its answer alone (`claimedReply`), as before the row's preview.
  if (!answered) return <>{words(claimedReply(prompt) ?? prompt)}</>;
  return (
    <>
      {words(answered.answer)}
      <span className="acpmux-queued-quote">{answered.question}</span>
    </>
  );
}

/** The width `el`'s content lays out at, whatever its box cuts. */
function contentWidth(el: Element): number {
  const range = document.createRange();
  range.selectNodeContents(el);
  return range.getBoundingClientRect?.().width ?? 0;
}

/// Bridge failures whose request may have reached acpmux (late answer, socket closed after sending, or reply malformed or lost after the edit applied: `native.failed`); every other rejection (`native.not_connected`, a typed refusal) means not applied.
const UNCERTAIN_CODES = new Set([
  "native.timed_out",
  "native.failed",
  "transport.closed",
  "transport.stale_connection",
]);
const mayHaveReachedAcpmux = (error: unknown) => {
  const code = (error as { code?: unknown } | null)?.code;
  return typeof code === "string" && UNCERTAIN_CODES.has(code);
};

/// Imperative actions the composer drives on the queue without breaking React.memo on keystrokes.
export type ComposerQueueHandle = {
  /// Stops the running turn and sends the next sendable queued prompt (⌘↩ while Stop & send is active).
  stopAndSend(): boolean;
  /// Pulls all editable own queued prompts into the composer in queue order (↑ at the upmost line of the composer).
  pullAllToComposer(
    restoreAll?: (items: readonly { text: string; attachments: ComposerAttachment[] }[]) => void,
  ): boolean;
};

/// Memoised: the composer renders on every key; unchanged props draw and lay out nothing.
const restoredWireText = (original: string, clean: string, skills: SkillWords) =>
  withRequest(original, withSkillDollars(clean, skills, pickedSkillsOf(original, skills)));

export const ComposerQueue = React.memo(function ComposerQueue({
  queue,
  chat,
  paused,
  pauseReason,
  pauseSaid = false,
  heldUntil,
  running = true,
  canSteer = true,
  hasRunningSubagents = false,
  t,
  onRemove,
  onCancelEdit,
  onPullAll,
  onChange,
  onLost,
  onLeave,
  onList,
  transcriptTarget,
  readImage,
  readLocalDraft,
  onRestoreUnavailable,
  onSideChat,
  commands,
  handle,
  wakeNoteDelayMs = RESUME_NOTE_DELAY_MS,
}: {
  /// How long a prompt held for a waking Cloud machine waits before its note says so (afterDelay.ts); gallery settled variants pass 0.
  wakeNoteDelayMs?: number;
  queue: AcpmuxSnapshot["queue"];
  /// The chat the queue belongs to: a long queue opened stays open for it.
  chat?: string;
  /// A turn failed; the queue waits for Resume (acpmux `queuePaused`).
  paused?: boolean;
  /// That turn's error (queuePause.ts), named by the paused note.
  pauseReason?: string;
  /// Another surface already says the pause with reason and Resume: the paused note stays out, prompts stay listed. The composer passes none since its status dot was removed (Leo, 2026-11-30).
  pauseSaid?: boolean;
  /// The account's rate limit holds every turn until this time (Unix ms, `rateLimitedUntil`): what
  /// was sent meanwhile waits here, and the note says until when instead of leaving it unsaid.
  heldUntil?: number;
  /// Whether a turn is currently running in this chat. While idle (e.g. queue paused after an
  /// error or stop), the row action sends immediately with no running turn to interrupt or steer,
  /// so it labels itself "Send now" with no stop-turn tooltip.
  running?: boolean;
  /// Whether the running harness takes a mid-turn steer (`summary.steering !== false`). When false
  /// (Antigravity, Gemini) while a turn runs, clicking the row action cancels the running turn and
  /// sends next, so the button labels itself "Stop & send" instead of "Steer".
  canSteer?: boolean;
  /// Whether subagents are actively running in this chat: on a non-steering harness, stopping the
  /// turn cancels them too, so the Stop & send tooltip warns about running subagents.
  hasRunningSubagents?: boolean;
  t: Translate;
  /// Withdraws a waiting prompt; false when it already started.
  onRemove?(id: string): Promise<boolean>;
  /// Pulls a queued prompt into the composer with its text and images.
  onCancelEdit?(id: string, text: string, attachments: ComposerAttachment[]): Promise<boolean>;
  /// Withdraws and restores multiple queued prompts at once in queue order; returns per-item removal success.
  onPullAll?(
    items: readonly { id: string; text: string; attachments: ComposerAttachment[] }[],
  ): Promise<readonly boolean[]>;
  /// Changes a waiting prompt (`_acpmux/queue_edit`); false when it already started.
  onChange?(id: string, edit: QueueEdit): Promise<boolean>;
  /// An edit of a prompt that started meanwhile: its text goes back to the prompt. `id` is the row.
  onLost?(text: string, id: string): void;
  /// Focus leaves the queue for the prompt.
  onLeave?(): void;
  /// Hears the list mount (element) and leave (null): the composer marks its form `data-queue` from it, never `:has(> .acpmux-composer-queue)` (transcript-motion-model step 7).
  onList?(list: HTMLOListElement | null): void;
  /** The transcript owns the list’s scroll and height. Null while its row is offscreen. */
  transcriptTarget?: HTMLElement | null;
  /// Reads a queued prompt's image by acpmux id as a data URL (`_acpmux/attachment`).
  readImage?(id: string): Promise<string | undefined>;
  /// The pane still owns the complete draft while it waits for trust or an agent start.
  readLocalDraft?(id: string): { text: string; attachments: ComposerAttachment[] } | undefined;
  onRestoreUnavailable?(message: string): void;
  /// Opens a side chat asking this prompt (as `/btw`) and withdraws it; false when it already started. Absent where no side chat opens.
  onSideChat?(id: string, prompt: string): Promise<boolean>;
  /// The chat's commands: queued prompts read Codex skills `/name`; an edit saves them as `/$name` (slashCommands.ts), including skills added in the edit.
  commands?: readonly SlashCommand[];
  /// Stable ref from the composer for keyboard shortcuts (⌘↩ Stop & send, ↑ edit latest follow-up).
  handle?: React.RefObject<ComposerQueueHandle | null>;
}) {
  acpmuxPerf.render("composer:queue");
  const inTranscript = transcriptTarget !== undefined;
  const seenTranscript = useRef<{ chat: string | undefined; ids: Set<string> }>({
    chat,
    ids: new Set(queue.map((entry) => entry.id)),
  });
  if (seenTranscript.current.chat !== chat) {
    seenTranscript.current = { chat, ids: new Set(queue.map((entry) => entry.id)) };
  }
  useLayoutEffect(() => {
    for (const entry of queue) seenTranscript.current.ids.add(entry.id);
  }, [queue]);
  const skills = useSkillWords(commands);
  // A row leaves once removed; it returns only if acpmux kept it waiting.
  const [leaving, setLeaving] = useState<ReadonlySet<string>>(new Set());
  const leavingNow = useRef(leaving);
  leavingNow.current = leaving;
  const { ids: sentNow, sending: sendingNow } = useSentNow();
  const queueing = useQueueing();
  const [editing, setEditingId] = useState<string>();
  // The open edit as the latest render saw it, for calls settling later.
  const editingNow = useRef<string | undefined>(undefined);
  editingNow.current = editing;
  // Prevents a second ArrowUp from double-pulling rows while an earlier pull is awaiting removal.
  const pullingAll = useRef(false);
  // Guards async pull-all continuations if this chat's queue unmounts on a chat switch.
  const mounted = useRef(true);
  useLayoutEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);
  // Each row's latest Save: an older one settling after a newer began must not reopen superseded text.
  const saveGeneration = useRef(new Map<string, number>());
  // Unanswered Saves per row. Cancel and edit waits for them: a Save in flight changes the text it hands the composer, and one failing after the row was taken back would restore its text beside it.
  const savesPending = useRef(new Map<string, number>());
  const settleSave = (id: string) => {
    const left = (savesPending.current.get(id) ?? 1) - 1;
    if (left > 0) savesPending.current.set(id, left);
    else savesPending.current.delete(id);
  };
  // The authoritative queue and rows hidden pending removal, for calls settling later.
  const queueNow = useRef(queue);
  queueNow.current = queue;
  // Typed text of Saves that failed before acpmux had them while another editor was open (or a sibling's recovery was claimed): each waits per row for a free editor.
  const recovered = useRef(new Map<string, { text: string; original: string; initial?: string; generation: number }>());
  // The images the open edit drops from its prompt.
  const [dropped, setDropped] = useState<ReadonlySet<string>>(new Set());
  const setEditing = (id: string | undefined) => {
    setDropped(new Set());
    setEditingId(id);
  };
  // Rows opened to their whole text (a row shows two lines until opened).
  const [open, setOpen] = useState<ReadonlySet<string>>(new Set());
  // Whether a long queue shows whole (the composer keys this component by chat).
  const [unfolded, setUnfolded] = useState(() => chat !== undefined && openQueues.has(chat));
  // The person's prompts only: another agent's message draws in the transcript.
  const shown = uniqueById(ownQueue(queue)).filter((entry) => !leaving.has(entry.id));
  const queuedTurnActions = useMemo(() => (readImage ? { promptImage: readImage } : {}), [readImage]);
  // Keep annotated replies' numbered markers live while their prompt waits in the queue.
  useEffect(() => {
    for (const entry of shown) {
      if (entry.retry) continue;
      const annotated = parseAnnotatedPrompt(entry.prompt);
      if (annotated?.annotations.length) rememberSentAnnotations(annotated.annotations);
    }
  }, [shown]);
  // A waking machine stays hidden at first (cloudWake.ts, afterDelay.ts): the held prompt shows at once, its note line is there empty from the same frame until the wake exceeds the threshold, then "Waking the machine…" fades in.
  const wakeNoteShown = useAfterDelay(
    shown.some((entry) => entry.waking),
    wakeNoteDelayMs,
  );
  // The fit, hold and refocus layout effects run only when something they draw from changes (rows and state, fold, open edit, notes, skill words, strings), so other renders read no row's box. A row's own height change (images read) is the rows' ResizeObserver's.
  // Opening or closing a row under the pointer never moves what is under it (Leo, 2026-10-30: "its expansion animation makes the hovered buttons shift layout"). Row actions sit on its last line (composerStates.css) and the list sits on the composer, so the list grows and shrinks at its top by exactly the row's change, at once, without animation. Until the pointer leaves, the list keeps that height; then it fits its rows.
  const held = useRef(false);
  // The pointer that pressed a row's text, read by its click.
  const pressedBy = useRef<string>(undefined);
  // A row the pointer just toggled, with its height and the list's before, for the layout effect that sizes the list.
  const resized = useRef<{ id: string; row: number; list: number }>(undefined);
  // The row whose pointer toggle holds the list; the hold goes with it.
  const heldId = useRef<string>(undefined);
  // While a hold lasts: observers that give room back when the surrounding stack grows.
  const holding = useRef<{ disconnect(): void }>(undefined);
  /** Ends the hold now: the list fits its rows again. */
  const release = (current: HTMLElement | null) => {
    held.current = false;
    heldId.current = undefined;
    holding.current?.disconnect();
    holding.current = undefined;
    if (!current) return;
    // Fit while [data-held] still disables the max-height transition, and force a style read before it returns: the list shrinks at once, never animating over a blank band.
    current.style.removeProperty("min-height");
    fitList(current);
    void current.ownerDocument.defaultView?.getComputedStyle(current).maxHeight;
    current.removeAttribute("data-held");
  };
  const toggle = (id: string, hovered: boolean) => {
    // Only a hovering pointer's click holds: a key or touch has no pointer to leave, and must never block fitting.
    held.current = hovered;
    heldId.current = hovered ? id : undefined;
    const current = list.current;
    const row = rowOf(current, id);
    resized.current =
      hovered && current && row
        ? { id, row: row.getBoundingClientRect().height, list: current.getBoundingClientRect().height }
        : undefined;
    if (!hovered) {
      current?.style.removeProperty("min-height");
      current?.removeAttribute("data-held");
    }
    setOpen((current) => {
      const next = new Set(current);
      if (!next.delete(id)) next.add(id);
      return next;
    });
  };
  // The list follows the pointer-toggled row by exactly its change, before paint.
  useLayoutEffect(() => {
    const was = resized.current;
    const current = list.current;
    if (!was || !current) return;
    resized.current = undefined;
    const row = rowOf(current, was.id);
    if (!row) return;
    const want = Math.max(0, was.list + row.getBoundingClientRect().height - was.row);
    // Never past the list's cap or the room the pane leaves the stack, or a long prompt in a short pane pushes the composer off. Past it, the list scrolls.
    const height = Math.min(want, Math.max(was.list, heldCap(current, was.list)));
    current.setAttribute("data-held", "");
    current.style.maxHeight = `${height}px`;
    current.style.minHeight = `${height}px`;
    // Capped: scroll the opened row's end (error, last lines) into view.
    if (height < want - 0.5) {
      const end = offsets(current, row).bottom - current.clientHeight;
      if (end > current.scrollTop) current.scrollTop = end;
    }
  }, [open]);
  // A hold ends when its row leaves the queue (deleted, sent, steered, run) or the held height exceeds
  // what the remaining rows need: the list fits at once, no blank band until pointerleave.
  useLayoutEffect(() => {
    const current = list.current;
    if (!held.current || !current) return;
    const rows = [...current.querySelectorAll<HTMLElement>(":scope > .acpmux-queued")];
    if (!heldId.current || !rows.some((row) => row.dataset.promptId === heldId.current)) return release(current);
    const last = current.lastElementChild;
    const pad = parseFloat(current.ownerDocument.defaultView?.getComputedStyle(current).paddingBottom ?? "") || 0;
    const need = last ? offsets(current, last).bottom + pad : 0;
    if (need < parseFloat(current.style.minHeight || "0") - 0.5) release(current);
  }, [
    queue,
    leaving,
    sentNow,
    editing,
    dropped,
    open,
    unfolded,
    inTranscript,
    paused,
    pauseReason,
    pauseSaid,
    heldUntil,
    wakeNoteShown,
    skills,
    t,
  ]);
  // A held list gives room back when the stack around it grows (card or question arrives, pane
  // shortens): past the room the pane leaves, or what a part above gave up since the hold began
  // (bottomStack.css shrinks those first), it shrinks and scrolls. During a hold a ResizeObserver
  // watches the dock, pane, parts above and their contents, and a MutationObserver watches arrivals;
  // both disconnect when the hold or list ends.
  useLayoutEffect(() => {
    const current = list.current;
    if (inTranscript || !held.current || !current) {
      holding.current?.disconnect();
      holding.current = undefined;
      return;
    }
    if (holding.current || typeof ResizeObserver === "undefined") return;
    const view = current.ownerDocument.defaultView;
    const dock = current.closest<HTMLElement>(".acpmux-dock");
    const main = current.closest<HTMLElement>(".acpmux-main");
    /// Parts of the stack above the list (question, permission card, notices).
    const above = () =>
      dock
        ? [...dock.querySelectorAll<HTMLElement>(":scope > *, :scope > .acpmux-composer > *")].filter(
            (part) =>
              part !== current &&
              !part.contains(current) &&
              (part.compareDocumentPosition(current) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0,
          )
        : [];
    /// How much of its own height (to max-height) the stack has squeezed out of a part.
    const squeezed = (part: HTMLElement) => {
      const max = parseFloat(view?.getComputedStyle(part).maxHeight ?? "");
      return Math.max(0, Math.min(part.scrollHeight, Number.isFinite(max) ? max : Infinity) - part.clientHeight);
    };
    // What each part had given up when the hold began: only later shrinkage is handed back, so the
    // hold never moves the list under the pointer.
    const before = new WeakMap(above().map((part) => [part, squeezed(part)]));
    const shrinkToRoom = () => {
      if (!held.current || !current.isConnected) return;
      const box = current.getBoundingClientRect();
      let room = heldCap(current, box.height);
      for (const part of above()) room = Math.min(room, box.height - (squeezed(part) - (before.get(part) ?? 0)));
      if (room >= box.height - 0.5) return;
      const min = parseFloat(view?.getComputedStyle(current).getPropertyValue("--acpmux-stack-row-min") ?? "") || 34;
      const height = `${Math.max(min, room)}px`;
      current.style.maxHeight = height;
      current.style.minHeight = height;
    };
    const observer = createSharedResizeObserver(shrinkToRoom);
    const watch = () => {
      for (const part of above()) for (const box of [part, ...part.children]) observer.observe(box);
      for (const box of [dock, main]) if (box) observer.observe(box);
    };
    watch();
    // Later-arriving parts, or a card a part gains, are watched too and measured at once.
    const arrivals = new (view?.MutationObserver ?? MutationObserver)(() => {
      watch();
      shrinkToRoom();
    });
    if (dock) arrivals.observe(dock, { childList: true, subtree: true });
    holding.current = {
      disconnect() {
        observer.disconnect();
        arrivals.disconnect();
      },
    };
  });
  useEffect(
    () => () => {
      holding.current?.disconnect();
      holding.current = undefined;
    },
    [],
  );
  /** Fits the list to its rows unless a pointer-opened row holds its height. */
  const fit = (current: HTMLElement) => {
    if (!held.current) fitList(current);
  };
  // The open edit; a prompt starting mid-edit hands it to the prompt.
  const draft = useRef<{ id: string; original: string; initial?: string; text: string }>(undefined);
  // A refreshed listing can replace a row while its editor still has focus.
  // Hold the text the editor opened on, including before the first keystroke.
  const editableText = (prompt: string) =>
    withoutSkillDollars(withoutAttachedFileNotes(parseAnnotatedPrompt(prompt)?.request ?? prompt), skills);
  const beginEdit = (entry: QueuedEntry) => {
    if (entry.previewOnly || entry.author !== undefined) return;
    const initial = editableText(entry.prompt);
    draft.current = { id: entry.id, original: entry.prompt, initial, text: initial };
    setEditing(entry.id);
  };
  // Reopens the next waiting recovery once the editor is free; a row gone by then hands its text to
  // the composer, and one saved again since is dropped (the newer save counts).
  const reopenRecovered = () => {
    for (const [id, waiting] of recovered.current) {
      // The authoritative queue decides if a row is gone, never what is drawn: a row hidden for a pending
      // removal may come back if refused, so its text waits for the answer.
      const row = queueNow.current.find((entry) => entry.id === id && entry.author === undefined);
      if (row && leavingNow.current.has(id)) continue;
      recovered.current.delete(id);
      if (!row) onLost?.(restoredWireText(waiting.original, waiting.text, skills), id);
      else if (saveGeneration.current.get(id) === waiting.generation) {
        editingNow.current = id;
        draft.current = { id, original: waiting.original, initial: waiting.initial, text: waiting.text };
        setEditing(id);
        return;
      }
    }
  };
  // The layout effect below runs only on queue changes and calls the latest closure.
  const reopenRecoveredRef = useRef(reopenRecovered);
  reopenRecoveredRef.current = reopenRecovered;
  // Revisit a waiting recovery when the queue, the pending-removal rows, or the editor change: a
  // refused removal restores the row and text, an accepted one hands the text to the composer.
  useLayoutEffect(() => {
    if (editing === undefined && recovered.current.size > 0) reopenRecoveredRef.current();
  }, [queue, leaving, editing]);
  // The row a move keeps focus on, once the new order draws.
  const refocus = useRef<string>(undefined);
  const refocusTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const refocusSeq = useRef(0);
  const list = useRef<HTMLOListElement>(null);
  const listHeard = useRef(onList);
  useLayoutEffect(() => {
    listHeard.current = onList;
  });
  const attachList = useCallback((node: HTMLOListElement | null) => {
    list.current = node;
    listHeard.current?.(node);
  }, []);
  const unfold = (next: boolean) => {
    setUnfolded(next);
    if (chat === undefined) return;
    if (next) openQueues.add(chat);
    else openQueues.delete(chat);
  };
  // Row to focus once drawn: the next after a leaving row when folded.
  const focusNext = useRef<string>(undefined);
  const focusNextTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const focusNextSeq = useRef(0);
  const focusTimersMounted = useRef(true);
  const foldButton = useRef<HTMLButtonElement>(null);
  // A press in the list until release: the focus it gives a row does not scroll the list.
  const pressing = useRef(false);
  // The press's watch (pressRelease.ts); a queue gone mid-press leaves no listener.
  const stopPress = useRef<() => void>(undefined);
  useEffect(() => {
    focusTimersMounted.current = true;
    return () => {
      focusTimersMounted.current = false;
      refocusSeq.current += 1;
      focusNextSeq.current += 1;
      clearTimeout(refocusTimer.current);
      refocusTimer.current = undefined;
      clearTimeout(focusNextTimer.current);
      focusNextTimer.current = undefined;
      stopPress.current?.();
    };
  }, []);
  useEffect(() => {
    setLeaving((current) => {
      const kept = [...current].filter((id) => queue.some((entry) => entry.id === id));
      return kept.length === current.size ? current : new Set(kept);
    });
    // The edited prompt left or became a teammate's (authored record arrived): close the editor and
    // return the typed text to the composer.
    if (editing && !queue.some((entry) => entry.id === editing && entry.author === undefined)) {
      const open = draft.current;
      if (open?.id === editing && open.text.trim() && open.text !== (open.initial ?? open.original))
        onLost?.(restoredWireText(open.original, open.text.trim(), skills), editing);
      draft.current = undefined;
      setDropped(new Set());
      setEditingId(undefined);
      editingNow.current = undefined;
      reopenRecoveredRef.current();
    }
  }, [queue, editing, onLost, skills]);
  // Whole rows only: fit the list height after every draw, on width change, and on row height change
  // (prompt opened fully, images read).
  const watched = useRef<{
    list: HTMLElement;
    stopList: () => void;
    onRowResize: () => void;
    rows: Map<Element, () => void>;
  }>(undefined);
  const fitReadyFrame = useRef<number | undefined>(undefined);
  const wasOpen = useRef(unfolded);
  // Prompts drawn last: one arriving or leaving (send behind the turn, acpmux taking the next)
  // changes height in that frame, never eased (composerStates.css [data-rows-changed]); the reader's
  // own fold, edit and keyboard toggles keep the move token.
  const drawnIds = useRef<string>(undefined);
  useLayoutEffect(() => {
    if (inTranscript) return;
    const current = list.current;
    // A hold belongs to the list the pointer was on: if it leaves (queue emptied) no pointerleave
    // comes, so a later list starts unheld.
    if (watched.current?.list !== current) {
      held.current = false;
      heldId.current = undefined;
    }
    if (current) {
      // Clear the collapsed list's scrollTop before measuring opened rows. A clicked row keeps browser
      // scroll anchoring while the list grows; a stale offset would survive the max-height transition
      // and put a row above the list's top edge (short-pane queue stack regression).
      const opening = unfolded && !wasOpen.current;
      if (opening) current.scrollTop = 0;
      const firstFit = !current.hasAttribute("data-fit-ready");
      const ids = [...current.querySelectorAll<HTMLElement>(":scope > .acpmux-queued")]
        .map((row) => row.dataset.promptId)
        .join("\n");
      const rowsChanged = drawnIds.current !== undefined && drawnIds.current !== ids && unfolded === wasOpen.current;
      drawnIds.current = ids;
      if (rowsChanged) {
        // Fit with the transition off; force a style read before restoring it, as `release` does.
        current.setAttribute("data-rows-changed", "");
        fit(current);
        void current.ownerDocument.defaultView?.getComputedStyle(current).maxHeight;
        current.removeAttribute("data-rows-changed");
      } else fit(current);
      if (firstFit) {
        fitReadyFrame.current = requestFitFrame(current.ownerDocument, () => {
          fitReadyFrame.current = undefined;
          if (current.isConnected) current.setAttribute("data-fit-ready", "");
        });
      }
    }
    wasOpen.current = unfolded;
    if (watched.current?.list !== current) {
      watched.current?.stopList();
      if (watched.current) for (const stop of watched.current.rows.values()) stop();
      watched.current = undefined;
      if (current) {
        let width = current.clientWidth;
        const stopList = observeElementResize(current, () => {
          if (current.clientWidth === width) return;
          width = current.clientWidth;
          fit(current);
        });
        const onRowResize = () => fit(current);
        watched.current = { list: current, stopList, onRowResize, rows: new Map() };
      }
    }
    // Rows drawn now; a gone row stops being watched with its element.
    const watch = watched.current;
    if (watch && current) {
      const nextRows = new Set<Element>(current.querySelectorAll(":scope > .acpmux-queued"));
      for (const [row, stop] of watch.rows) {
        if (!nextRows.has(row)) {
          stop();
          watch.rows.delete(row);
        }
      }
      for (const row of nextRows) {
        if (!watch.rows.has(row)) watch.rows.set(row, observeElementResize(row, watch.onRowResize));
      }
    }
  }, [
    queue,
    leaving,
    sentNow,
    editing,
    dropped,
    open,
    unfolded,
    inTranscript,
    paused,
    pauseReason,
    pauseSaid,
    wakeNoteShown,
    skills,
    t,
  ]);
  useEffect(
    () => () => {
      const document = list.current?.ownerDocument;
      if (fitReadyFrame.current !== undefined && document) cancelFitFrame(document, fitReadyFrame.current);
      fitReadyFrame.current = undefined;
      watched.current?.stopList();
      if (watched.current) {
        for (const stop of watched.current.rows.values()) stop();
        watched.current.rows.clear();
      }
    },
    [],
  );
  useLayoutEffect(() => {
    const id = refocus.current;
    const row = id ? list.current?.querySelector<HTMLElement>(`[data-prompt-id="${id}"]`) : null;
    if (row && document.activeElement !== row) focusRoute(row, "system", "the queue changed: its row");
    // Only while focus is still in the queue (or dropped with the leaving row).
    const next = focusNext.current;
    const into = next ? list.current?.querySelector<HTMLElement>(`[data-prompt-id="${next}"]`) : null;
    const active = document.activeElement;
    if (into && (!active || active === document.body || list.current?.contains(active))) {
      focusNext.current = undefined;
      clearTimeout(focusNextTimer.current);
      focusNextTimer.current = undefined;
      focusRoute(into, "system", "the queue changed: the composer");
    }
  }, [
    queue,
    leaving,
    sentNow,
    editing,
    dropped,
    open,
    unfolded,
    inTranscript,
    paused,
    pauseReason,
    pauseSaid,
    wakeNoteShown,
    skills,
    t,
  ]);
  const act = (id: string, action: () => Promise<boolean>) => {
    setLeaving((current) => new Set(current).add(id));
    const restore = () =>
      setLeaving((current) => {
        const next = new Set(current);
        next.delete(id);
        return next;
      });
    action().then((done) => {
      if (!done) restore();
    }, restore);
  };
  // Who owns each row, as last drawn. A native menu keeps its opening actions: one picked after the
  // row turned out to be a teammate's does nothing.
  const owners = (rows: readonly QueuedEntry[]) =>
    rows.map((entry) => `${entry.id}\u0000${entry.author?.id ?? ""}`).join("\u0001");
  const drawnOwners = useRef("");
  const drawnRows = useRef<readonly QueuedEntry[]>([]);
  useLayoutEffect(() => {
    drawnOwners.current = owners(shown);
    drawnRows.current = shown;
  });
  // Other agents' messages and inbox notices held by a failed turn go in by themselves (acpmux
  // `goes_in_by_itself`) and acpmux reads that hold as not paused, so no note shows (Leo, 2026-11-05:
  // "don't show these kinds of things"). A Stop's hold waits for Resume (`cancel.rs`): `paused`, so
  // the note and Resume stay (#36821, F1). acpmux's own prompts (surge digest, subagent resume) are
  // never rows: they list in Session Info's Background tasks (session-info/agentSide.ts; Leo, 2026-11-24).
  const lang = usePaneLanguage();
  const note = paused && !pauseSaid;
  const holdsUntil = heldUntil !== undefined && heldUntil > Date.now() && shown.length > 0;
  const willStopTurn = running && !canSteer;
  const firstSendable = onChange
    ? shown.find(
        (entry) =>
          entry.author === undefined &&
          !entry.next &&
          !entry.held &&
          !sentNow.has(entry.id) &&
          !sendingNow.has(entry.id),
      )
    : undefined;
  const queueActions = useRef<ComposerQueueHandle>({
    stopAndSend: () => false,
    pullAllToComposer: () => false,
  });
  queueActions.current = { stopAndSend: () => false, pullAllToComposer: () => false };
  useEffect(() => {
    if (!handle) return;
    handle.current = {
      stopAndSend: () => queueActions.current.stopAndSend(),
      pullAllToComposer: (restoreAll) => queueActions.current.pullAllToComposer(restoreAll),
    };
    return () => {
      handle.current = null;
    };
  }, [handle]);
  const canShortcutStopAndSend = willStopTurn && firstSendable !== undefined;
  useEffect(() => {
    if (!canShortcutStopAndSend) return;
    const view = list.current?.ownerDocument.defaultView ?? window;
    const onKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.repeat || event.isComposing || event.keyCode === 229) return;
      if (event.key !== "Enter" || !event.metaKey || event.shiftKey || event.altKey || event.ctrlKey) return;
      const target = event.target as Element | null;
      if (isEditableTarget(target)) return;
      if (target?.closest(`[role="dialog"], [role="menu"], [role="listbox"], ${OPEN_ASK_SELECTOR}`)) return;
      const doc = target?.ownerDocument ?? view.document;
      if (hasOpenAsk(list.current, doc)) return;
      if (queueActions.current.stopAndSend()) event.preventDefault();
    };
    // ui-allow: ⌘↩ triggers Stop & send on the next queued prompt while focus is outside an editor; no src/ui widget watches pane-level keys.
    view.addEventListener("keydown", onKey);
    return () => view.removeEventListener("keydown", onKey);
  }, [canShortcutStopAndSend]);
  // Prompts sent now come first; queued prompts count after them.
  const steering = shown.filter((entry) => entry.next).length;
  // A long queue folds to its next prompts; shown rows are always the first, in order.
  const foldable = !inTranscript && shown.length - steering > FOLD_AT;
  const folded = foldable && !unfolded;
  const visible = folded ? shown.slice(0, steering + FOLD_SHOWS) : shown;

  // The rows, then the fold, in the order ↑ and ↓ walk them.
  const rows = () => [
    ...(list.current?.querySelectorAll<HTMLElement>(".acpmux-queued") ?? []),
    ...(foldButton.current ? [foldButton.current] : []),
  ];
  const focusRow = (index: number) => {
    const all = rows();
    if (index >= all.length) onLeave?.();
    else all[Math.max(0, index)]?.focus();
  };
  // Focus after the row at `index` leaves: the next prompt (a folded queue shows it only once the
  // row is gone), or the previous when it was last.
  const focusAfter = (index: number) => {
    const next = shown[index + 1];
    if (!next) return onLeave?.();
    const row = list.current?.querySelector<HTMLElement>(`[data-prompt-id="${next.id}"]`);
    if (row) return row.focus();
    focusNext.current = next.id;
    const seq = ++focusNextSeq.current;
    clearTimeout(focusNextTimer.current);
    focusNextTimer.current = setTimeout(() => {
      focusNextTimer.current = undefined;
      if (focusTimersMounted.current && focusNextSeq.current === seq && focusNext.current === next.id) {
        focusNext.current = undefined;
      }
    }, 1000);
  };
  const remove = onRemove && ((entry: QueuedEntry) => act(entry.id, () => onRemove(entry.id)));
  // A teammate's prompt in a shared chat: shown with its author, never changed here.
  const theirs = (entry: QueuedEntry) => entry.author !== undefined;
  // While the daemon takes the prompt, its menu and shortcuts must respect the same lock as its buttons.
  const canActOnRow = (entry: QueuedEntry) => !theirs(entry) && !sendingNow.has(entry.id);
  const whileOwnersHold = (items: ContextMenuItem[]): ContextMenuItem[] => {
    const opened = owners(shown);
    return items.map((entry) => ({
      ...entry,
      onSelect: () => {
        if (drawnOwners.current === opened) entry.onSelect();
      },
    }));
  };
  // Use the original draft when the pane still holds it. For a daemon-owned
  // row, a missing attachment must leave the entire prompt queued.
  const restoreEntry = async (entry: QueuedEntry) => {
    const local = readLocalDraft?.(entry.id);
    if (local) return local;
    // A queue listing collapses whitespace even when the prompt fits on one line.
    if (entry.previewOnly) return undefined;
    try {
      const restored = await queuedPromptRestore(entry, readImage);
      if (restored.unavailable !== undefined) {
        if (mounted.current) onRestoreUnavailable?.(t("attachment.unavailable", { name: restored.unavailable }));
        return undefined;
      }
      return lacksImageBytes(restored.attachments) ? undefined : restored;
    } catch {
      return undefined;
    }
  };
  // A refresh can replace just the attachments while images load. Compare their contents in
  // order, as mergeQueue does, so a fresh copy of an unchanged row still comes back.
  const sameRestorablePrompt = (now: QueuedEntry, entry: QueuedEntry) =>
    !now.previewOnly &&
    now.prompt === entry.prompt &&
    sameJson(now.images, entry.images) &&
    sameJson(now.inlineParts, entry.inlineParts);
  const cancelEdit =
    onCancelEdit &&
    (async (entry: QueuedEntry) => {
      // A Save of this row is still out: its answer decides the text (failure returns it to the row's
      // editor), so the row is taken back after the answer.
      if (savesPending.current.has(entry.id)) return;
      const began = saveGeneration.current.get(entry.id);
      const restored = await restoreEntry(entry);
      if (!restored || !mounted.current) return;
      // After images are read the row may be a teammate's or gone: then nothing leaves the queue.
      const now = drawnRows.current.find((row) => row.id === entry.id);
      // A Save begun while images were read changed the row or its editor: don't act on the old text.
      if (!now || theirs(now) || !sameRestorablePrompt(now, entry) || saveGeneration.current.get(entry.id) !== began)
        return;
      // The un-pop: words return to the composer from where the row draws them (unpopMorph.ts).
      noteUnpopOrigin(rowOf(list.current, entry.id));
      await act(entry.id, () => onCancelEdit(entry.id, restored.text, restored.attachments));
    });
  const hasAttachments = (entry: QueuedEntry) => {
    const videos = promptVideos(entry);
    return (
      queuedTiles(entry.images ?? [], videos, entry.inlineParts).length > 0 ||
      queuedFileAttachments(entry.inlineParts, videos, entry.images).length > 0
    );
  };
  // A side chat takes only text, so a prompt with images or file attachments stays queued.
  const sideChat =
    onSideChat &&
    ((entry: QueuedEntry) =>
      entry.previewOnly || hasAttachments(entry) || entry.held
        ? undefined
        : () => act(entry.id, () => onSideChat(entry.id, entry.prompt)));
  // A prompt sent now stays until acpmux takes it: an agent that steers dequeues it once the turn
  // reads it (`dequeued`); otherwise the turn stops and it runs next (`steer`, decided on the agent's
  // `steering`). Hiding it as leaving showed nothing until it ran (live run 2026-10-14). An acpmux
  // older than `steer` refuses: the row sends `send_now`, unless the edit may have applied.
  const sendNow =
    onChange &&
    ((entry: QueuedEntry) => {
      if (entry.next) return;
      void sendPromptNow(entry.id, () =>
        onChange(entry.id, { op: "steer" }).catch((error: unknown) =>
          mayHaveReachedAcpmux(error) ? false : onChange(entry.id, { op: "send_now" }),
        ),
      ).catch(() => undefined);
    });
  const canSendNow = (entry: QueuedEntry) => Boolean(sendNow && !entry.next && !entry.held && !sentNow.has(entry.id));
  queueActions.current = {
    stopAndSend: () => {
      if (!willStopTurn || !firstSendable || !canSendNow(firstSendable) || hasOpenAsk(list.current, document))
        return false;
      sendNow?.(firstSendable);
      return true;
    },
    pullAllToComposer: (restoreAll) => {
      if (!(onPullAll || (onRemove && restoreAll) || onCancelEdit) || pullingAll.current) return false;
      const targets = shown.filter(
        (entry) => !theirs(entry) && !leavingNow.current.has(entry.id) && !savesPending.current.has(entry.id),
      );
      if (targets.length === 0) return false;
      pullingAll.current = true;
      void (async () => {
        try {
          const began = new Map(targets.map((entry) => [entry.id, saveGeneration.current.get(entry.id)]));
          const loaded = await Promise.all(
            targets.map(async (entry) => {
              try {
                const restored = await restoreEntry(entry);
                return restored ? { entry, text: restored.text, attachments: restored.attachments } : undefined;
              } catch {
                return undefined;
              }
            }),
          );
          if (!mounted.current) return;
          const ready = loaded.filter(
            (item): item is { entry: QueuedEntry; text: string; attachments: ComposerAttachment[] } => {
              if (!item) return false;
              const { entry } = item;
              const now = drawnRows.current.find((row) => row.id === entry.id);
              return Boolean(
                now &&
                !theirs(now) &&
                sameRestorablePrompt(now, entry) &&
                !leavingNow.current.has(entry.id) &&
                saveGeneration.current.get(entry.id) === began.get(entry.id),
              );
            },
          );
          if (ready.length === 0) return;
          // Pick the last visible row in the DOM as the unpop origin (folded queues hide tail rows).
          let origin: HTMLElement | undefined;
          for (let index = ready.length - 1; index >= 0; index -= 1) {
            origin = rowOf(list.current, ready[index]!.entry.id);
            if (origin) break;
          }
          noteUnpopOrigin(origin);
          setLeaving((current) => {
            const next = new Set(current);
            for (const { entry } of ready) next.add(entry.id);
            return next;
          });
          const restoreIds = (ids: readonly string[]) => {
            if (!ids.length || !mounted.current) return;
            setLeaving((current) => {
              const next = new Set(current);
              for (const id of ids) next.delete(id);
              return next;
            });
          };
          if (onPullAll) {
            try {
              const removed = await onPullAll(
                ready.map(({ entry, text, attachments }) => ({ id: entry.id, text, attachments })),
              );
              restoreIds(ready.filter((_, index) => !removed[index]).map(({ entry }) => entry.id));
            } catch {
              restoreIds(ready.map(({ entry }) => entry.id));
            }
            return;
          }
          if (onRemove && restoreAll) {
            const outcomes = await Promise.all(
              ready.map(async ({ entry, text, attachments }) => {
                try {
                  return (await onRemove(entry.id)) ? { entry, text, attachments } : undefined;
                } catch {
                  return undefined;
                }
              }),
            );
            const failed: string[] = [];
            const pulled: Array<{ text: string; attachments: ComposerAttachment[] }> = [];
            outcomes.forEach((outcome, index) => {
              if (outcome) pulled.push({ text: outcome.text, attachments: outcome.attachments });
              else failed.push(ready[index]!.entry.id);
            });
            restoreIds(failed);
            if (mounted.current && pulled.length > 0) restoreAll(pulled);
            return;
          }
          if (onCancelEdit) {
            for (const { entry, text, attachments } of [...ready].reverse()) {
              if (!mounted.current) return;
              try {
                const done = await onCancelEdit(entry.id, text, attachments);
                if (!done) restoreIds([entry.id]);
              } catch {
                restoreIds([entry.id]);
              }
            }
          }
        } catch {
          // Handled per-step above; keep pullAllToComposer from rejecting unhandled.
        } finally {
          pullingAll.current = false;
        }
      })();
      return true;
    },
  };
  if (transcriptTarget === null || (shown.length === 0 && !(note && queue.length > 0))) return null;
  // Move to the place of the row shown at `index` (acpmux counts leaving rows too); the moved row
  // keeps focus once the new order draws. Past the first or last shown row, an agent's waiting
  // message (in the transcript) may be the queue neighbour: it moves one place in the whole queue.
  const queueIndex = (entry: QueuedEntry) => queue.findIndex((q) => q.id === entry.id);
  // Where a move to shown row `index` lands in the whole queue, or undefined: past either end, or
  // across a teammate's prompt (theirs to move).
  const moveTarget = (entry: QueuedEntry, index: number): number | undefined => {
    const target = shown[index];
    const from = queueIndex(entry);
    const to = target ? queueIndex(target) : from + (index < shown.indexOf(entry) ? -1 : 1);
    // A held prompt (trustHeld.ts) is the pane's, not acpmux's: nothing moves to or past it.
    if (from < 0 || to < 0 || to >= queue.length || to === from || entry.held) return undefined;
    const passed = to < from ? queue.slice(to, from) : queue.slice(from + 1, to + 1);
    return passed.some((q) => q.author !== undefined || q.held) ? undefined : to;
  };
  const move =
    onChange &&
    ((entry: QueuedEntry, index: number) => {
      const to = moveTarget(entry, index);
      if (to === undefined) return;
      // A move into the folded part opens the queue so the row stays in sight.
      if (folded && index >= visible.length) unfold(true);
      refocus.current = entry.id;
      const seq = ++refocusSeq.current;
      clearTimeout(refocusTimer.current);
      refocusTimer.current = undefined;
      void onChange(entry.id, { op: "move", index: to })
        .finally(() => {
          if (!focusTimersMounted.current || refocusSeq.current !== seq) return;
          clearTimeout(refocusTimer.current);
          refocusTimer.current = setTimeout(() => {
            refocusTimer.current = undefined;
            if (focusTimersMounted.current && refocusSeq.current === seq && refocus.current === entry.id) {
              refocus.current = undefined;
            }
          }, 500);
        })
        .catch(() => undefined);
    });
  // The open edit ends unsaved, images kept; focus returns to its row.
  const cancel = (index: number) => {
    draft.current = undefined;
    setEditing(undefined);
    editingNow.current = undefined;
    reopenRecovered();
    focusRow(index);
  };
  const save = (entry: QueuedEntry, text: string) => {
    const open = draft.current;
    const initial = open?.id === entry.id ? (open.initial ?? editableText(entry.prompt)) : editableText(entry.prompt);
    if (entry.author !== undefined || entry.previewOnly || (open?.id === entry.id && open.original !== entry.prompt)) {
      if (open?.id === entry.id && text.trim() && text !== (open.initial ?? open.original))
        onLost?.(restoredWireText(open.original, text.trim(), skills), entry.id);
      return cancel(shown.indexOf(entry));
    }
    const images = entry.images ?? [];
    const kept = images.filter((image) => !dropped.has(image.id));
    draft.current = undefined;
    setEditing(undefined);
    editingNow.current = undefined;
    // A save supersedes this row's own waiting text; the others get the editor next.
    recovered.current.delete(entry.id);
    reopenRecovered();
    focusRow(shown.indexOf(entry));
    // The editor shows a Codex skill as `/name` (withoutSkillDollars): each returns as `/$name`, a
    // skill the prompt named keeping its name where a command shares it.
    // Its response annotations block (annotationModel.ts) is kept: the editor showed the words alone.
    const clean = text.trim();
    const next = restoredWireText(entry.prompt, clean, skills);
    // Text alone keeps every image; a removed image sends the rest.
    const removed = kept.length < images.length;
    const keepsMedia =
      kept.length > 0 ||
      queuedTiles([], undefined, entry.inlineParts).length > 0 ||
      queuedFileAttachments(entry.inlineParts).length > 0 ||
      Boolean(parseAnnotatedPrompt(entry.prompt)?.annotations.length);
    if ((!next && !keepsMedia) || (next === entry.prompt && !removed) || !onChange) return;
    const edit: QueueEdit = removed
      ? { op: "update", text: next, images: kept.map((image) => image.id) }
      : { op: "update", text: next };
    const generation = (saveGeneration.current.get(entry.id) ?? 0) + 1;
    saveGeneration.current.set(entry.id, generation);
    const latest = () => saveGeneration.current.get(entry.id) === generation;
    savesPending.current.set(entry.id, (savesPending.current.get(entry.id) ?? 0) + 1);
    // A refused edit (acpmux said no: already started) returns the text to the composer. A call that
    // failed before reaching acpmux (not connected, typed refusal) leaves the row queued, so text goes
    // back to the row's editor (the composer too would show it twice). If the row is gone at the next
    // draw, the editor hands the text back then. A timeout or closed bridge may have reached acpmux:
    // the next snapshot says, and restoring could duplicate.
    void onChange(entry.id, edit).then(
      (ok) => {
        settleSave(entry.id);
        // A superseded Save's answer is stale: the newer save's text counts.
        if (!ok && latest()) onLost?.(next, entry.id);
      },
      (error: unknown) => {
        settleSave(entry.id);
        if (mayHaveReachedAcpmux(error) || !latest()) return;
        // Another edit is open (or a sibling recovery just claimed the editor): its draft isn't ours to
        // drop, so this text waits and the row stays queued.
        if (editingNow.current !== undefined || leavingNow.current.has(entry.id)) {
          recovered.current.set(entry.id, { text: clean, original: entry.prompt, initial, generation });
          return;
        }
        editingNow.current = entry.id;
        draft.current = { id: entry.id, original: entry.prompt, initial, text: clean };
        setEditing(entry.id);
      },
    );
  };
  const rowKeyDown = (event: React.KeyboardEvent<HTMLElement>, entry: QueuedEntry, index: number) => {
    // Rows we cannot change still respond to navigation.
    const mine = canActOnRow(entry);
    const done = () => {
      event.preventDefault();
      event.stopPropagation();
    };
    if (event.key === "Enter" && event.metaKey && !isEditableTarget(event.target as Element | null)) {
      // ⌘↩ anywhere on a non-editable row (row or its child buttons) runs Stop & send for this row
      // when the harness cannot steer mid-turn; stopping propagation keeps the window listener from
      // firing on row 1 instead.
      done();
      if (
        willStopTurn &&
        !event.shiftKey &&
        !event.altKey &&
        !event.ctrlKey &&
        !event.repeat &&
        mine &&
        canSendNow(entry) &&
        !hasOpenAsk(list.current)
      )
        sendNow?.(entry);
      return;
    }
    if (event.target !== event.currentTarget) return;
    const plain = !event.shiftKey && !event.altKey && !event.metaKey && !event.ctrlKey;
    if ((event.key === "ContextMenu" || (event.key === "F10" && event.shiftKey)) && mine) {
      // A row reached by arrows opens its menu from the keyboard like its text button: ContextMenu.tsx
      // opens on a contextmenu inside its host, at the text's corner.
      done();
      const text = event.currentTarget.querySelector<HTMLElement>(
        ".acpmux-queued-text, .cv-user__bubble, .cv-annotation-chip, .cv-user",
      );
      // The row's own window (a test's DOM has no global one).
      const view = text?.ownerDocument.defaultView;
      if (!text || !view) return;
      const rect = text.getBoundingClientRect();
      text.dispatchEvent(
        new view.MouseEvent("contextmenu", {
          bubbles: true,
          cancelable: true,
          clientX: rect.left,
          clientY: rect.bottom,
        }),
      );
    } else if (event.key === "Enter" && plain && onChange && mine && !entry.previewOnly) {
      done();
      beginEdit(entry);
    } else if ((event.key === "ArrowUp" || event.key === "ArrowDown") && event.altKey && move && mine) {
      done();
      move(entry, index + (event.key === "ArrowUp" ? -1 : 1));
    } else if ((event.key === "ArrowUp" || event.key === "ArrowDown") && plain) {
      done();
      focusRow(index + (event.key === "ArrowUp" ? -1 : 1));
    } else if ((event.key === "Delete" || event.key === "Backspace") && plain && remove && mine) {
      done();
      remove(entry);
      focusAfter(index);
    } else if (event.key === "Escape" && plain) {
      done();
      onLeave?.();
    }
  };
  // The fold's keys: ↑ to the last shown row, ↓ and Esc to the prompt; Return and Space are the
  // button's.
  const foldKeyDown = (event: React.KeyboardEvent<HTMLElement>) => {
    if (event.shiftKey || event.altKey || event.metaKey || event.ctrlKey) return;
    if (event.key !== "ArrowUp" && event.key !== "ArrowDown" && event.key !== "Escape") return;
    event.preventDefault();
    event.stopPropagation();
    if (event.key === "ArrowUp") focusRow(visible.length - 1);
    else onLeave?.();
  };
  // The row's menu names each action's key on the row.
  const item = (id: string, label: string, key: string, onSelect: () => void): ContextMenuItem => ({
    id,
    ariaLabel: label,
    label: (
      <>
        {label}
        <span className="ui-menu-shortcut">
          <KeyHint keys={key} />
        </span>
      </>
    ),
    onSelect,
  });
  // The menu keeps its items while open: the pick asks the row as it is then, so a prompt edited
  // meanwhile goes with its new text, or stays if it gained images.
  const sideChatItem = (entry: QueuedEntry): ContextMenuItem[] =>
    sideChat?.(entry)
      ? [
          {
            id: "side-chat",
            ariaLabel: t("composer.queueSideChat"),
            label: t("composer.queueSideChat"),
            onSelect: () => {
              const now = drawnRows.current.find((row) => row.id === entry.id);
              if (now && !theirs(now)) sideChat?.(now)?.();
            },
          },
        ]
      : [];
  const sendNowLabel = t(!running ? "steer.sendNow" : canSteer ? "composer.queueSteer" : "composer.queueStopAndSend");
  const sendNowTitle = willStopTurn
    ? t(hasRunningSubagents ? "composer.queueStopAndSendSubagentsTooltip" : "composer.queueStopAndSendTooltip")
    : undefined;
  const menu = (entry: QueuedEntry, index: number): ContextMenuItem[] =>
    !canActOnRow(entry)
      ? []
      : whileOwnersHold([
          ...(canSendNow(entry)
            ? [
                willStopTurn
                  ? item("steer", sendNowLabel, "⌘↩", () => sendNow?.(entry))
                  : {
                      id: "steer",
                      ariaLabel: sendNowLabel,
                      label: sendNowLabel,
                      onSelect: () => sendNow?.(entry),
                    },
              ]
            : []),
          ...(onChange && !entry.previewOnly
            ? [
                item("edit", t("composer.queueEditMessage"), "↩", () => {
                  const row = drawnRows.current.find((row) => row.id === entry.id);
                  if (row && canActOnRow(row)) beginEdit(row);
                }),
              ]
            : []),
          ...sideChatItem(entry),
          {
            id: "queueing",
            ariaLabel: t(queueing ? "composer.queueingOff" : "composer.queueingOn"),
            label: t(queueing ? "composer.queueingOff" : "composer.queueingOn"),
            onSelect: () => setQueueing(!queueing),
          },
          ...(move
            ? [
                {
                  ...item("up", t("composer.queueMoveUp"), "⌥↑", () => move(entry, index - 1)),
                  disabled: moveTarget(entry, index - 1) === undefined,
                  separatorBefore: true,
                },
                {
                  ...item("down", t("composer.queueMoveDown"), "⌥↓", () => move(entry, index + 1)),
                  disabled: moveTarget(entry, index + 1) === undefined,
                },
              ]
            : []),
          ...(remove
            ? [
                {
                  ...item("delete", t("composer.queueDelete"), "⌫", () => remove(entry)),
                  destructive: true,
                  separatorBefore: true,
                },
              ]
            : []),
        ]);
  // Row actions: Steer (or Stop & send when the harness cannot steer mid-turn), the pencil (take
  // back into the composer), and the trash, each icon named by tooltip. Plain glyphs, soft pill on
  // hover. The rest (Edit in place, side chat, Turn off queueing, moves) is in the right-click menu.
  const actions = (entry: QueuedEntry) => {
    if (theirs(entry)) return null;
    const busy = sendingNow.has(entry.id);
    const label = busy ? t("steerQueue.state.sending") : sendNowLabel;
    return (
      <span className="acpmux-queued-actions" ref={revealControls}>
        {canSendNow(entry) && (
          // Stop & send says what it stops (ui/Tooltip); Steer and Send now need no tooltip. Disabled, not
          // dropped, so the button stays mounted as a turn starts or ends under the pointer.
          // tooltip-allow: it says what Stop & send stops (the running turn, its subagents), which its words do not
          <Tooltip
            className="ui-card"
            label={sendNowLabel}
            detail={sendNowTitle}
            side="top"
            disabled={sendNowTitle === undefined}
          >
            <button
              type="button"
              className="acpmux-queued-action acpmux-queued-steer"
              data-action="steer"
              data-interrupt={willStopTurn || undefined}
              data-pending-state={busy ? "sending" : "queued"}
              disabled={busy}
              aria-busy={busy || undefined}
              aria-label={label}
              aria-keyshortcuts={!busy && willStopTurn ? "Meta+Enter" : undefined}
              onClick={() => sendNow?.(entry)}
            >
              {!willStopTurn && <Icon name="composer.steer" size={14} />}
              <span>{label}</span>
            </button>
          </Tooltip>
        )}
        {cancelEdit && (
          <button
            type="button"
            className="acpmux-queued-action"
            data-action="cancel-edit"
            disabled={busy || entry.previewOnly}
            aria-label={t("message.edit")}
            title={t("message.edit")}
            onClick={() => void cancelEdit(entry)}
          >
            <Icon name="action.edit" size={14} />
          </button>
        )}
        {remove && (
          <button
            type="button"
            className="acpmux-queued-action"
            data-action="delete"
            disabled={busy}
            aria-label={t("composer.queueDelete")}
            title={t("composer.queueDelete")}
            onClick={() => remove(entry)}
          >
            <Icon name="action.delete" size={14} />
          </button>
        )}
      </span>
    );
  };
  // Pending footer under a transcript-rendered UserBubble: shares PendingActionsRow with
  // PendingSteer so bubble-edge alignment, hover reveal, busy/sending state and sentNowState
  // follow one UI path.
  const transcriptFooter = (entry: QueuedEntry, copyText: string) => {
    const mine = !theirs(entry);
    const hasHover = Boolean(copyText || (mine && (cancelEdit || remove)));
    const offersSend = mine && canSendNow(entry);
    if (!hasHover && !offersSend) return null;
    const busy = sendingNow.has(entry.id);
    const label = busy ? t("steerQueue.state.sending") : sendNowLabel;
    return (
      <PendingActionsRow
        copyText={copyText || undefined}
        hoverActions={
          mine ? (
            <>
              {cancelEdit && (
                <button
                  type="button"
                  className="cv-user__take-back cv-iconbtn cv-iconbtn--compact"
                  data-action="cancel-edit"
                  disabled={busy || entry.previewOnly}
                  aria-label={t("message.edit")}
                  title={t("message.edit")}
                  onClick={() => void cancelEdit(entry)}
                >
                  <Icon name="action.edit" size={ROW_ICON} />
                </button>
              )}
              {remove && (
                <button
                  type="button"
                  className="cv-user__take-back cv-iconbtn cv-iconbtn--compact"
                  data-action="delete"
                  disabled={busy}
                  aria-label={t("composer.queueDelete")}
                  title={t("composer.queueDelete")}
                  onClick={() => remove(entry)}
                >
                  <Icon name="action.delete" size={ROW_ICON} />
                </button>
              )}
            </>
          ) : undefined
        }
        action={
          offersSend ? (
            // tooltip-allow: it says what Stop & send stops (the running turn, its subagents), which its words do not
            <Tooltip
              className="ui-card"
              label={sendNowLabel}
              detail={sendNowTitle}
              side="top"
              disabled={sendNowTitle === undefined}
            >
              <button
                type="button"
                className="cv-user__send-now cv-user__stop-send"
                data-action="steer"
                data-interrupt={willStopTurn || undefined}
                data-pending-state={busy ? "sending" : "queued"}
                disabled={busy}
                aria-busy={busy || undefined}
                aria-label={label}
                aria-keyshortcuts={!busy && willStopTurn ? "Meta+Enter" : undefined}
                onClick={() => sendNow?.(entry)}
              >
                <span>{label}</span>
              </button>
            </Tooltip>
          ) : undefined
        }
      />
    );
  };
  // A row's text (or edit) and actions. A prompt sent now but not yet taken is an ordinary queued
  // row, first in line: no "Steering" state (Leo, 2026-11-27: "this just shouldnt exist tho ... it
  // should just be steered if steered").
  const cells = (entry: QueuedEntry, index: number) => {
    const annotated = entry.retry ? undefined : parseAnnotatedPrompt(entry.prompt);
    const prompt = withoutAttachedFileNotes(annotated?.request ?? entry.prompt);
    const held = heldReason(entry);
    // In the transcript, a queued prompt draws as a normal right-aligned UserBubble (exact same
    // bubble, inline/strip attachments, videos, files and annotations as sent messages), never as a
    // left-aligned "Queued" card.
    if (inTranscript && editing !== entry.id && !entry.retry) {
      const copyText = withoutSkillDollars(prompt, skills).trim();
      return (
        <>
          <span className="acpmux-hidden-label">
            {t(
              held === "wait" ? "composer.heldForWake" : held === "trust" ? "composer.heldForTrust" : "composer.queued",
            )}
          </span>
          <QueuedTranscriptBubble promptId={entry.id} entering={!seenTranscript.current.ids.has(entry.id)}>
            {entry.author && <AuthorChip author={entry.author} />}
            <UserBubble
              row={queuedUserRow(entry)}
              text={entry.prompt}
              pending={() => transcriptFooter(entry, copyText)}
            />
          </QueuedTranscriptBubble>
        </>
      );
    }
    const words = (
      <>
        {entry.author && <AuthorChip author={entry.author} inline />}
        {entry.retry ? (
          <>
            <span className="acpmux-queued-kind" data-kind="retry">
              {t("composer.queuedSubagentRetry")}
            </span>
            {entry.retry.name ?? entry.retry.agentId}
            {(inTranscript || open.has(entry.id)) && entry.retry.error && (
              <span className="acpmux-queued-detail">{entry.retry.error}</span>
            )}
          </>
        ) : (
          <QueuedPromptWords prompt={prompt} skills={skills} />
        )}
      </>
    );
    return (
      <>
        {!entry.next && (
          <span className="acpmux-hidden-label">
            {t(
              held === "wait" ? "composer.heldForWake" : held === "trust" ? "composer.heldForTrust" : "composer.queued",
            )}
          </span>
        )}
        {editing === entry.id ? (
          <QueuedEdit
            entry={entry}
            label={t("composer.queueEdit")}
            initial={draft.current?.id === entry.id ? draft.current.text : withoutSkillDollars(prompt, skills)}
            onInput={(text) => {
              if (draft.current?.id === entry.id) draft.current.text = text;
            }}
            onDone={(text) => (text === undefined ? cancel(index) : save(entry, text))}
          />
        ) : inTranscript ? (
          (prompt.trim() || entry.author || entry.retry) && <div className="acpmux-queued-text">{words}</div>
        ) : (
          <button
            type="button"
            className="acpmux-queued-text"
            data-open={open.has(entry.id) ? "" : undefined}
            aria-expanded={open.has(entry.id)}
            onPointerEnter={(event) => titleWhenTruncated(event, shownText(entry, t, skills))}
            onPointerDown={(event) => (pressedBy.current = event.pointerType)}
            onClick={(event) => {
              const by = pressedBy.current;
              pressedBy.current = undefined;
              toggle(entry.id, event.detail > 0 && (by === "mouse" || by === "pen"));
            }}
          >
            <span className="acpmux-queued-clamp ui-reveal-text">{words}</span>
          </button>
        )}
        {editing !== entry.id && actions(entry)}
        {editing !== entry.id && annotated && annotated.annotations.length > 0 && (
          <div className="acpmux-queued-annotations">
            <AnnotationChip annotations={annotated.annotations} readOnly />
          </div>
        )}
        <QueuedImages
          videos={promptVideos(entry)}
          images={entry.images ?? []}
          inlineParts={entry.inlineParts}
          dropped={editing === entry.id ? dropped : undefined}
          t={t}
          read={readImage}
          onRemove={editing === entry.id ? (id) => setDropped((current) => new Set(current).add(id)) : undefined}
          onLeave={
            editing === entry.id
              ? () =>
                  save(entry, draft.current?.id === entry.id ? draft.current.text : withoutSkillDollars(prompt, skills))
              : undefined
          }
          onCancel={editing === entry.id ? () => cancel(index) : undefined}
        />
      </>
    );
  };
  const content = (
    <>
      <ol
        ref={attachList}
        className={inTranscript ? "acpmux-transcript-queue" : "ui-glass ui-glass-floats acpmux-composer-queue"}
        data-unfolded={foldable && !folded ? "" : undefined}
        // Prompts the fold hides, still queued: the transcript keeps no room for them as for a leaving
        // card (VirtualTranscript `noteQueue`).
        data-folded-ids={
          folded
            ? shown
                .slice(visible.length)
                .map((entry) => entry.id)
                .join(" ")
            : undefined
        }
        // A row focused from the keyboard (keys, move, ↑ from the prompt) scrolls in whole.
        onFocus={(event) => {
          const row = (event.target as HTMLElement).closest("li");
          if (!inTranscript && row && list.current && !pressing.current) reveal(list.current, row);
        }}
        onPointerLeave={(event) => {
          if (held.current) release(event.currentTarget);
        }}
        onPointerDown={(event) => {
          if (inTranscript) return;
          pressing.current = true;
          // Released anywhere, over the list or not; a press ending outside the page (native menu, window
          // losing focus, a missed release: watchPress) or before a key ends there too.
          const page = event.currentTarget.ownerDocument;
          stopPress.current?.();
          const done = () => {
            pressing.current = false;
            stopPress.current?.();
            stopPress.current = undefined;
          };
          page.addEventListener("keydown", done, true);
          const stopWatch = watchPress(page, { pointerId: event.pointerId, end: done });
          // One stop for both ends, so unmount or the next press removes the key listener too.
          stopPress.current = () => {
            page.removeEventListener("keydown", done, true);
            stopWatch();
          };
        }}
        aria-label={`${t("composer.queue")} (${shown.length})`}
      >
        {holdsUntil && !note && (
          <li className="acpmux-queue-paused acpmux-queue-held" data-held-for="rate-limit">
            <span>{t("composer.queueHeldUntil", { time: heldClock(heldUntil, lang) })}</span>
          </li>
        )}
        {note && (
          <li className="acpmux-queue-paused">
            <span
              // tooltip-allow: a long error is cut to the row; its whole text is the tooltip
              title={pauseReason}
            >
              {pauseReason ? t("composer.queuePausedWhy", { error: pauseReason }) : t("composer.queuePaused")}
            </span>
            {onChange && (
              <button
                type="button"
                className="acpmux-queue-resume"
                // acpmux's first prompt: a held one (trustHeld.ts) isn't acpmux's to resume.
                onClick={() => resumePausedQueue(queue, onChange)}
              >
                {t("composer.queueResume")}
              </button>
            )}
          </li>
        )}
        {/* One flat keyed list: a row keeps its element (and focus) when a row before it leaves. */}
        {visible.flatMap((entry, index) => [
          // Prompts held by folder trust follow one note saying so (trustHeld.ts); those held by a waking
          // Cloud machine, one saying it wakes (cloudWake.ts).
          heldReason(entry) && heldReason(entry) !== heldReason(visible[index - 1] ?? {}) && (
            <li
              key={heldReason(entry) === "wait" ? "held-for-wake" : "held-for-trust"}
              className="acpmux-queue-paused acpmux-queue-held"
              data-held-for={heldReason(entry) === "wait" ? "wake" : "trust"}
              aria-hidden="true"
            >
              {heldReason(entry) === "wait" ? (
                wakeNoteShown && <span data-enter="fade">{t("composer.heldForWake")}</span>
              ) : (
                <span>{t("composer.heldForTrust")}</span>
              )}
            </li>
          ),
          // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- A row takes focus from ↑ on the prompt and has its keys (edit, move, send now, remove); its buttons do the same by pointer.
          <li
            className="acpmux-queued"
            data-reveal-host=""
            data-editing={editing === entry.id ? "" : undefined}
            data-annotation-only={
              !inTranscript &&
              editing !== entry.id &&
              !entry.author &&
              !entry.retry &&
              !withoutAttachedFileNotes(withoutAnnotationsBlock(entry.prompt)).trim() &&
              Boolean(parseAnnotatedPrompt(entry.prompt)?.annotations.length)
                ? ""
                : undefined
            }
            data-media-only={
              !inTranscript &&
              editing !== entry.id &&
              !entry.author &&
              !entry.retry &&
              !withoutAttachedFileNotes(withoutAnnotationsBlock(entry.prompt)).trim() &&
              !parseAnnotatedPrompt(entry.prompt)?.annotations.length &&
              hasAttachments(entry)
                ? ""
                : undefined
            }
            key={entry.id}
            data-prompt-id={entry.id}
            aria-keyshortcuts={
              !canActOnRow(entry)
                ? undefined
                : [
                    willStopTurn && canSendNow(entry) && "Meta+Enter",
                    !entry.previewOnly && "Enter",
                    "Alt+ArrowUp Alt+ArrowDown Delete",
                  ]
                    .filter(Boolean)
                    .join(" ")
            }
            {...rovingTabStopProps(false, (event) => rowKeyDown(event, entry, index))}
          >
            {editing === entry.id ? (
              cells(entry, index)
            ) : (
              <ContextMenu className="acpmux-queued-menu" items={menu(entry, index)}>
                {cells(entry, index)}
              </ContextMenu>
            )}
          </li>,
        ])}
      </ol>
      {/* The fold sits under the list, outside its scrolling, so no row ever runs under it. */}
      {foldable && (
        <div className="ui-glass ui-glass-floats acpmux-queue-foldbar">
          <button
            ref={foldButton}
            type="button"
            className="acpmux-queue-fold"
            aria-expanded={!folded}
            {...rovingTabStopProps(true, foldKeyDown)}
            onClick={() => unfold(folded)}
          >
            {folded ? t("composer.queueMore", { n: shown.length - visible.length }) : t("composer.queueLess")}
          </button>
        </div>
      )}
    </>
  );
  return transcriptTarget
    ? createPortal(
        <TurnActionsContext.Provider value={queuedTurnActions}>
          <SkillWordsContext.Provider value={skills}>{content}</SkillWordsContext.Provider>
        </TurnActionsContext.Provider>,
        transcriptTarget,
      )
    : content;
});

/// A queued prompt's text edited in its row: Return saves (keeps place), Shift-Return adds a line,
/// Esc cancels. A textarea, so lines stay lines.
function QueuedEdit({
  entry,
  label,
  initial,
  onInput,
  onDone,
}: {
  entry: QueuedEntry;
  label: string;
  /// Text the editor opens with after a failed save; the row's own otherwise.
  initial?: string;
  onInput(text: string): void;
  /// The new text, or undefined when cancelled.
  onDone(text: string | undefined): void;
}) {
  const input = useRef<HTMLTextAreaElement>(null);
  const finished = useRef(false);
  const finish = (text: string | undefined) => {
    if (finished.current) return;
    finished.current = true;
    onDone(text);
  };
  // Sized to its lines by CSS (`field-sizing: content`, composerStates.css): no per-key height write
  // or forced-layout scrollHeight read.
  useEffect(() => {
    focusRoute(input.current, "system", "a queued row's editor");
    input.current?.select();
  }, []);
  return (
    <textarea
      ref={input}
      className="acpmux-queued-edit"
      aria-label={label}
      rows={1}
      defaultValue={initial ?? entry.prompt}
      onInput={(event) => onInput(event.currentTarget.value)}
      // ui-allow: the edit field's own editing keys (Return saves, Shift-Return adds a line, Esc cancels).
      onKeyDown={(event) => {
        // Every key belongs to the input method while composing (WebKit sends Return as 229).
        if (event.nativeEvent.isComposing || event.keyCode === 229) return;
        if ((event.key === "Enter" && !event.shiftKey) || event.key === "Escape") {
          event.preventDefault();
          event.stopPropagation();
          finish(event.key === "Enter" ? event.currentTarget.value : undefined);
        }
      }}
      // A click elsewhere saves; leaving the window keeps the edit open, as does Tab to the image
      // remove controls (QueuedImages.tsx), which save when focus leaves them.
      onBlur={(event) => {
        const to = event.relatedTarget;
        const images = event.currentTarget.parentElement?.querySelector(".acpmux-queued-images");
        if (to instanceof Node && images?.contains(to)) return;
        if (to || document.hasFocus()) finish(event.currentTarget.value);
      }}
    />
  );
}

/// The reset's clock time in the person's own time zone and language ("3:40 PM"): the note says
/// when the held messages go in, not a countdown that drifts.
const heldClock = (at: number, lang: string) =>
  intl.DateTimeFormat(lang, { hour: "numeric", minute: "2-digit" }).format(new Date(at));
