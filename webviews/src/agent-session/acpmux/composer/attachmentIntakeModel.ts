import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import {
  filesFrom,
  filesOnce,
  isImageFile,
  pastedImageFiles,
  installFileDropLifecycle,
  sourceOfFile,
  withSource,
  type AttachmentError,
  type AttachmentSource,
  type ComposerAttachment,
  type DroppedKind,
  type KnownPaths,
  type SourceKind,
} from "../attachments";
import type { UploadCancelled, UploadProgressReport, UploadResult } from "../cloudUploads";
import { type StringKey, type Translate, useT } from "../i18n";
import { decoded, keptThumb, keepThumb } from "./imagePool";
import { imageSize, MAX_DECODE_PIXELS, thumbRatio } from "./imageWork";
import { intakeFiles, type IntakeError } from "./intakeFiles";
import { pastesPlaced } from "./composerCopy";
import { plainPasteWords } from "./plainPaste";
import { attachSources } from "./attachmentSources";
import { ChipRetries } from "./uploadRetry";
import { DragMemo, type DropOverlayState, HIDDEN_DROP, landDropOverlay, stepDropOverlay } from "./dropOverlayState";
import { type DropFocusField, focusFieldForDrop } from "./dropFocus";
import { isVideoName, useVideoInfo } from "./videoAttachments";
import { draftShapeOf, localDraftShape, type LocalDraftShape } from "./draftMediaShape";
import { videoShapeOf } from "./videoShape";
import { sendBehind, type BehindSendResult } from "./sendBehind";
import { experimentSwitchOn } from "../../../experiments/switches";

export const ATTACHMENT_LABELS = {
  attachments: "composer.attachments",
  removeAttachment: "composer.removeAttachment",
  openAttachment: "composer.openAttachment",
  sentAsFileForCodex: "composer.sentAsFileForCodex",
  tooLarge: "composer.tooLarge",
  unsupported: "composer.unsupported",
  imagesUnsupported: "composer.imagesUnsupported",
  pastedText: "composer.pastedText",
  pastedLines: "transcript.pastedLines",
  editPasted: "composer.pastedText.edit",
  keepPasted: "composer.pastedText.keepFile",
  cancelAttachment: "composer.cancelAttachment",
  stillUploading: "composer.stillUploading",
  stillUploadingOriginal: "composer.stillUploadingOriginal",
  reorderHint: "composer.reorderAttachmentsHint",
  moved: "composer.attachmentMoved",
} as const satisfies Record<string, StringKey>;

function attachmentErrorText(error: AttachmentError, t: Translate): string {
  return t(ATTACHMENT_LABELS[error.reason], { name: error.name });
}

function intakeErrorText(error: IntakeError, t: Translate): string {
  return "text" in error ? error.text : attachmentErrorText(error, t);
}

export type AttachmentIntakeOptions = {
  /// `kind`: how they came (a paste takes the selection's place; a drop or pick replaces nothing).
  place?(chips: readonly PendingAttachment[], kind?: DroppedKind): void;
  /// The agent takes images (`promptCapabilities.image`); false refuses one with a note.
  allowImages: boolean;
  /// Whether a paste on `target` is this composer's (undefined: not). `uploads` false keeps files
  /// for the next prompt, uploading nothing (a chat's shell mode).
  pasteTarget(target: Node): { uploads: boolean } | undefined;
  /// The chat's host saves what the composer can't attach (cloudUploads.ts); its chip sends the path.
  upload?(files: File[], cancelled?: UploadCancelled, progress?: UploadProgressReport): Promise<UploadResult>;
  /// Chat on this Mac: where a drop or paste's files are (composer/intakeFiles.ts droppedPaths), so a
  /// folder or unblockable file goes as a link; tried before `upload`.
  localPaths?(kind: DroppedKind, files: File[], gestureAt?: number): Promise<KnownPaths | undefined>;
  /// The chat column a file drag lifts the drop overlay over (composer/dropOverlayState.ts): over it
  /// a drop attaches; elsewhere the overlay only arms. Unset: the whole page.
  dropZone?(): Element | null;
  /// The box a drop lands in (the composer's card), ringed by the drop overlay. While not shown
  /// (dropOverlayState.ts `shownForDrop`: parked chat view, hidden page) it draws no ring and takes
  /// no drop. Unset: always shown.
  dropTarget?(): Element | null;
  /// The message box a drop this composer takes puts the keyboard in, the caret at the end of its
  /// text (composer/dropFocus.ts). Unset: a drop moves no focus.
  dropField?(): DropFocusField | null;
  /// True while the field takes nothing (classic New Tab during a Cloud start, NewTabScreen
  /// `cloudStarting`): paste or drop stages no attachment.
  locked?(): boolean;
  /// Why no attachment is taken now, shown to the person (a chat's Cloud start: the host carries
  /// the text, not chips, App.tsx `cloudStarting`). Typing stays open; file paste, drop or pick
  /// stages nothing and the note says this.
  refusal?(): string | undefined;
  /// The chat the composer shows. A file belongs to the chat it was pasted or dropped in: a read
  /// ending after the composer moved hands its chips to `elsewhere`, not this strip.
  scope?: string;
  /// Keeps chips whose read ended after the composer left `scope` (keptAttachments.ts).
  elsewhere?(scope: string, attachments: ComposerAttachment[]): void;
  /// Chat on this Mac whose videos the host may read (composer/videoAttachments.ts); `localPaths`
  /// implies it too. Quick Chat has no `localPaths` but is local.
  localChat?: boolean;
  /// When the composer moves chats: whether files still being read move too (a harness switch's
  /// new session carries the prompt). A chat with no id yet always carries.
  carries?(): boolean;
  /// Overrides the fresh-chat default for a recovery that deliberately carries text only.
  suppressCarry?(from?: string, to?: string): boolean;
};

/** Append a batch, replacing the same attachment id and collapsing repeated local path links
 * (same element highlighted, same folder dropped twice). */
export function appendAttachments(
  current: readonly ComposerAttachment[],
  added: readonly ComposerAttachment[],
): ComposerAttachment[] {
  const result = [...current];
  const ids = new Map<string, number>();
  const links = new Map<string, number>();
  result.forEach((attachment, index) => {
    ids.set(attachment.id, index);
    if (attachment.kind === "link" && attachment.path) links.set(attachment.path, index);
  });
  for (const attachment of added) {
    const previous =
      ids.get(attachment.id) ??
      (attachment.kind === "link" && attachment.path ? links.get(attachment.path) : undefined);
    if (previous !== undefined) {
      result[previous] = attachment;
      ids.set(attachment.id, previous);
      if (attachment.kind === "link" && attachment.path) links.set(attachment.path, previous);
      continue;
    }
    ids.set(attachment.id, result.length);
    if (attachment.kind === "link" && attachment.path) links.set(attachment.path, result.length);
    result.push(attachment);
  }
  return result;
}

/// Chip shown the moment a file is pasted, dropped or chosen, while it is read, scaled or saved
/// (intakeFiles.ts: a big screenshot takes hundreds of ms); the final chip or refusal note replaces
/// it. Leo 2026-10-21: "ME PASTING IT DOESN'T JUST PASTE RIGHT INTO THE COMPOSER IMMEDIATELY".
/// It spins and its × cancels it; a failed one stays, saying why (`failed`) (Leo, 2026-10-24:
/// "why don't you put a spinner on the attachment rather than this placeholder that doesn't do
/// anything... I can't even cancel these").
/// The `experiments.*` switch showing a file or image icon on a chip while its path resolves.
export const ATTACHMENT_TYPE_ICONS = "attachmentTypeIcons";

export type PendingAttachment = {
  [localDraftShape]?: LocalDraftShape;
  id: string;
  name: string;
  image: boolean;
  /// The host is looking up this local gesture in its path records; no bytes transfer. Set only
  /// with `experiments.attachmentTypeIcons` on (Settings > Advanced > Experiments, default off): the
  /// chip shows a file or image icon instead of the loading mark.
  resolvingPath?: boolean;
  /// The browser already knows the byte count before the host returns the path.
  fileSize?: number;
  /// A movie (videoAttachments.ts isVideoName): its tile is the poster's square, loading or
  /// failed, never a long strip with its name.
  video?: boolean;
  scope?: string;
  failed?: string;
  /// Streaming to the session's machine. A send waits for it and the composer stays free: a prompt
  /// never goes without its file (Leo, 2026-11-01: "i had to retry to get it to load???").
  uploading?: boolean;
  /// Fraction (0 to 1) that reached the session's machine while streaming; its tile shows it.
  progress?: number;
  /// Made by the host for its chat (attachLater, a file on that chat's machine): stays with that
  /// chat, never carried with the prompt. A send waits until it is made or its × removes it.
  bound?: boolean;
  /// Upload (or host making) failed, in the host's words, and is retried on its own
  /// (uploadRetry.ts): it keeps loading and a send waits for it until made or its × removes it. Its
  /// tile says "Still trying to upload…" once that lasts (lasting.ts), never Retry. A composer-refused
  /// file (`failed`) would fail again, so it shows only × (Leo, 2026-11-07: "idk why we even show the
  /// retry symbol then (do we even retry?").
  retrying?: string;
  /// An image's `data:` URL of its own bytes, shown once the browser has read it, before its preview
  /// is scaled and encoded (Leo, 2026-11-07: "can't we make this all
  /// "appear" a lot faster").
  preview?: string;
  /// An image's pixel size from its header, read at once: the loading tile takes its thumbnail's
  /// shape so the arriving picture moves nothing (Leo, 2026-11-07: "they go up top
  /// above and then they land to where they should be").
  size?: { width: number; height: number };
  /// A video's tile shape (width over height) from its header (composer/videoShape.ts): the box its
  /// chip, poster and sent tile keep. Unset once read: the square.
  videoShape?: number;
  /// Header of an image or video still being read: the tile is held zero wide and unseen, so it
  /// first shows at thumbnail size. Only within the drop's own frame (SHAPE_WAIT_MS); a header that
  /// hasn't answered by then shows at the stand-in and reshapes when it does.
  sizing?: boolean;
};

/// Style giving a tile its thumbnail shape (`size`; imageWork.ts thumbRatio): composerAttachments.css
/// `[data-sized]` holds the height and width bounds, the ratio picks the width within them. The ratio
/// is a variable too, so a thumbnail in the text (markdownField.css) can pick its height from its
/// width bound: a wide one is shorter, never cropped.
export function imageShape(
  size: { width: number; height: number } | undefined,
): { aspectRatio: string; "--acpmux-thumb-ratio": string } | undefined {
  if (!size?.width || !size.height) return undefined;
  const ratio = String(thumbRatio(size.width, size.height));
  return { aspectRatio: ratio, "--acpmux-thumb-ratio": ratio };
}

/// How long a dropped or pasted image's or video's tile may be held unseen for its header, so it
/// first shows at its final shape: inside the gesture's own frame, so the chip is there in the next
/// paint whatever the file (Leo, 2026-11-18: "dragging and dropping attachments of any size should
/// never take time to load"). A file's header on disk answers in a few milliseconds.
// motion-allow: a header read deadline, not a motion
const SHAPE_WAIT_MS = 12;

/// Reads `file`'s pixel size from its header and passes it to `done` (undefined: none). The tile
/// shows after SHAPE_WAIT_MS and reshapes then.
function sizeFromHeader(file: File, done: (size: { width: number; height: number } | undefined) => void) {
  void imageSize(file)
    .catch(() => undefined)
    .then((size) => done(size?.width && size.height ? { width: size.width, height: size.height } : undefined));
}

/// Above this many bytes a loading tile shows no picture of the file, only its made preview: the
/// `data:` URL is parsed on the main thread, and three 8 MB screenshots stalled typing
/// (agent-pane-paste-large-screenshots). Display only: the file attaches at any size.
const INSTANT_PREVIEW_MAX_BYTES = 4 * 1024 * 1024;

/// Whether `file` may show its own picture while loading (instantPreview): an image within
/// INSTANT_PREVIEW_MAX_BYTES.
function mayShowAtOnce(file: File | MadeFile): file is File {
  return !isMadeFile(file) && isImageFile(file) && file.size <= INSTANT_PREVIEW_MAX_BYTES;
}

/// `file`'s own picture as a `data:` URL (CSP allows `img-src data:`, not `blob:`), encoded off the
/// main thread (FileReader). Undefined for a non-image, over INSTANT_PREVIEW_MAX_BYTES, no header
/// size, pixels past imageWork.ts MAX_DECODE_PIXELS (a small file can decode to gigabytes), or
/// unreadable here (a test's DOM): the tile shows its kind's glyph until the preview is made.
export async function instantPreview(file: File | MadeFile): Promise<string | undefined> {
  if (!mayShowAtOnce(file) || typeof FileReader === "undefined") return undefined;
  const size = await imageSize(file).catch(() => undefined);
  if (!size?.width || !size.height || size.width * size.height > MAX_DECODE_PIXELS) return undefined;
  return new Promise((resolve) => {
    const reader = new FileReader();
    reader.onload = () => {
      const url = String(reader.result);
      if (!url.startsWith("data:image/")) return resolve(undefined);
      // Decoded before the tile shows, so its first frame has the picture.
      void decoded(url).then(() => resolve(url));
    };
    reader.onerror = () => resolve(undefined);
    reader.readAsDataURL(file);
  });
}

/// Whether chip `chip` (an image whose original may still upload) was removed from its chat's
/// strip, by × or a send, so its original goes nowhere. Not when it went to another chat
/// (`stagedHere` false), the strip hasn't drawn it (`everDrawn` false), or `showing` is another
/// chat: then it is only out of view.
export function chipRemoved(state: {
  chip: string;
  stagedHere: boolean;
  everDrawn: boolean;
  pastedIn: string | undefined;
  showing: string | undefined;
  strip: readonly ComposerAttachment[];
}): boolean {
  if (!state.stagedHere || !state.everDrawn || state.pastedIn !== state.showing) return false;
  return !state.strip.some((attachment) => attachment.id === state.chip);
}

/// Reads `given` into chips (useAttachmentIntake's `attach`); `again`: retry a failed chip.
/// The chat a gesture was made in, with its options then, for a gesture read after its own task
/// (the person may have switched chats). `gestureAt`: `Date.now()` when the page took it.
type GestureChat = { scope: string | undefined; options: AttachmentIntakeOptions; gestureAt?: number };

type Intake = (
  given: (File | MadeFile)[],
  uploads?: boolean,
  kind?: SourceKind,
  again?: string,
  needsOriginal?: boolean,
  /// The gesture's chat, when read later than its own task (filesOnce).
  made?: GestureChat,
) => Promise<void>;

/// How many cancelled loading chips keep their file for an undo (`revive`).
const PARKED_MAX = 16;

/// `file`: a promise while its bytes are being made (MadeFile). `make`: a host-made chip
/// (attachLater), with the note its failure shows.
type PendingSource =
  | FileSource
  | { make: () => Promise<ComposerAttachment | undefined>; name: string; failure: string; stop?: () => void };

/// A file chip's source. `name` and `type` cover a file still being made (a promise), so an undo
/// can re-read it as its MadeFile (`revive`).
type FileSource = { file: File | Promise<File>; uploads: boolean; name: string; type: string };

/// A file whose bytes are still being made (pastedText.ts pastedTextFile): its tile shows at once
/// by name and type, and is read once `file` settles.
export type MadeFile = { name: string; type: string; file: Promise<File> };

/// Whether `file` is a MadeFile, by shape: a File from another window (test DOM, frame drop) is
/// not `instanceof` this File.
function isMadeFile(file: File | MadeFile): file is MadeFile {
  return "file" in file && typeof (file as MadeFile).file?.then === "function";
}

/// The prompt's staged attachments: what a paste on the field or a file drop anywhere on the page
/// adds (document-level drop contract, attachments.ts), plus the note a refusal leaves.
/// `attach(files, uploads, kind)` adds files another way (the + menu chooser, which uploads like a
/// drop, or a capture). `pending`: files still being read, shown at once (PendingAttachment).
const EMPTY_PENDING: PendingAttachment[] = [];

export function useAttachmentIntake(options: AttachmentIntakeOptions) {
  const t = useT();
  const [attachments, setAttachments] = useState<ComposerAttachment[]>([]);
  const [pending, setPending] = useState<PendingAttachment[]>([]);
  /// Gestures whose files are still read for twins (attachments.ts filesOnce), each with its chat.
  const [twinReads, setTwinReads] = useState<GestureChat[]>([]);
  const twinReadsRef = useRef<GestureChat[]>(twinReads);
  const pendingRef = useRef<PendingAttachment[]>(pending);
  /// Files a send went ahead of (`goAhead`), by chip id: their result settles the stand-in in the
  /// sent prompt (composer/sendBehind.ts), not a strip chip.
  const ahead = useRef(new Map<string, (result: BehindSendResult) => void>());
  const [attachError, setAttachError] = useState<string | undefined>();
  const [dropping, setDropping] = useState(false);
  /// The drop overlay's state (composer/DropOverlay.tsx). Also in a ref: a refused drag's
  /// `dropEffect` is set inside the drag event, before any render.
  const [drop, setDropState] = useState<DropOverlayState>(HIDDEN_DROP);
  const dropRef = useRef<DropOverlayState>(HIDDEN_DROP);
  const [showDrop] = useState(() => (next: DropOverlayState) => {
    if (next === dropRef.current) return;
    dropRef.current = next;
    setDropState(next);
  });
  const live = useRef({ options, t });
  /// Each batch still being read, with its chat (`scope`). A `bound` one (attachLater) stays with
  /// its chat when a switch carries the prompt.
  const batches = useRef(new Set<{ scope?: string; bound?: boolean }>());
  /// Each pending chip's file, for retry; a chip cancelled by × is removed, so its later read is
  /// dropped.
  const sources = useRef(new Map<string, PendingSource>());
  const cancellationListeners = useRef(new Set<() => void>());
  /// `retry`, for intake's own automatic retry (declared below).
  const retryRef = useRef<(id: string) => void>(() => {});
  /// Chips whose upload (or making) failed, retried on their own (uploadRetry.ts) only while the
  /// chip is here and its chat is shown: another chat's options would upload to that chat's machine.
  /// Its x, a settle or the composer going ends it.
  const autoRetriesRef = useRef<ChipRetries | undefined>(undefined);
  const getAutoRetries = () => {
    if (!autoRetriesRef.current) {
      autoRetriesRef.current = new ChipRetries((id) => {
        const chip = pendingRef.current.find((candidate) => candidate.id === id);
        if (!chip || chip.scope !== live.current.options.scope || !sources.current.has(id)) return false;
        retryRef.current(id);
        return true;
      });
    }
    return autoRetriesRef.current;
  };
  /// Chip `id`'s upload or making failed (`why`, host's words): it keeps loading, says why once that
  /// lasts, and is retried on its own.
  const [retryLater] = useState(() => (id: string, why: string) => {
    setPending((chips) =>
      chips.map((chip) => (chip.id === id ? { ...chip, retrying: why, uploading: false, progress: undefined } : chip)),
    );
    getAutoRetries().failed(id);
  });
  /// Files of chips cancelled while loading (node deleted from the prompt), by id: an undo restoring
  /// the node re-reads its file under the same id (`revive`).
  const parked = useRef(new Map<string, PendingSource>());
  /// Each staged image whose original's upload failed: its file, retried on its own while its chip
  /// is in the strip (leaving by x, send or chat switch takes the file), and why (`originalFailures`,
  /// shown once that lasts). This page's state, never the chip's: a draft, wake or other chat gets
  /// the preview with nothing to retry.
  const originals = useRef(new Map<string, File>());
  const [originalFailures, setOriginalFailures] = useState<Readonly<Record<string, string>>>({});
  /// Staged images whose original is still streaming to the chat's machine, by chip id: a send too large for one acpmux message waits for them, so previews go as links to originals (promptBudget.ts `awaitsOriginals`).
  const [originalUploads, setOriginalUploads] = useState<ReadonlySet<string>>(() => new Set());
  /// Staged images a send waits for regardless of size while their original uploads (a capture over the image cap: the preview is reduced, the agent needs the original).
  const needsOriginal = useRef(new Set<string>());
  const [originalUpload] = useState(
    () => (id: string, on: boolean) =>
      setOriginalUploads((now) => {
        if (!on) needsOriginal.current.delete(id);
        if (now.has(id) === on) return now;
        const next = new Set(now);
        if (on) next.add(id);
        else next.delete(id);
        return next;
      }),
  );
  /// Host-made chips (attachLater) whose `make` has not answered, each with its host-side stop, if any.
  const making = useRef(new Map<string, (() => void) | undefined>());
  /// Staged chips now, so an upload can see its chip was removed (x or send).
  const stagedNow = useRef<readonly ComposerAttachment[]>(attachments);
  /// `retryOriginal`, for the asks below (declared after them).
  const retryOriginalRef = useRef<(id: string) => Promise<void>>(async () => {});
  /// Originals retried on their own (uploadRetry.ts), in the chat showing them: a chip leaving the strip takes its file, and one not in the strip (another chat's swapped-in drafts) is not asked through this chat's upload.
  const originalRetriesRef = useRef<ChipRetries | undefined>(undefined);
  const getOriginalRetries = () => {
    if (!originalRetriesRef.current) {
      originalRetriesRef.current = new ChipRetries((id) => {
        if (!originals.current.has(id) || !stagedNow.current.some((chip) => chip.id === id)) return false;
        void retryOriginalRef.current(id);
        return true;
      });
    }
    return originalRetriesRef.current;
  };
  /// Staged image `id`'s original was not saved (`failed`, why): it is re-saved on its own, local chat or not (an oversized prompt goes with links only once originals are saved, promptBudget.ts), and its chip says why once that lasts, with no Retry.
  const [originalMissed] = useState(() => (id: string, failed: string) => {
    setOriginalFailures((now) => (now[id] === failed ? now : { ...now, [id]: failed }));
    getOriginalRetries().failed(id);
  });
  // Keep render-derived refs synced before everDrawn, cancellationListeners, and carry layout effects read them.
  useLayoutEffect(() => {
    twinReadsRef.current = twinReads;
    pendingRef.current = pending;
    live.current = { options, t };
    stagedNow.current = attachments;
  });
  /// Chips a commit has drawn: one not yet drawn is not gone. Set from the layout phase, before that commit's passive effects (cleanup effect below), never from a discarded render.
  const everDrawn = useRef(new Set<string>());
  useLayoutEffect(() => {
    for (const attachment of attachments) everDrawn.current.add(attachment.id);
  }, [attachments]);
  /// Each intake chip's paste-order place (gesture, then file), so a chip ready first still lands where pasted, across batches.
  const places = useRef(new Map<string, number>());
  const gestures = useRef(0);
  const scope = options.scope;
  useLayoutEffect(() => {
    for (const changed of cancellationListeners.current) changed();
  }, [attachments, scope]);
  const lastScope = useRef(scope);
  // Before paint: a carried placeholder never leaves the strip for a frame.
  useLayoutEffect(() => {
    const from = lastScope.current;
    lastScope.current = scope;
    if (
      from === scope ||
      live.current.options.suppressCarry?.(from, scope) ||
      (from !== undefined && !live.current.options.carries?.())
    )
      return;
    for (const batch of batches.current) if (batch.scope === from && !batch.bound) batch.scope = scope;
    setPending((chips) => chips.map((chip) => (chip.scope === from && !chip.bound ? { ...chip, scope } : chip)));
  }, [scope]);
  /// `uploads`: the person dropped, pasted or chose these, so the host may save what the composer can't attach and the chip sends the saved path (composer/intakeFiles.ts); never a capture. `kind`: drop or paste (host of a local chat knows the paths: `localPaths`), or file-input pick (`choose`). `again`: the failed chip whose file `given` is, read again under its id, keeping its place in strip and text.
  /// Pending image `id`'s header answered `size` (undefined: none), or SHAPE_WAIT_MS passed: its tile shows, at its thumbnail's shape once it has one.
  const [sized] = useState(
    () => (id: string, size?: { width: number; height: number }) =>
      setPending((chips) =>
        chips.some((chip) => chip.id === id && (chip.sizing || (size && !chip.size)))
          ? chips.map((chip) =>
              chip.id === id ? { ...chip, sizing: false, ...(size && !chip.size ? { size } : {}) } : chip,
            )
          : chips,
      ),
  );
  /// Video `id`'s header answered `videoShape` (undefined: none, or SHAPE_WAIT_MS passed): its tile shows, square until shaped; an already-made chip takes the shape too (a local chat links a video before its header answers).
  const [shaped] = useState(() => (id: string, videoShape?: number) => {
    setPending((chips) =>
      chips.some((chip) => chip.id === id && (chip.sizing || (videoShape && !chip.videoShape)))
        ? chips.map((chip) =>
            chip.id === id
              ? { ...chip, sizing: false, ...(videoShape && !chip.videoShape ? { videoShape } : {}) }
              : chip,
          )
        : chips,
    );
    if (!videoShape) return;
    setAttachments((chips) =>
      chips.some((chip) => chip.id === id && !chip.videoShape)
        ? chips.map((chip) => (chip.id === id ? { ...chip, videoShape } : chip))
        : chips,
    );
  });
  const [intake] = useState<Intake>(() => async (given, uploads = false, kind, again, needs = false, chat) => {
    if (given.length === 0) return;
    // When the page took the gesture: the host answers a source only from an earlier record (composer/attachmentSources.ts).
    const gestureAt = chat?.gestureAt ?? Date.now();
    const files = again === undefined ? given : given.slice(0, 1);
    // A pick too: a local chat links picked files where they are, like a Finder drop, instead of streaming copies (an older host answers nothing).
    const dropped: DroppedKind | undefined = kind;
    // The chat the gesture was made in, with its upload and paths, as the gesture's task had them.
    const current = chat?.options ?? live.current.options;
    const batch = { scope: current.scope };
    const lookup = Boolean(dropped && current.localPaths);
    const linkImages = !current.allowImages && Boolean((dropped && current.localPaths) || (uploads && current.upload));
    // In the paste's or drop's own task, so React draws before the next frame. Images and videos wait at most SHAPE_WAIT_MS for the header, never for the picture (Leo, 2026-11-18: "dragging and dropping attachments of any size should never take time to load. It should just be able to show you the thing").
    const shown: PendingAttachment[] = files.map((file) => {
      const video = isVideoName(file.name);
      const image = isImageFile(file) && (lookup || video || !linkImages);
      return {
        id: again ?? crypto.randomUUID(),
        name: file.name,
        image,
        ...(lookup && experimentSwitchOn(ATTACHMENT_TYPE_ICONS) ? { resolvingPath: true } : {}),
        ...(!image && !video && !isMadeFile(file) ? { fileSize: file.size } : {}),
        ...(video ? { video: true } : {}),
        ...(!isMadeFile(file) && (image || video)
          ? lookup
            ? { [localDraftShape]: draftShapeOf(file, video) }
            : { sizing: true }
          : {}),
        scope: batch.scope,
      };
    });
    /// Image `index`'s own picture on its tile while it still loads (instantPreview).
    const showOwnPicture = (index: number) => {
      const id = shown[index]!.id;
      void instantPreview(files[index]!).then((preview) => {
        if (!preview) return;
        setPending((chips) =>
          chips.some((chip) => chip.id === id && !chip.failed && !chip.preview)
            ? chips.map((chip) => (chip.id === id ? { ...chip, preview, sizing: false } : chip))
            : chips,
        );
      });
    };
    // Shape and picture fill in as they come; only the shape, within the frame. A path-first gesture (`lookup`) goes by path with no picture to make; a file with no host path (clipboard screenshot) reads its bytes and gets its picture then (needsBytes below).
    files.forEach((file, index) => {
      const { id, image, video, sizing } = shown[index]!;
      if (lookup || (!image && !video)) return;
      // timeout: a header that does not answer within the frame must not hold its tile unseen.
      const deadline = sizing ? setTimeout(() => (video ? shaped(id) : sized(id)), SHAPE_WAIT_MS) : undefined;
      // A page-made capture (Attach Screenshot) has no bytes yet: shape once it has.
      if (isMadeFile(file)) {
        if (image)
          void file.file.then(
            (made) => sizeFromHeader(made, (size) => sized(id, size)),
            () => {},
          );
      } else if (sizing) {
        // Video shape from its header (videoShape.ts): square until it answers.
        if (video)
          void videoShapeOf(file).then((videoShape) => {
            clearTimeout(deadline);
            shaped(id, videoShape);
          });
        else
          sizeFromHeader(file, (size) => {
            clearTimeout(deadline);
            sized(id, size);
          });
      }
      // An image's own picture, on its tile while it still loads.
      showOwnPicture(index);
    });
    // This read's own source per chip: a chip cancelled and revived (undo, `revive`) or read again under the same id gets a new one, and only the read owning the id's current source settles it, so an older read never takes or drops the newer one's.
    const owned = shown.map((chip, index): FileSource => {
      const file = files[index]!;
      const source = { file: isMadeFile(file) ? file.file : file, uploads, name: file.name, type: file.type };
      sources.current.set(chip.id, source);
      return source;
    });
    const owns = (index: number) => sources.current.get(shown[index]!.id) === owned[index];
    const gesture = (gestures.current += 1);
    // Paste order: a re-read chip keeps its original place.
    shown.forEach((chip, index) => {
      if (!places.current.has(chip.id)) places.current.set(chip.id, gesture * 100_000 + index);
      if (needs) needsOriginal.current.add(chip.id);
    });
    batches.current.add(batch);
    // A re-read chip is the same chip loading again, in one render: never gone for a frame, so its text node stays (inlineAttachments.tsx).
    if (again !== undefined)
      setPending((chips) =>
        chips.some((chip) => chip.id === again)
          ? chips.map((chip) =>
              // Still the failure being retried: its tile's "Still trying" stays through the try.
              chip.id === again ? { ...shown[0]!, ...(chip.retrying ? { retrying: chip.retrying } : {}) } : chip,
            )
          : [...chips, shown[0]!],
      );
    else {
      setPending((chips) => [...chips, ...shown]);
      // A gesture read after the person left its chat goes to that chat's strip, not this prompt.
      if (batch.scope === live.current.options.scope) current.place?.(shown, dropped);
    }
    const paths = current.localPaths;
    /// The chip each file became, by index, for its original's path arriving later.
    const made: (string | undefined)[] = [];
    // Each file's source: a page-made one knows it (a capture cmux took); the host says the rest for drop, paste or file-input pick (composer/attachmentSources.ts, within its deadline). A chip never waits for the answer: it goes in when ready with the source known by then, and a later answer is added where staged in this chat's strip. A source is a label only, so it never holds a send. Unknown source: none.
    const fileSource: (AttachmentSource | undefined)[] = [];
    const askedFiles: File[] = [];
    const askedIndices: number[] = [];
    for (let index = 0; index < files.length; index += 1) {
      const file = files[index]!;
      const madeFile = isMadeFile(file);
      const source = madeFile ? undefined : sourceOfFile(file);
      fileSource.push(source);
      if (kind && !madeFile && !source) {
        askedFiles.push(file);
        askedIndices.push(index);
      }
    }
    if (askedFiles.length > 0)
      void attachSources(kind!, askedFiles, undefined, gestureAt).then((sources) => {
        const late = new Map<string, AttachmentSource>();
        for (let at = 0; at < sources.length; at += 1) {
          const source = sources[at];
          if (!source) continue;
          const file = askedFiles[at]!;
          const index = askedIndices[at]!;
          fileSource[index] = source;
          // A failed chip asked again reads the same file: it keeps the answer.
          withSource(file, source);
          // A chip already staged here before the answer gets it now.
          const id = made[index];
          if (id && staged.has(id)) late.set(id, source);
        }
        if (late.size > 0)
          setAttachments((chips) => {
            let next: ComposerAttachment[] | null = null;
            for (let i = 0; i < chips.length; i += 1) {
              const chip = chips[i]!;
              const source = late.get(chip.id);
              if (source && !chip.source) {
                if (next === null) next = chips.slice(0, i);
                next.push({ ...chip, source });
              } else if (next !== null) {
                next.push(chip);
              }
            }
            return next ?? chips;
          });
      });
    const sourced = (index: number, attachment: ComposerAttachment): ComposerAttachment => {
      const source = fileSource[index];
      return source && !attachment.source ? { ...attachment, source } : attachment;
    };
    /// Chips this batch put in this chat's strip (not handed to another chat).
    const staged = new Set<string>();
    const marked = new Set<number>();
    // Each file's placeholder goes in the same render as what it became, the moment it is ready.
    const settle = (index: number) => {
      const id = shown[index]!.id;
      if (!owns(index)) return false;
      sources.current.delete(id);
      autoRetriesRef.current?.end(id);
      setPending((chips) => chips.filter((chip) => chip.id !== id));
      return true;
    };
    const ready = (index: number, read: ComposerAttachment): void => {
      if (!settle(index)) return;
      // A file the prompt already went with: its chip settles the prompt's stand-in, never the strip.
      const behind = ahead.current.get(shown[index]!.id);
      if (behind) {
        ahead.current.delete(shown[index]!.id);
        behind({ chip: sourced(index, { ...read, id: shown[index]!.id }) });
        return;
      }
      const thumb = keptThumb(read.id);
      if (thumb) keepThumb(shown[index]!.id, thumb);
      const tile = shown[index]!;
      const attachment = sourced(index, {
        ...read,
        id: tile.id,
        ...(tile[localDraftShape] && (read.kind === "image" || read.kind === "link")
          ? { [localDraftShape]: tile[localDraftShape] }
          : {}),
      });
      made[index] = attachment.id;
      // The composer moved to another chat meanwhile: the chip is the chat's it was pasted in.
      const now = live.current.options;
      if (batch.scope !== now.scope) {
        if (batch.scope !== undefined) now.elsewhere?.(batch.scope, [attachment]);
        return;
      }
      // Paste order regardless of readiness: before the first staged chip pasted after it.
      const place = places.current.get(attachment.id)!;
      staged.add(attachment.id);
      setAttachments((staged) => {
        const at = staged.findIndex((chip) => (places.current.get(chip.id) ?? -1) > place);
        if (at < 0 || staged.some((chip) => chip.id === attachment.id)) return appendAttachments(staged, [attachment]);
        return [...staged.slice(0, at), attachment, ...staged.slice(at)];
      });
    };
    const failed = (index: number, error: IntakeError) => {
      const id = shown[index]!.id;
      if (!owns(index)) return;
      marked.add(index);
      const failed = intakeErrorText(error, live.current.t);
      // A file the prompt already went with: the prompt's row fails with its words (no tile is left).
      const behind = ahead.current.get(id);
      if (behind) {
        ahead.current.delete(id);
        settle(index);
        behind({ error: failed });
        return;
      }
      // A failed upload (the host's words, never a composer refusal) is retried on its own while its chip is here (uploadRetry.ts), loading meanwhile. A host's outright refusal (`final`: app could not save, full disk) is retried too, slower as backoff grows: the disk may be freed, and the tile says why.
      if (uploads && "text" in error) {
        retryLater(id, failed);
        return;
      }
      // Refused here (a re-read included): retrying would fail the same way.
      autoRetriesRef.current?.end(id);
      setPending((chips) =>
        chips.map((chip) =>
          chip.id === id ? { ...chip, failed, retrying: undefined, uploading: false, progress: undefined } : chip,
        ),
      );
    };
    await (async () => {
      // A file still being made (a huge paste's text, one slice per task) is awaited here, after its tile drew.
      const settled = files.every((file): file is File => !isMadeFile(file))
        ? files
        : await Promise.all(files.map((file) => (isMadeFile(file) ? file.file : file)));
      // Bytes are made: a retry reads these, never the promise again.
      settled.forEach((file, index) => {
        owned[index]!.file = file;
      });
      await intakeFiles(
        settled,
        {
          allowImages: current.allowImages,
          deduplicateImages: lookup && (kind === "paste" || kind === "drop"),
          ...(dropped && paths ? { localPaths: (batch: File[]) => paths(dropped, batch, gestureAt) } : {}),
          ...(uploads && current.upload ? { upload: current.upload } : {}),
          // A file not yet a chip: its tile's x. A chip already (image whose original still uploads): gone from the strip (x or sent), so the original would go nowhere.
          cancelled: Object.assign(
            (index: number) => {
              const chip = made[index];
              if (!chip) return !owns(index);
              return chipRemoved({
                chip,
                stagedHere: staged.has(chip),
                everDrawn: everDrawn.current.has(chip),
                pastedIn: batch.scope,
                showing: live.current.options.scope,
                strip: stagedNow.current,
              });
            },
            {
              subscribe: (_index: number, changed: () => void) => {
                cancellationListeners.current.add(changed);
                return () => {
                  cancellationListeners.current.delete(changed);
                };
              },
            },
          ),
        },
        {
          ready,
          duplicate: (index) => {
            const id = shown[index]!.id;
            if (!settle(index)) return;
            // A stand-in marked duplicate must still settle its sendBehind promise so direct.ts never wedges aheadTail.
            const behind = ahead.current.get(id);
            if (behind) {
              ahead.current.delete(id);
              behind({ error: live.current.t("upload.notCompleted") });
            }
          },
          needsBytes: (indices) => {
            const ids = new Set<string>();
            for (let i = 0; i < indices.length; i += 1) {
              const index = indices[i]!;
              if (owns(index)) ids.add(shown[index]!.id);
            }
            if (ids.size > 0) {
              setPending((chips) => chips.map((chip) => (ids.has(chip.id) ? { ...chip, resolvingPath: false } : chip)));
            }
            // No path: the bytes become its preview, so its own picture shows meanwhile, as an upload's does (Leo, 2026-11-07: "can't we make this all "appear" a lot faster").
            if (lookup)
              for (const index of indices)
                if (owns(index) && shown[index]!.image && !shown[index]!.video) showOwnPicture(index);
          },
          failed,
          uploading: (index) => {
            const image = made[index];
            if (image) originalUpload(image, true);
            if (!owns(index)) return;
            const id = shown[index]!.id;
            setPending((chips) => chips.map((chip) => (chip.id === id ? { ...chip, uploading: true } : chip)));
          },
          // Whole percents only: a multi-GB file sends thousands of chunks.
          progress: (index, done) => {
            if (!owns(index)) return;
            const id = shown[index]!.id;
            const progress = Math.floor(Math.min(1, Math.max(0, done)) * 100) / 100;
            setPending((chips) =>
              chips.some((chip) => chip.id === id && chip.progress !== progress)
                ? chips.map((chip) => (chip.id === id ? { ...chip, progress } : chip))
                : chips,
            );
          },
          original: (index, path, name) => {
            const id = made[index];
            if (id) originalUpload(id, false);
            setAttachments((staged) =>
              staged.map((chip) => (chip.id === id ? { ...chip, originalPath: path, originalName: name } : chip)),
            );
          },
          // The preview still sends; its original is re-saved on its own (`originalMissed`).
          originalFailed: (index, error) => {
            const id = made[index];
            if (id) originalUpload(id, false);
            // Only in the chat shown: a chip in another chat's kept draft returns unmarked.
            if (!id || !staged.has(id) || batch.scope !== live.current.options.scope) return;
            originals.current.set(id, settled[index]!);
            originalMissed(id, intakeErrorText(error, live.current.t));
          },
        },
      );
    })().finally(() => {
      batches.current.delete(batch);
      for (const id of made) if (id) originalUpload(id, false);
      // A file intake said nothing of (it threw) is not left loading.
      shown.forEach((chip, index) => {
        if (owns(index) && !marked.has(index)) failed(index, { name: chip.name, reason: "unsupported" });
      });
    });
  });
  /// The refusal now (`refusal`), said in the composer's note: true when nothing may be attached.
  const [refused] = useState(() => () => {
    const why = live.current.options.refusal?.();
    if (why) setAttachError(why);
    return why !== undefined;
  });
  const [attach] = useState(
    () =>
      (given: (File | MadeFile)[], uploads = false, kind?: SourceKind, needs = false, made?: GestureChat) =>
        given.length && refused() ? Promise.resolve() : intake(given, uploads, kind, undefined, needs, made),
  );
  /// A chip the host makes from something of its own (a long dictation recording sent to the chat's machine): its tile shows at once, drawn before this returns so a same-task send (dictation's auto-send) waits for it. `make` answers the chip, or undefined/throws and the tile keeps loading while `make` is retried (uploadRetry.ts), saying `failure` once that lasts. A send keeps waiting through a failure (`bound`): it goes with the chip once made, or without it once its × drops it. × runs `stop` and drops whatever `make` answers later, as does the composer going away.
  /// The tile goes in at the caret like a paste's, and the chip `make` answers takes its id there: it never waits above the text then jumps in (Leo, 2026-11-09: "the attachments preview going into the top area of hte composer and THEN to where they shuld be").
  /// `again`: a retry, the failed tile made again in place.
  const [attachLater] = useState(
    () =>
      (
        name: string,
        make: () => Promise<ComposerAttachment | undefined>,
        failure: string,
        stop?: () => void,
        again?: string,
      ) => {
        if (again === undefined && refused()) return stop?.();
        const batch = { scope: live.current.options.scope, bound: true };
        const chip: PendingAttachment = {
          id: again ?? crypto.randomUUID(),
          name,
          image: false,
          scope: batch.scope,
          bound: true,
        };
        sources.current.set(chip.id, { make, name, failure, stop });
        making.current.set(chip.id, stop);
        batches.current.add(batch);
        // Its node goes in at the caret in the same commit that first draws its tile: placed later, the inline strip drew the tile one frame before its node (composer-paste-instant.test.tsx).
        flushSync(() => {
          setPending((chips) =>
            again !== undefined && chips.some((shown) => shown.id === again)
              ? chips.map((shown) =>
                  shown.id === again ? { ...chip, ...(shown.retrying ? { retrying: shown.retrying } : {}) } : shown,
                )
              : [...chips, chip],
          );
          if (again === undefined) live.current.options.place?.([chip]);
        });
        void make()
          .catch(() => undefined)
          .then((made) => {
            making.current.delete(chip.id);
            batches.current.delete(batch);
            if (!sources.current.has(chip.id)) return;
            // Not made: retried on its own (uploadRetry.ts), tile still loading.
            if (!made) return retryLater(chip.id, failure);
            autoRetriesRef.current?.end(chip.id);
            sources.current.delete(chip.id);
            const attachment = { ...made, id: chip.id };
            setPending((chips) => chips.filter((shown) => shown.id !== chip.id));
            // The composer moved to another chat meanwhile: the chip is the chat's it was made for.
            const now = live.current.options;
            if (batch.scope !== now.scope) {
              if (batch.scope !== undefined) now.elsewhere?.(batch.scope, [attachment]);
              return;
            }
            setAttachments((staged) => appendAttachments(staged, [attachment]));
          });
      },
  );
  // Composer going away: a chip still being made has nowhere to land, so it stops and whatever `make` answers later is dropped (its source too).
  useEffect(
    () => () => {
      for (const [id, stop] of making.current) {
        sources.current.delete(id);
        stop?.();
      }
      making.current.clear();
    },
    [],
  );
  /// A pending chip's ×: it goes, and whatever its read makes later is dropped; a host-made chip (attachLater) is stopped too. A file's source is kept a while for an undo (`revive`).
  const [cancel] = useState(() => (id: string) => {
    // A file a sent prompt went ahead of is that prompt's now: the composer clearing its node keeps it.
    if (ahead.current.has(id)) return;
    const source = sources.current.get(id);
    if (source && "make" in source) source.stop?.();
    else if (source) {
      parked.current.delete(id);
      parked.current.set(id, source);
      // Only the latest few: an undo reaches back a short way.
      for (const old of parked.current.keys()) {
        if (parked.current.size <= PARKED_MAX) break;
        parked.current.delete(old);
      }
    }
    making.current.delete(id);
    sources.current.delete(id);
    autoRetriesRef.current?.end(id);
    for (const changed of cancellationListeners.current) changed();
    setPending((chips) => chips.filter((chip) => chip.id !== id));
  });
  /// The person sends while dropped, pasted or picked files are still attaching (path still asked, or bytes still streaming): the send goes now, never held (Leo, 2026-11-17: "I drag and drop it in what are you encoding"). Each such file leaves the strip as a stand-in chip going with the prompt (composer/sendBehind.ts), settled when the file is its chip; its read or upload continues behind.
  /// Answers the stand-ins, or undefined when the send must still wait: a capture whose original is the point (`needsOriginal`), a `bound` host-made chip, a failed one, or a gesture's files still sorted. An image still making its preview goes ahead too: its stand-in settles as the preview chip (`ready`), as the send would have waited for (a remote screenshot's decode held Send ~575 ms).
  const [goAhead] = useState(() => (): ComposerAttachment[] | undefined => {
    const scope = live.current.options.scope;
    const here = pendingRef.current.filter((chip) => chip.scope === scope);
    if (!here.length || twinReadsRef.current.some((read) => read.scope === scope)) return undefined;
    const files = here.map((chip) => {
      const source = sources.current.get(chip.id);
      // A file whose bytes are still being made is not one yet.
      // One the host may not take (`uploads` false) could only be refused: the send waits.
      const file = source && "file" in source && source.uploads && !("then" in source.file) ? source.file : undefined;
      return needsOriginal.current.has(chip.id) || chip.failed || chip.bound || chip.retrying || !file
        ? undefined
        : { chip, file };
    });
    if (files.some((entry) => entry === undefined)) return undefined;
    const standIns = files.map((entry) => {
      const { chip, file } = entry!;
      let settle!: (result: BehindSendResult) => void;
      sendBehind(chip.id, new Promise<BehindSendResult>((resolve) => (settle = resolve)));
      ahead.current.set(chip.id, settle);
      return {
        id: chip.id,
        kind: "link",
        name: chip.name,
        mimeType: file.type || "application/octet-stream",
        size: file.size,
        ...(chip.videoShape ? { videoShape: chip.videoShape } : {}),
      } satisfies ComposerAttachment;
    });
    const gone = new Set<string>();
    for (let i = 0; i < standIns.length; i += 1) gone.add(standIns[i]!.id);
    pendingRef.current = pendingRef.current.filter((chip) => !gone.has(chip.id));
    setPending((chips) => chips.filter((chip) => !gone.has(chip.id)));
    return standIns;
  });
  /// A cancelled loading chip's node came back (undo): its file is read again under its id, drawn loading then as the result. A file still being made goes as the MadeFile, read once ready. False when its file is not kept.
  const [revive] = useState(() => (id: string): boolean => {
    const source = parked.current.get(id);
    if (!source || "make" in source) return false;
    parked.current.delete(id);
    const { file, name, type } = source;
    void intake(["then" in file ? { name, type, file } : file], source.uploads, undefined, id);
    return true;
  });
  /// A staged image's original re-uploaded, preview staying staged. Its failure stays meanwhile and goes once saved.
  const [retryOriginal] = useState(() => async (id: string) => {
    const file = originals.current.get(id);
    const upload = live.current.options.upload;
    if (!file || !upload) return originalRetriesRef.current?.end(id);
    originals.current.delete(id);
    // Out of the strip meanwhile (sent, removed, chat switched): the upload stops silently.
    const gone = () => !stagedNow.current.some((chip) => chip.id === id);
    originalUpload(id, true);
    const sent = await upload([file], gone)
      .catch((failure: unknown): UploadResult => ({
        error: failure instanceof Error ? failure.message : String(failure),
      }))
      .finally(() => originalUpload(id, false));
    const path = sent && "paths" in sent ? sent.paths[0] : undefined;
    if (gone()) return originalRetriesRef.current?.end(id);
    if (path) {
      originalRetriesRef.current?.end(id);
      setOriginalFailures((now) => {
        if (!(id in now)) return now;
        const rest = { ...now };
        delete rest[id];
        return rest;
      });
      return setAttachments((chips) =>
        chips.map((chip) => (chip.id === id ? { ...chip, originalPath: path, originalName: file.name } : chip)),
      );
    }
    originals.current.set(id, file);
    const error: IntakeError =
      sent && "error" in sent ? { text: sent.error } : { name: file.name, reason: "unsupported" };
    originalMissed(id, intakeErrorText(error, live.current.t));
  });
  useLayoutEffect(() => {
    retryOriginalRef.current = retryOriginal;
  }, [retryOriginal]);
  /// An image no longer in the strip has nothing to retry: its original's file and failure go. Only for one a commit drew (`everDrawn`): this runs after paint, and an original failing in between belongs to a chip not yet drawn, which is not gone (same race as inlineAttachments.tsx `drawnLoading`).
  useEffect(() => {
    if (originals.current.size === 0) return;
    let attachedIds: Set<string> | undefined;
    if (attachments.length > 4) {
      attachedIds = new Set<string>();
      for (let i = 0; i < attachments.length; i += 1) attachedIds.add(attachments[i]!.id);
    }
    let left: Set<string> | undefined;
    for (const id of originals.current.keys()) {
      if (!everDrawn.current.has(id)) continue;
      let stillAttached = false;
      if (attachedIds) {
        stillAttached = attachedIds.has(id);
      } else {
        for (let i = 0; i < attachments.length; i += 1) {
          if (attachments[i]!.id === id) {
            stillAttached = true;
            break;
          }
        }
      }
      if (!stillAttached) {
        if (!left) left = new Set();
        left.add(id);
      }
    }
    if (!left) return;
    for (const id of left) {
      originals.current.delete(id);
      originalRetriesRef.current?.end(id);
    }
    const gone = left;
    setOriginalFailures((now) => {
      let hasGone = false;
      for (const id in now) {
        if (Object.hasOwn(now, id) && gone.has(id)) {
          hasGone = true;
          break;
        }
      }
      if (!hasGone) return now;
      const next: Record<string, string> = {};
      for (const id in now) {
        if (Object.hasOwn(now, id) && !gone.has(id)) next[id] = now[id]!;
      }
      return next;
    });
  }, [attachments]);
  /// A failed chip retried (uploadRetry.ts): its file is re-read (and re-uploaded if it was) as the same chip, in place; a retry read as a new paste went in at the caret or nowhere (review of #26545). A staged image: its original is re-uploaded.
  const [retry] = useState(() => (id: string) => {
    if (originals.current.has(id)) return void retryOriginal(id);
    const source = sources.current.get(id);
    if (source && "make" in source) {
      attachLater(source.name, source.make, source.failure, source.stop, id);
      return;
    }
    const file = source?.file;
    // A file whose bytes were never made has nothing to retry.
    if (!source || !file || "then" in file) return;
    // Without the paste's kind: the host's record of file locations was for that gesture only.
    void intake([file], source.uploads, undefined, id);
  });
  useLayoutEffect(() => {
    retryRef.current = retry;
  }, [retry]);
  // The pane showing again retries each failing chip at once; a hidden pane retries nothing (autoRetry.ts). A pending retry timer goes with the composer.
  useEffect(() => {
    const stopVisibility = subscribePageVisibilityWake(() => {
      autoRetriesRef.current?.wake();
      originalRetriesRef.current?.wake();
    });
    return () => {
      stopVisibility();
      autoRetriesRef.current?.dispose();
      originalRetriesRef.current?.dispose();
    };
  }, []);
  // Back in a failing chip's chat: retry at once, not after the backoff grown while another chat was shown.
  useEffect(() => {
    autoRetriesRef.current?.wake();
  }, [scope]);
  useEffect(() => {
    // One set of bytes is one chip (attachments.ts filesOnce). While twins are read (at most a frame)
    // the gesture holds a send, and its chips go to the chat it was made in.
    const attachOnce = (files: File[], uploads: boolean, kind: SourceKind) => {
      const { options } = live.current;
      // Match native paths against the original gesture, before comparing clipboard images.
      if (options.localPaths) return void attach(files, uploads, kind);
      const once = filesOnce(files);
      if (Array.isArray(once)) return void attach(once, uploads, kind);
      const made = { scope: options.scope, options, gestureAt: Date.now() };
      setTwinReads((reads) => [...reads, made]);
      void once.then((kept) => {
        setTwinReads((reads) => reads.filter((read) => read !== made));
        return attach(kept, uploads, kind, false, made);
      });
    };
    const paste = (event: ClipboardEvent) => {
      if (live.current.options.locked?.() || pastesPlaced.has(event)) return;
      // Paste and Match Style is the copy's words only: no file or picture chips (plainPaste.ts). A copy
      // with no words (a file alone) still attaches.
      if (plainPasteWords(event) !== undefined) return;
      const owned = live.current.options.pasteTarget(event.target as Node);
      if (!owned) return;
      const pasted = filesFrom(event.clipboardData);
      // An image copied as HTML only or as `![…](data:…)` text (a prompt copied from a bubble) becomes a
      // chip too; the text still goes into the field (textarea paste, prompt handler) without the images.
      const other = pasted.length ? undefined : pastedImageFiles(event.clipboardData);
      const files = other ? other.files : pasted;
      if (!other) event.preventDefault();
      if (files.length) attachOnce(files, owned.uploads, "paste");
      if (other?.text !== undefined) pasteTextInto(event, other.text);
    };
    // This composer's box is off screen (a parked chat view): another composer takes the drag.
    // Read once per drag, not per `dragover` (dropOverlayState.ts `DragMemo`).
    const memo = new DragMemo();
    const unseen = () => {
      const { dropTarget } = live.current.options;
      return dropTarget !== undefined && !memo.shown(dropTarget());
    };
    const removeFileDropLifecycle = installFileDropLifecycle(
      (files) => {
        const hidden = unseen();
        memo.clear();
        if (live.current.options.locked?.()) return showDrop(HIDDEN_DROP);
        if (hidden) return showDrop(HIDDEN_DROP);
        if (refused()) return showDrop(HIDDEN_DROP);
        showDrop(landDropOverlay(dropRef.current, files));
        // The keyboard first, so an inline attachment lands at the caret the drop put at the end.
        focusFieldForDrop(live.current.options.dropField?.());
        attachOnce(files, true, "drop");
      },
      (active, event) => {
        const { allowImages, dropZone, locked } = live.current.options;
        const closed = locked?.() === true || unseen() || live.current.options.refusal?.() !== undefined;
        if (!active) memo.clear();
        setDropping(active && !closed);
        if (closed) return showDrop(HIDDEN_DROP);
        showDrop(stepDropOverlay(dropRef.current, active, event, allowImages, dropZone?.(), memo));
      },
    );
    document.addEventListener("paste", paste);
    return () => {
      removeFileDropLifecycle();
      document.removeEventListener("paste", paste);
    };
  }, [attach, showDrop, refused]);
  /// The chips a send waits for: ones still reading, streaming to the session's machine, or whose
  /// upload failed (retried on its own until made or removed by its x). A prompt never goes without a
  /// file the person added (Leo, 2026-11-01: "oh i guess mp4 couldnt get sent").
  /// A refused file (no images here, undecodable) holds none: retrying could never help.
  let shown: PendingAttachment[];
  let loading = 0;
  if (pending.length === 0) {
    shown = EMPTY_PENDING;
  } else {
    let allMatch = true;
    for (let i = 0; i < pending.length; i += 1) {
      if (pending[i]!.scope !== scope) {
        allMatch = false;
        break;
      }
    }
    if (allMatch) {
      shown = pending;
      for (let i = 0; i < pending.length; i += 1) {
        if (!pending[i]!.failed) loading += 1;
      }
    } else {
      const filtered: PendingAttachment[] = [];
      for (let i = 0; i < pending.length; i += 1) {
        const chip = pending[i]!;
        if (chip.scope === scope) {
          filtered.push(chip);
          if (!chip.failed) loading += 1;
        }
      }
      shown = filtered.length === 0 ? EMPTY_PENDING : filtered;
    }
  }
  for (let i = 0; i < twinReads.length; i += 1) {
    if (twinReads[i]!.scope === scope) loading += 1;
  }
  /// The same chips (useSendWhenAttached's `unsettled`).
  const unsettled = loading;
  /// Video chips whose poster and frames the host still reads, for a chat on this Mac
  /// (composer/videoAttachments.ts). No send waits for them: a video goes as its path.
  const videoReading = useVideoInfo(
    attachments,
    setAttachments,
    Boolean(options.localPaths) || options.localChat === true,
  );
  /// The landing animation ended: the overlay hides.
  const [dropLanded] = useState(() => () => showDrop(HIDDEN_DROP));
  return {
    attachments,
    setAttachments,
    pending: shown,
    // Every chat shows these: an original is saved again wherever the agent runs.
    originalFailures,
    originalUploads,
    needsOriginal: (id: string) => needsOriginal.current.has(id),
    loading,
    unsettled,
    videoReading,
    cancel,
    /// Retries a failed chip at once (upload, making, original). The composer retries on its own
    /// (uploadRetry.ts); a test or caller that knows the cause cleared may retry sooner.
    goAhead,
    retry,
    revive,
    attachError,
    setAttachError,
    dropping,
    drop,
    dropLanded,
    attach,
    attachLater,
    /// Says the refusal (`refusal`) when there is one: true when nothing may be attached now.
    refused,
  };
}

/// A prompt sent while its files are still being read (`pending`) is held and goes once, when the
/// last is a chip. `hold(send)` holds it if files are pending (true; a later hold replaces it), else
/// does nothing (false). `send` runs after the render with the chips, so it must read composer
/// state then (a ref). A new `scope` (another chat) drops the held prompt.
///
/// `unsettled` (default `pending`) is what a held send waits for. The composer counts files
/// streaming to the session's machine and failed uploads, so a send waits for every file added (or
/// its x).
///
/// `bind` binds the key press or click to the send when held; the send gets it (`send(gesture)`).
/// The host keeps one grant per gesture, and a pasted file's `chat.upload.begin` spent the Enter
/// of a send bound only once the chip was ready (Leo, 2026-11-06, "Not sent: it needs your own key press or click.").
/// `hold(send, kept)`: a send already holding its gesture keeps it and binds none; a later hold
/// keeps the held one's gesture. `hold(send, kept, bindOwn)`: a send whose gesture binds otherwise
/// (`/side`'s) binds with `bindOwn`.
function createSendWhenAttachedController<G>(initialPending: number, initialBind?: () => G | undefined) {
  let held: { send: (gesture?: G) => void; gesture: G | undefined } | undefined;
  let count = initialPending;
  let binder = initialBind;
  const hold = Object.assign(
    (send: (gesture?: G) => void, kept?: G, bindOwn?: () => G | undefined) => {
      if (count === 0 && !held) return false;
      held = { send, gesture: kept ?? held?.gesture ?? (bindOwn ?? binder)?.() };
      return true;
    },
    {
      cancel: () => {
        held = undefined;
      },
    },
  );
  return {
    hold,
    sync(nextPending: number, nextBind?: () => G | undefined) {
      count = nextPending;
      binder = nextBind;
    },
    clear() {
      held = undefined;
    },
    flush() {
      const waiting = held;
      if (!waiting) return;
      held = undefined;
      waiting.send(waiting.gesture);
    },
  };
}

export function useSendWhenAttached<G = unknown>(
  pending: number,
  scope?: string,
  unsettled: number = pending,
  bind?: () => G | undefined,
): ((send: (gesture?: G) => void, kept?: G, bindOwn?: () => G | undefined) => boolean) & { cancel(): void } {
  const [controller] = useState(() => createSendWhenAttachedController<G>(pending, bind));
  useLayoutEffect(() => {
    controller.sync(pending, bind);
  }, [controller, pending, bind]);
  useEffect(() => {
    controller.clear();
  }, [controller, scope]);
  useEffect(() => {
    if (unsettled > 0) return;
    controller.flush();
  }, [controller, unsettled]);
  return controller.hold;
}

/// A send too large for one acpmux message waits for the originals of its images still uploading
/// (`uploading`), then goes once with them as links (promptBudget.ts `awaitsOriginals`).
/// `hold(awaits, send, kept)`: when `awaits`, holds `send` (true; a later hold replaces it); else
/// sends now (false) and drops any held one, so it never goes later with a different draft. A new
/// `scope` drops it too. `bind`, `kept`, `bindOwn`: as in useSendWhenAttached.
export function useSendWhenOriginals<G = unknown>(
  uploading: number,
  scope?: string,
  bind?: () => G | undefined,
): (awaits: boolean, send: (gesture?: G) => void, kept?: G, bindOwn?: () => G | undefined) => boolean {
  const wait = useSendWhenAttached<G>(uploading, scope, uploading, bind);
  const [hold] = useState(
    () => (awaits: boolean, send: (gesture?: G) => void, kept?: G, bindOwn?: () => G | undefined) => {
      if (awaits && wait(send, kept, bindOwn)) return true;
      wait.cancel();
      return false;
    },
  );
  return hold;
}

/// Puts `text` in place of a paste's own text in a plain text field (the New Tab prompt), so
/// lifted images never land there as base64; the prompt field handles its own paste.
function pasteTextInto(event: ClipboardEvent, text: string) {
  const target = event.target as Node | null;
  const view = target?.ownerDocument?.defaultView;
  if (!view || !(target instanceof view.HTMLTextAreaElement || target instanceof view.HTMLInputElement)) return;
  event.preventDefault();
  if (!text || target.ownerDocument.execCommand?.("insertText", false, text)) return;
  const end = target.value.length;
  target.setRangeText(text, target.selectionStart ?? end, target.selectionEnd ?? end, "end");
  target.dispatchEvent(new view.Event("input", { bubbles: true }));
}

/// Backspace with the caret at the prompt's start (`atStart`) takes back the last staged chip, as a
/// chat composer does. A held key's repeat does not, so holding Backspace to clear the prompt stops
/// at its start. Inline view only: in the strip view an attachment goes only by its ×
/// (Lucas, 2026-11-25), so callers take none back there.
export function backspacedAttachment(
  event: {
    key: string;
    repeat: boolean;
    shiftKey: boolean;
    altKey: boolean;
    metaKey: boolean;
    ctrlKey: boolean;
  },
  atStart: boolean,
  attachments: readonly ComposerAttachment[],
): ComposerAttachment | undefined {
  if (event.key !== "Backspace" || event.repeat || !atStart) return undefined;
  if (event.shiftKey || event.altKey || event.metaKey || event.ctrlKey) return undefined;
  return attachments[attachments.length - 1];
}
