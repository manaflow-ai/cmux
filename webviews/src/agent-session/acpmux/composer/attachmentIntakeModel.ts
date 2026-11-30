import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { flushSync } from "react-dom";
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
import { attachSources } from "./attachmentSources";
import { ChipRetries } from "./uploadRetry";
import { DragMemo, type DropOverlayState, HIDDEN_DROP, landDropOverlay, stepDropOverlay } from "./dropOverlayState";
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
  /// `kind`: how they came (a paste takes the selection's place; a drop or a pick replaces nothing).
  place?(chips: readonly PendingAttachment[], kind?: DroppedKind): void;
  /// The agent takes images (`promptCapabilities.image`); false refuses an image with a note.
  allowImages: boolean;
  /// Whether a paste on `target` is this composer's: undefined is not; `uploads` false keeps its
  /// files for the next prompt and uploads nothing (a chat's shell mode).
  pasteTarget(target: Node): { uploads: boolean } | undefined;
  /// The chat's host saves what the composer can't attach (cloudUploads.ts); its chip sends the path.
  upload?(files: File[], cancelled?: UploadCancelled, progress?: UploadProgressReport): Promise<UploadResult>;
  /// For a chat on this Mac: where the files of the person's drop or paste are (composer/intakeFiles.ts
  /// droppedPaths), so a folder or a file no block takes goes as a link to it, tried before `upload`.
  localPaths?(kind: DroppedKind, files: File[], gestureAt?: number): Promise<KnownPaths | undefined>;
  /// The chat column a file drag lifts the drop overlay over (composer/dropOverlayState.ts): over
  /// it a drop attaches; elsewhere in the pane the overlay only arms. Unset: the whole page.
  dropZone?(): Element | null;
  /// The box a drop lands in (the composer's card), which the drop overlay rings. While it is not
  /// shown (dropOverlayState.ts `shownForDrop`: a chat view parked under New Tab, a hidden page)
  /// this composer draws no ring and takes no drop: only the box that takes the drop lights up.
  /// Unset: the composer is always shown.
  dropTarget?(): Element | null;
  /// True while the field takes nothing (the classic New Tab page while a Cloud start from it is out,
  /// NewTabScreen `cloudStarting`): a paste or a file drop stages no attachment then.
  locked?(): boolean;
  /// Why no attachment is taken now, said to the person (a chat's Cloud start: the host carries the
  /// started chat's text, not its chips, App.tsx `cloudStarting`). Typing stays open; a paste, drop or
  /// pick of files stages nothing and the composer's note says this instead.
  refusal?(): string | undefined;
  /// The chat the composer shows. A file is the chat's it was pasted or dropped in: its placeholder
  /// shows only there, and a read that ends after the composer moved to another chat hands its
  /// chips to `elsewhere` instead of this chat's strip.
  scope?: string;
  /// Keeps chips whose read ended after the composer left `scope` for that chat (keptAttachments.ts).
  elsewhere?(scope: string, attachments: ComposerAttachment[]): void;
  /// A chat on this Mac, whose attached videos the host may read (composer/videoAttachments.ts);
  /// `localPaths` says so too. Quick Chat has no `localPaths` but is on this Mac.
  localChat?: boolean;
  /// When the composer moves to another chat: whether the files still being read move with it (a
  /// harness switch's new session carries the prompt). A chat that had no id yet always carries.
  carries?(): boolean;
  /// Overrides the fresh-chat default for a recovery that deliberately carries text only.
  suppressCarry?(from?: string, to?: string): boolean;
};

/** Append a batch while replacing the same attachment id and collapsing repeated local path links
 * (for example, highlighting the same element or dropping the same folder twice). */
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

/// A chip shown the moment a file is pasted, dropped or chosen, while the composer reads, scales or
/// saves it (intakeFiles.ts can take a large screenshot hundreds of ms): the chip it becomes, or
/// the refusal's note, takes its place. Leo 2026-10-21: "ME PASTING IT DOESN'T JUST PASTE RIGHT
/// INTO THE COMPOSER IMMEDIATELY". It spins while it loads and its × cancels it; one that could not
/// be attached stays, saying why (`failed`) (Leo, 2026-10-24: "why don't you put a
/// spinner on the attachment rather than this placeholder that doesn't do anything... I can't even
/// cancel these").
/// The `experiments.*` switch that shows a file or image icon on a chip while its path resolves.
export const ATTACHMENT_TYPE_ICONS = "attachmentTypeIcons";

export type PendingAttachment = {
  [localDraftShape]?: LocalDraftShape;
  id: string;
  name: string;
  image: boolean;
  /// The host is looking up this local gesture in its path records. No bytes are being transferred.
  /// Set only while Settings > Advanced > Experiments > Attachment Type Icons
  /// (`experiments.attachmentTypeIcons`, off by default) is on: the chip then shows a file or image
  /// icon instead of the loading mark. Off, a resolving chip keeps the loading mark.
  resolvingPath?: boolean;
  /// The browser already knows the file's byte count before the host returns its path.
  fileSize?: number;
  /// A movie (videoAttachments.ts isVideoName): its tile is the square the video's poster will
  /// fill, loading or failed, never a long strip with its name.
  video?: boolean;
  scope?: string;
  failed?: string;
  /// Streaming to the session's machine (a file of any size). A send waits for it, as for every
  /// file the person added, and the composer stays free meanwhile: a prompt never goes without
  /// the file it was sent with (Leo, 2026-11-01: "i had to retry to get it to load???").
  uploading?: boolean;
  /// How much of it reached the session's machine, 0 to 1, while it streams: its tile shows it.
  progress?: number;
  /// Made by the host for its chat (attachLater, a file on that chat's machine): it stays with that
  /// chat, never carried to another with the prompt. A send waits for it until it is made or its ×
  /// takes it out, so a prompt never goes without the recording it was sent with.
  bound?: boolean;
  /// Its upload (or the host's making of it) failed, in the host's words, and it is asked again on
  /// its own (uploadRetry.ts): it keeps loading, and a send waits for it as for any loading chip,
  /// until it is made or its × takes it out. Its tile says "Still trying to upload…" once that has
  /// lasted (lasting.ts), never with a Retry. A file the composer refused (`failed`) fails the same
  /// way again, so it is not asked again and shows only its × (Leo, 2026-11-07: "idk why we even
  /// show the retry symbol then (do we even retry?").
  retrying?: string;
  /// An image's picture from the file itself (a `data:` URL of its own bytes), shown as soon as the
  /// browser has read it, before its preview is scaled and encoded (Leo, 2026-11-07: "can't we make this all
  /// "appear" a lot faster").
  preview?: string;
  /// An image's pixel size from its file's header, read at once: its loading tile takes the shape
  /// its thumbnail will have, so the picture arriving moves nothing (Leo, 2026-11-07: "they go up top
  /// above and then they land to where they should be").
  size?: { width: number; height: number };
  /// A video's tile shape (width over height) from its file's header (composer/videoShape.ts): the
  /// loading tile is the box its chip, its poster and its sent tile keep. Unset once read, the square.
  videoShape?: number;
  /// An image or a video whose header is still being read (a few bytes): its tile is held, zero wide
  /// and unseen, so it first shows at its thumbnail's size, never a stand-in width. Only inside the
  /// drop's own frame (SHAPE_WAIT_MS), never for its picture: one whose header has not answered by
  /// then shows at the stand-in and takes its shape when it does.
  sizing?: boolean;
};

/// The style that gives a tile its image's thumbnail shape (`size`, the image's pixels; imageWork.ts
/// thumbRatio): its CSS (composerAttachments.css `[data-sized]`) holds the height and the width bounds
/// the thumbnail has, and the ratio picks the width within them, so a loading tile takes the slot its
/// thumbnail ends in.
export function imageShape(size: { width: number; height: number } | undefined): { aspectRatio: string } | undefined {
  return size?.width && size.height ? { aspectRatio: String(thumbRatio(size.width, size.height)) } : undefined;
}

/// How long a dropped or pasted image's or video's tile may be held unseen for its header, so it
/// first shows at its final shape: inside the gesture's own frame, so the chip is there in the next
/// paint whatever the file (Leo, 2026-11-18: "dragging and dropping attachments of any size should
/// never take time to load"). A file's header on disk answers in a few milliseconds.
// motion-allow: a header read deadline, not a motion
const SHAPE_WAIT_MS = 12;

/// Reads `file`'s pixel size from its header and gives it to `done` once the header answers
/// (undefined: it gave none). Its tile shows meanwhile once SHAPE_WAIT_MS pass, and takes the
/// thumbnail's shape then.
function sizeFromHeader(file: File, done: (size: { width: number; height: number } | undefined) => void) {
  void imageSize(file)
    .catch(() => undefined)
    .then((size) => done(size?.width && size.height ? { width: size.width, height: size.height } : undefined));
}

/// Past this many bytes a loading tile shows no picture of the file itself, only its preview once
/// made: its `data:` URL is a string the page holds and parses on its main thread, and three 8 MB
/// screenshots' stalled typing (agent-pane-paste-large-screenshots). A display choice only: the file
/// attaches whatever its size.
const INSTANT_PREVIEW_MAX_BYTES = 4 * 1024 * 1024;

/// Whether `file` may show its own picture on its loading tile (instantPreview): an image of its
/// own bytes, not past INSTANT_PREVIEW_MAX_BYTES.
function mayShowAtOnce(file: File | MadeFile): file is File {
  return !isMadeFile(file) && isImageFile(file) && file.size <= INSTANT_PREVIEW_MAX_BYTES;
}

/// `file`'s own picture as a `data:` URL (a cmux page's CSP allows `img-src data:`, not `blob:`),
/// encoded by the browser off the main thread (FileReader); undefined for one that is not an image,
/// past INSTANT_PREVIEW_MAX_BYTES, whose header gives no size, or whose pixels pass the limit its
/// preview is held to (imageWork.ts MAX_DECODE_PIXELS: a small file can decode to gigabytes), or that
/// cannot be read here (a test's DOM). Such a tile shows its kind's glyph until its preview is made.
export async function instantPreview(file: File | MadeFile): Promise<string | undefined> {
  if (!mayShowAtOnce(file) || typeof FileReader === "undefined") return undefined;
  const size = await imageSize(file).catch(() => undefined);
  if (!size?.width || !size.height || size.width * size.height > MAX_DECODE_PIXELS) return undefined;
  return new Promise((resolve) => {
    const reader = new FileReader();
    reader.onload = () => {
      const url = String(reader.result);
      if (!url.startsWith("data:image/")) return resolve(undefined);
      // Decoded before its tile shows, so the tile's first frame has its picture.
      void decoded(url).then(() => resolve(url));
    };
    reader.onerror = () => resolve(undefined);
    reader.readAsDataURL(file);
  });
}

/// What a try again needs of a pending chip: its file and how it came in.
/// Whether chip `chip` (an image whose original may still upload) was taken out of its chat's
/// strip, by its x or a send, so its original goes nowhere. Not when it went to another chat
/// (`stagedHere` false), the strip has not drawn it yet (`everDrawn` false), or the strip is
/// another chat's (`showing` is not the chat it was pasted in): there it is only out of view.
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

/// Reads `given` into chips (useAttachmentIntake's `attach`); `again`, a failed chip asked again.
/// The chat a gesture was made in, with its options then (upload, local paths), for a gesture read
/// after its own task: the person may have moved to another chat meanwhile.
/// `gestureAt`: when the page took the gesture (`Date.now()`), for one read later than its event.
type GestureChat = { scope: string | undefined; options: AttachmentIntakeOptions; gestureAt?: number };

type Intake = (
  given: (File | MadeFile)[],
  uploads?: boolean,
  kind?: SourceKind,
  again?: string,
  needsOriginal?: boolean,
  /// The gesture's chat, when it is read later than its own task (filesOnce).
  made?: GestureChat,
) => Promise<void>;

/// How many cancelled loading chips keep their file for an undo (`revive`).
const PARKED_MAX = 16;

/// `file`: a promise while its bytes are still being made (MadeFile). `make`: a chip the host makes
/// (attachLater), with the note its failure shows.
type PendingSource =
  | FileSource
  | { make: () => Promise<ComposerAttachment | undefined>; name: string; failure: string; stop?: () => void };

/// A file chip's source. `name` and `type` too, for a file whose bytes are still being made (a
/// promise): an undo can read it again as the MadeFile it came as (`revive`).
type FileSource = { file: File | Promise<File>; uploads: boolean; name: string; type: string };

/// A file whose bytes are still being made (pastedText.ts pastedTextFile): its tile shows at once,
/// by its name and type, and it is read once `file` settles.
export type MadeFile = { name: string; type: string; file: Promise<File> };

/// Whether `file` is a MadeFile, by its shape: a File from another window (a test's DOM, a drop
/// from a frame) is not `instanceof` this one's File.
function isMadeFile(file: File | MadeFile): file is MadeFile {
  return "file" in file && typeof (file as MadeFile).file?.then === "function";
}

/// The prompt's staged attachments: what a paste on the composer's field or a file drop anywhere on
/// the page adds (the document-level drop contract, attachments.ts), with the note a refusal leaves.
/// `attach(files, uploads, kind)` adds files another way (the + menu's chooser, which uploads like a
/// drop, or a capture). `pending`: the files still being read, shown at once (PendingAttachment).
export function useAttachmentIntake(options: AttachmentIntakeOptions) {
  const t = useT();
  const [attachments, setAttachments] = useState<ComposerAttachment[]>([]);
  const [pending, setPending] = useState<PendingAttachment[]>([]);
  /// The gestures whose files are still read for twins (attachments.ts filesOnce), each with its chat.
  const [twinReads, setTwinReads] = useState<GestureChat[]>([]);
  const twinReadsRef = useRef<GestureChat[]>([]);
  twinReadsRef.current = twinReads;
  const pendingRef = useRef<PendingAttachment[]>([]);
  pendingRef.current = pending;
  /// The files a send went ahead of (`goAhead`), by chip id: what each becomes settles its stand-in
  /// in the sent prompt (composer/sendBehind.ts) instead of a chip in the strip.
  const ahead = useRef(new Map<string, (result: BehindSendResult) => void>());
  const [attachError, setAttachError] = useState<string | undefined>();
  const [dropping, setDropping] = useState(false);
  /// The drop overlay's state (composer/DropOverlay.tsx). Kept in a ref too: a refused drag's
  /// `dropEffect` is set inside the drag event, before any render.
  const [drop, setDropState] = useState<DropOverlayState>(HIDDEN_DROP);
  const dropRef = useRef<DropOverlayState>(HIDDEN_DROP);
  const [showDrop] = useState(() => (next: DropOverlayState) => {
    if (next === dropRef.current) return;
    dropRef.current = next;
    setDropState(next);
  });
  const live = useRef({ options, t });
  live.current = { options, t };
  /// Each batch still being read, with the chat it belongs to (`scope`). A `bound` one (attachLater:
  /// a file on that chat's machine) stays with its chat when a switch carries the prompt.
  const batches = useRef(new Set<{ scope?: string; bound?: boolean }>());
  /// Each pending chip's file, for asking again; a chip cancelled by its × is gone from here, so what its
  /// read makes later is dropped.
  const sources = useRef(new Map<string, PendingSource>());
  const cancellationListeners = useRef(new Set<() => void>());
  /// `retry`, for a try again that intake starts on its own (declared below it).
  const retryRef = useRef<(id: string) => void>(() => {});
  /// The chips whose upload (or making) failed, asked again on its own (uploadRetry.ts): only while
  /// the chip is still here and its chat is the one shown, since asking through another chat's
  /// options would upload these bytes to that chat's machine. Its x, a settle or the composer going
  /// ends it.
  const [autoRetries] = useState(
    () =>
      new ChipRetries((id) => {
        const chip = pendingRef.current.find((candidate) => candidate.id === id);
        if (!chip || chip.scope !== live.current.options.scope || !sources.current.has(id)) return false;
        retryRef.current(id);
        return true;
      }),
  );
  /// Chip `id`'s upload or making failed (`why`, the host's words): it keeps loading, says why once
  /// that lasts, and is asked again on its own.
  const [retryLater] = useState(() => (id: string, why: string) => {
    setPending((chips) =>
      chips.map((chip) => (chip.id === id ? { ...chip, retrying: why, uploading: false, progress: undefined } : chip)),
    );
    autoRetries.failed(id);
  });
  /// Files of chips cancelled while still loading (their node deleted from the prompt), by id: an
  /// undo that brings the node back reads its file again under the same id (`revive`).
  const parked = useRef(new Map<string, PendingSource>());
  /// Each staged image whose original's upload failed: its file, asked again on its own while its
  /// chip is in the strip (a chip that leaves it, by its x, a send or a chat switch, takes its file
  /// with it), and why it failed (`originalFailures`, what its chip says once that lasts). This
  /// page's own state, never the chip's: a draft, a wake or another chat gets the preview back with
  /// nothing to ask again.
  const originals = useRef(new Map<string, File>());
  const [originalFailures, setOriginalFailures] = useState<Readonly<Record<string, string>>>({});
  /// The staged images whose original is still streaming to the chat's machine, by chip id: a send
  /// too large for one acpmux message waits for them, so their previews go as links to the
  /// originals instead (promptBudget.ts `awaitsOriginals`).
  const [originalUploads, setOriginalUploads] = useState<ReadonlySet<string>>(() => new Set());
  /// The staged images a send waits for whatever its size while their original uploads (a capture
  /// over the image cap: its preview is a reduced copy, the original is what the agent needs).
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
  /// The host-made chips (attachLater) whose `make` has not answered yet, each with what stops it
  /// on the host, if anything does.
  const making = useRef(new Map<string, (() => void) | undefined>());
  /// The staged chips now, for an upload to see that its chip was removed (its x, or a send).
  const stagedNow = useRef<readonly ComposerAttachment[]>([]);
  stagedNow.current = attachments;
  /// The chips a commit has drawn: one not yet drawn is not gone, only not drawn yet. Kept from the
  /// layout phase, so before that commit's passive effects (the cleanup effect below), and never from
  /// a render React threw away without committing it (an interrupted transition, a suspended one).
  const everDrawn = useRef(new Set<string>());
  useLayoutEffect(() => {
    for (const attachment of attachments) everDrawn.current.add(attachment.id);
  }, [attachments]);
  /// Each intake chip's place in paste order (its gesture, then its file), so a chip ready first
  /// still lands where it was pasted, across batches too.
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
  /// `uploads`: the person dropped, pasted or chose these, so the chat's host may save what the
  /// composer can't attach (a moved chat's machine, or this Mac for a local chat) and its chip sends
  /// the saved path (composer/intakeFiles.ts); never a capture. `kind`: the person's own drop or
  /// paste, whose files the host of a chat on this Mac knows the paths of (`localPaths`), or pick in
  /// the file input (`choose`), which the host asks only where its files came from. `again`: the
  /// failed chip whose file `given` is, read again under its id (asked again): it keeps its place in the
  /// strip and in the text, and its node there draws what the read makes.
  /// Pending image `id`'s header answered `size` (undefined: none), or SHAPE_WAIT_MS passed (no
  /// size): its tile shows, at its thumbnail's shape once it has one.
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
  /// Video `id`'s header answered `videoShape` (undefined: none, or SHAPE_WAIT_MS passed): its tile
  /// shows, square until it has a shape; the chip it already became takes the shape too (a chat on
  /// this Mac links a video before its header answers).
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
    // When the page took the gesture: the host answers its source only from a record made before
    // it (composer/attachmentSources.ts).
    const gestureAt = chat?.gestureAt ?? Date.now();
    const files = again === undefined ? given : given.slice(0, 1);
    // A pick in the file input too: a chat on this Mac links the picked files where they are, as it
    // does a Finder drop, instead of streaming a copy of each (an older host answers nothing).
    const dropped: DroppedKind | undefined = kind;
    // The chat the gesture was made in, its upload and its paths, as the gesture's own task had them.
    const current = chat?.options ?? live.current.options;
    const batch = { scope: current.scope };
    const lookup = Boolean(dropped && current.localPaths);
    const linkImages = !current.allowImages && Boolean((dropped && current.localPaths) || (uploads && current.upload));
    // In the paste's or drop's own task, so React draws them before the next frame. An image or a
    // video waits at most SHAPE_WAIT_MS for its header, inside that frame, never for its picture
    // (Leo, 2026-11-18: "dragging and dropping attachments of any size should never take time to
    // load. It should just be able to show you the thing").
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
    /// Image `index`'s own picture on its tile while the tile still loads (instantPreview).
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
    // Each tile's shape and picture fill in as they come; only the shape, and only within the frame.
    // A path-first gesture's (`lookup`) goes by its path with no picture to make; one the host has
    // no path for (a clipboard screenshot) reads its bytes and gets its picture then (needsBytes below).
    files.forEach((file, index) => {
      const { id, image, video, sizing } = shown[index]!;
      if (lookup || (!image && !video)) return;
      // timeout: a header that does not answer within the frame must not hold its tile unseen.
      const deadline = sizing ? setTimeout(() => (video ? shaped(id) : sized(id)), SHAPE_WAIT_MS) : undefined;
      // A capture the page makes (Attach Screenshot) has no bytes yet: its shape once it has.
      if (isMadeFile(file)) {
        if (image)
          void file.file.then(
            (made) => sizeFromHeader(made, (size) => sized(id, size)),
            () => {},
          );
      } else if (sizing) {
        // A video's shape from its header (videoShape.ts): the square until it answers.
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
    // This read's own source for each chip: a chip cancelled and brought back (undo, `revive`) or
    // read again (asked again) under the same id has a new one, and only the read that owns the id's
    // source now settles it, so an older read still running never takes or drops the newer one's.
    const owned = shown.map((chip, index): FileSource => {
      const file = files[index]!;
      const source = { file: isMadeFile(file) ? file.file : file, uploads, name: file.name, type: file.type };
      sources.current.set(chip.id, source);
      return source;
    });
    const owns = (index: number) => sources.current.get(shown[index]!.id) === owned[index];
    const gesture = (gestures.current += 1);
    // Paste order: a chip read again keeps the place its paste gave it.
    shown.forEach((chip, index) => {
      if (!places.current.has(chip.id)) places.current.set(chip.id, gesture * 100_000 + index);
      if (needs) needsOriginal.current.add(chip.id);
    });
    batches.current.add(batch);
    // A chip read again is the same chip loading again, in one render: never gone for a frame, so
    // the text's node of it stays (inlineAttachments.tsx).
    if (again !== undefined)
      setPending((chips) =>
        chips.some((chip) => chip.id === again)
          ? chips.map((chip) =>
              // Still the failure being asked again: its tile's "Still trying" stays through the try.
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
    // The app each file came from: one the page made knows it (a capture cmux took); the host says
    // the rest for the person's drop, paste or pick in the file input (composer/attachmentSources.ts,
    // which answers within its deadline). A chip never waits for that answer: it goes in the moment
    // it is ready, with the source known by then, and a later answer is added to it where it is
    // staged in this chat's strip. A source is a label only, so a ready file never holds a send for
    // it. One whose source nobody knows has none.
    const fileSource: (AttachmentSource | undefined)[] = files.map((file) =>
      isMadeFile(file) ? undefined : sourceOfFile(file),
    );
    const asked = kind
      ? files.flatMap((file, index) => (isMadeFile(file) || fileSource[index] ? [] : [{ file, index }]))
      : [];
    if (asked.length > 0)
      void attachSources(
        kind!,
        asked.map(({ file }) => file),
        undefined,
        gestureAt,
      ).then((sources) => {
        const late = new Map<string, AttachmentSource>();
        sources.forEach((source, at) => {
          if (!source) return;
          const { file, index } = asked[at]!;
          fileSource[index] = source;
          // A failed chip asked again reads this same file again: it keeps the answer.
          withSource(file, source);
          // A chip already staged here before the answer gets it now.
          const id = made[index];
          if (id && staged.has(id)) late.set(id, source);
        });
        if (late.size > 0)
          setAttachments((chips) =>
            chips.map((chip) => {
              const source = late.get(chip.id);
              return source && !chip.source ? { ...chip, source } : chip;
            }),
          );
      });
    const sourced = (index: number, attachment: ComposerAttachment): ComposerAttachment => {
      const source = fileSource[index];
      return source && !attachment.source ? { ...attachment, source } : attachment;
    };
    /// The chips this batch put in this chat's strip (not handed to another chat).
    const staged = new Set<string>();
    const marked = new Set<number>();
    // Each file's placeholder goes in the same render as what it became, the moment it is ready.
    const settle = (index: number) => {
      const id = shown[index]!.id;
      if (!owns(index)) return false;
      sources.current.delete(id);
      autoRetries.end(id);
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
      // In paste order, whichever file was ready first: before the first staged chip pasted after it.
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
      // A file the prompt already went with: the prompt's row fails with its words (no tile is left
      // here to show it on).
      const behind = ahead.current.get(id);
      if (behind) {
        ahead.current.delete(id);
        settle(index);
        behind({ error: failed });
        return;
      }
      // An upload that failed (its host's words, never a file the composer refused) is asked again
      // on its own, for as long as its chip is here (uploadRetry.ts): it keeps loading meanwhile.
      // One the host refused outright (`final`: the app could not save it, a full disk) is asked
      // again too, more slowly as the backoff grows: the disk may be freed, and its tile says why.
      if (uploads && "text" in error) {
        retryLater(id, failed);
        return;
      }
      // Refused here (a read again included): asking again would fail the same way.
      autoRetries.end(id);
      setPending((chips) =>
        chips.map((chip) =>
          chip.id === id ? { ...chip, failed, retrying: undefined, uploading: false, progress: undefined } : chip,
        ),
      );
    };
    try {
      // A file still being made (a huge paste's text, made a slice per task) is awaited here, after
      // its tile drew.
      const settled = files.every((file): file is File => !isMadeFile(file))
        ? files
        : await Promise.all(files.map((file) => (isMadeFile(file) ? file.file : file)));
      // The bytes are made: a try again reads these, never the promise again.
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
          // A file not yet a chip: its tile's x. One already a chip (an image whose original still
          // uploads): the chip is gone from the strip (its x, or it was sent), so its original
          // would go nowhere.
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
          duplicate: settle,
          needsBytes: (indices) => {
            const ids = new Set(indices.filter(owns).map((index) => shown[index]!.id));
            setPending((chips) => chips.map((chip) => (ids.has(chip.id) ? { ...chip, resolvingPath: false } : chip)));
            // No path: the bytes become its preview, so its own picture shows meanwhile, as an
            // upload's does (Leo, 2026-11-07: "can't we make this all "appear" a lot faster").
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
          // The preview still sends; its original is saved again on its own (`originalMissed`).
          originalFailed: (index, error) => {
            const id = made[index];
            if (id) originalUpload(id, false);
            // Only in the chat shown: a chip in another chat's kept draft comes back unmarked.
            if (!id || !staged.has(id) || batch.scope !== live.current.options.scope) return;
            originals.current.set(id, settled[index]!);
            originalMissed(id, intakeErrorText(error, live.current.t));
          },
        },
      );
    } finally {
      batches.current.delete(batch);
      for (const id of made) if (id) originalUpload(id, false);
      // A file intake said nothing of (it threw) is not left loading.
      shown.forEach((chip, index) => {
        if (owns(index) && !marked.has(index)) failed(index, { name: chip.name, reason: "unsupported" });
      });
    }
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
  /// A chip the host makes from something of its own (a long dictation recording it sends to the
  /// chat's machine): its tile shows at once, drawn before this returns so a send made in the same
  /// task (dictation's auto-send) waits for it, as for a file still being read. `make` answers the
  /// chip, or undefined (or throws) and the tile keeps loading while `make` is run again on its own
  /// (uploadRetry.ts), saying `failure` once that lasts. A send keeps waiting through a failure
  /// (`bound`): it goes with the chip once it is made, or without it once its × drops it. Its × runs `stop` (the host stops sending) and drops
  /// whatever `make` answers later, as does the composer going away while `make` still runs.
  /// The tile goes in at the caret, as a paste's does, and the chip `make` answers takes its id there:
  /// it never waits in the strip above the text and then jumps into it (Leo, 2026-11-09: "the
  /// attachments preview going into the top area of hte composer and THEN to where they shuld be").
  /// `again`: a try again's, the failed tile made again where it is.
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
        // Its node goes in at the caret in the same commit that first draws its tile: placed after
        // that commit, the inline view's strip drew the tile for one frame before its node was in
        // the text (composer-paste-instant.test.tsx, a recording the host makes).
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
            // Not made: asked again on its own (uploadRetry.ts), its tile still loading.
            if (!made) return retryLater(chip.id, failure);
            autoRetries.end(chip.id);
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
  // The composer goes away: a host-made chip still being made has nowhere to land, so it stops,
  // and whatever its `make` answers later is dropped (its source goes too).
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
  /// A pending chip's ×: it goes, and whatever its read makes later is dropped; a chip the host
  /// is making (attachLater) is stopped there too. A file's source is kept a while for an undo
  /// that brings its node back (`revive`).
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
    autoRetries.end(id);
    for (const changed of cancellationListeners.current) changed();
    setPending((chips) => chips.filter((chip) => chip.id !== id));
  });
  /// The person sends while files they dropped, pasted or picked are still attaching (their path
  /// still asked of the host, or their bytes still streaming to the chat's machine): the send goes
  /// now, never held (Leo, 2026-11-17: "I DRAG AND DROP IT IN WTF ARE YOU FUCKING ENCODING"). Each
  /// such file leaves the strip as a stand-in chip that goes with the prompt (composer/sendBehind.ts)
  /// and settles when the file is its chip; its read or upload goes on behind the sent prompt.
  /// Answers the stand-ins, or undefined when the send must still wait: an image (its preview is
  /// what goes), a chip the host makes (`bound`), a failed one, or a gesture's files still sorted.
  const [goAhead] = useState(() => (): ComposerAttachment[] | undefined => {
    const scope = live.current.options.scope;
    const here = pendingRef.current.filter((chip) => chip.scope === scope);
    if (!here.length || twinReadsRef.current.some((read) => read.scope === scope)) return undefined;
    const files = here.map((chip) => {
      const source = sources.current.get(chip.id);
      // A file whose bytes are still being made (a huge paste's text) is not one yet.
      // One the chat's host may not take (`uploads` false) could only be refused: the send waits as before.
      const file = source && "file" in source && source.uploads && !("then" in source.file) ? source.file : undefined;
      return chip.image || chip.failed || chip.bound || chip.retrying || !file ? undefined : { chip, file };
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
    const gone = new Set(standIns.map((chip) => chip.id));
    pendingRef.current = pendingRef.current.filter((chip) => !gone.has(chip.id));
    setPending((chips) => chips.filter((chip) => !gone.has(chip.id)));
    return standIns;
  });
  /// A cancelled loading chip's node came back (undo): its file is read again under its id, so the
  /// node draws it loading and then what the read makes. A file whose bytes were still being made
  /// goes as the MadeFile it came as, read once they are. False when its file is not kept.
  const [revive] = useState(() => (id: string): boolean => {
    const source = parked.current.get(id);
    if (!source || "make" in source) return false;
    parked.current.delete(id);
    const { file, name, type } = source;
    void intake(["then" in file ? { name, type, file } : file], source.uploads, undefined, id);
    return true;
  });
  /// `retryOriginal`, for the asks below (declared after them).
  const retryOriginalRef = useRef<(id: string) => Promise<void>>(async () => {});
  /// The originals asked again on their own (uploadRetry.ts), in the chat that shows them: a chip
  /// that leaves the strip takes its file with it, so there is nothing left to ask, and one not in
  /// the strip now (another chat's drafts swapped in) is not asked through this chat's upload.
  const [originalRetries] = useState(
    () =>
      new ChipRetries((id) => {
        if (!originals.current.has(id) || !stagedNow.current.some((chip) => chip.id === id)) return false;
        void retryOriginalRef.current(id);
        return true;
      }),
  );
  /// The original of staged image `id` was not saved (`failed`, why): it is saved again on its own,
  /// local chat or not (a prompt too large for one message goes with links to the originals only
  /// once they are saved, promptBudget.ts), and its chip says why once that lasts, with no Retry.
  const [originalMissed] = useState(() => (id: string, failed: string) => {
    setOriginalFailures((now) => (now[id] === failed ? now : { ...now, [id]: failed }));
    originalRetries.failed(id);
  });
  /// A staged image's original saved again: it uploads again, its preview staying staged. Its
  /// failure stays meanwhile (the chip keeps saying it once it lasted) and goes once it is saved.
  const [retryOriginal] = useState(() => async (id: string) => {
    const file = originals.current.get(id);
    const upload = live.current.options.upload;
    if (!file || !upload) return originalRetries.end(id);
    originals.current.delete(id);
    // Out of the strip meanwhile (sent, removed, or the composer moved to another chat): the upload
    // stops, silently.
    const gone = () => !stagedNow.current.some((chip) => chip.id === id);
    originalUpload(id, true);
    const sent = await upload([file], gone)
      .catch((failure: unknown): UploadResult => ({
        error: failure instanceof Error ? failure.message : String(failure),
      }))
      .finally(() => originalUpload(id, false));
    const path = sent && "paths" in sent ? sent.paths[0] : undefined;
    if (gone()) return originalRetries.end(id);
    if (path) {
      originalRetries.end(id);
      setOriginalFailures((now) => {
        if (!(id in now)) return now;
        const { [id]: _, ...rest } = now;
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
  retryOriginalRef.current = retryOriginal;
  /// An image no longer in the strip has nothing to ask again: its original's file and failure go. Only one
  /// a commit drew (`everDrawn`): this effect runs after its commit's paint, and an original that
  /// failed in between belongs to a chip whose staging no commit has drawn yet, which is not gone
  /// (the same race as inlineAttachments.tsx `drawnLoading`).
  useEffect(() => {
    const left = [...originals.current.keys()].filter(
      (id) => everDrawn.current.has(id) && !attachments.some((chip) => chip.id === id),
    );
    for (const id of left) {
      originals.current.delete(id);
      originalRetries.end(id);
    }
    if (left.length)
      setOriginalFailures((now) => Object.fromEntries(Object.entries(now).filter(([id]) => !left.includes(id))));
  }, [attachments, originalRetries]);
  /// A failed chip asked again (uploadRetry.ts): its file is read again (and uploaded again when it
  /// was) as the same chip, where it was: a retry read as a new paste went in at the caret, or
  /// nowhere (review of #26545). A staged image's: its original is uploaded again.
  const [retry] = useState(() => (id: string) => {
    if (originals.current.has(id)) return void retryOriginal(id);
    const source = sources.current.get(id);
    if (source && "make" in source) {
      attachLater(source.name, source.make, source.failure, source.stop, id);
      return;
    }
    const file = source?.file;
    // A file whose bytes were never made (making them failed) has nothing to retry.
    if (!source || !file || "then" in file) return;
    // Without the paste's kind: the host's record of where its files are was for that gesture only.
    void intake([file], source.uploads, undefined, id);
  });
  retryRef.current = retry;
  // The pane showing again asks each failing chip at once; a hidden pane asks nothing (autoRetry.ts).
  // A try again still waiting (its timer) goes with the composer.
  useEffect(() => {
    const wake = () => {
      autoRetries.wake();
      originalRetries.wake();
    };
    document.addEventListener("visibilitychange", wake);
    return () => {
      document.removeEventListener("visibilitychange", wake);
      autoRetries.dispose();
      originalRetries.dispose();
    };
  }, [autoRetries, originalRetries]);
  // Back in the chat a failing chip belongs to: it asks at once, not after the backoff it grew while
  // another chat was shown.
  useEffect(() => {
    autoRetries.wake();
  }, [scope, autoRetries]);
  useEffect(() => {
    // One set of bytes is one chip (attachments.ts filesOnce).
    // While its twins are read (at most a frame) the gesture holds a send, and its chips go to the
    // chat it was made in, as they would have from its own task.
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
      const owned = live.current.options.pasteTarget(event.target as Node);
      if (!owned) return;
      const pasted = filesFrom(event.clipboardData);
      // An image copied as HTML only (from a page or the transcript) or as `![…](data:…)` text (a
      // prompt copied from a bubble) comes in as a chip too; its text still goes into the field (a
      // textarea's own paste, the prompt's handler), without the images.
      const other = pasted.length ? undefined : pastedImageFiles(event.clipboardData);
      const files = other ? other.files : pasted;
      if (!other) event.preventDefault();
      if (files.length) attachOnce(files, owned.uploads, "paste");
      if (other?.text !== undefined) pasteTextInto(event, other.text);
    };
    // This composer's box is not on screen (a parked chat view): another composer takes the drag.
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
  const shown = pending.filter((chip) => chip.scope === scope);
  /// The chips a send waits for. One still reading, one streaming to the session's machine and
  /// one whose upload failed (asked again on its own until it is made or its x takes it out) all hold the send,
  /// so a prompt never goes without a file the person added. Before, a send made while a pasted
  /// video uploaded went at once without it (Leo, 2026-11-01: "oh i guess mp4 couldnt get sent").
  /// A file the composer refused (no images here, one that would not decode) holds none: asking
  /// again could never make it.
  const loading = shown.filter((chip) => !chip.failed).length + twinReads.filter((read) => read.scope === scope).length;
  /// The same chips (useSendWhenAttached's `unsettled`).
  const unsettled = loading;
  /// The video chips whose poster and frames the host still reads, for a chat on this Mac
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
    /// Asks a failed chip again at once (its upload, its making, its original): the composer asks on
    /// its own (uploadRetry.ts); a test or a caller that knows the cause cleared may ask sooner.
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

/// A prompt sent while its files are still being read (`pending`) is held and goes, once, when the
/// last of them is a chip, so it never leaves without them. `hold(send)` holds it when there are
/// pending files (true; a later hold replaces it) and does nothing otherwise (false). `send` runs
/// after the render that has the chips, so it must read the composer's state then (a ref). A new
/// `scope` (the composer moved to another chat) drops a held prompt: it never goes to another chat.
///
/// `unsettled` (default `pending`) is what a held send waits for once it holds. The composer counts
/// files streaming to the session's machine and failed uploads in both, so a send waits for every
/// file the person added (or its x lets it go without it). While one waits, a later send replaces it.
///
/// `bind`: binds the person's key press or click to the send the moment it is held, and the held
/// send gets that gesture (`send(gesture)`). The host keeps one grant per key press or click, and
/// a pasted file's upload begins only after the host answered where the paste's files are, so its
/// `chat.upload.begin` spent the Enter that a send bound only once the chip was ready (Leo,
/// 2026-11-06, "Not sent: it needs your own key press or click."). `hold(send, kept)`: a send that
/// already has its gesture (one an earlier hold bound) keeps it and binds none. A later hold keeps
/// the gesture the held one bound: one send, one gesture. `hold(send, kept, bindOwn)`: a send whose
/// gesture binds otherwise (`/side`'s, bound to no chat yet) binds with `bindOwn` instead.
export function useSendWhenAttached<G = unknown>(
  pending: number,
  scope?: string,
  unsettled: number = pending,
  bind?: () => G | undefined,
): ((send: (gesture?: G) => void, kept?: G, bindOwn?: () => G | undefined) => boolean) & { cancel(): void } {
  const held = useRef<{ send: (gesture?: G) => void; gesture: G | undefined } | undefined>(undefined);
  const count = useRef(pending);
  count.current = pending;
  const binder = useRef(bind);
  binder.current = bind;
  useEffect(() => {
    held.current = undefined;
  }, [scope]);
  useEffect(() => {
    const waiting = held.current;
    if (unsettled > 0 || !waiting) return;
    held.current = undefined;
    waiting.send(waiting.gesture);
  }, [unsettled]);
  const [hold] = useState(() =>
    Object.assign(
      (send: (gesture?: G) => void, kept?: G, bindOwn?: () => G | undefined) => {
        if (count.current === 0 && !held.current) return false;
        held.current = { send, gesture: kept ?? held.current?.gesture ?? (bindOwn ?? binder.current)?.() };
        return true;
      },
      {
        cancel: () => {
          held.current = undefined;
        },
      },
    ),
  );
  return hold;
}

/// A send too large for one acpmux message waits for the originals of its images still uploading
/// (`uploading` of them), then goes once, with them as links (promptBudget.ts `awaitsOriginals`).
/// `hold(awaits, send, kept)`: when `awaits`, holds `send` (true; a later hold replaces it);
/// otherwise the send goes now (false) and any held one is dropped, so it never goes later on its
/// own with whatever draft the composer has then. A new `scope` drops it too. `bind`, `kept` and
/// `bindOwn`: the held send's gesture, as useSendWhenAttached binds it.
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

/// Puts `text` in place of a paste's own text in a plain text field (the New Tab prompt), so the
/// images lifted out of it never land there as base64; the prompt field takes its paste itself.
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

/// Backspace with the caret at the prompt's start (`atStart`: nothing for the key to delete or
/// lift there) takes back the last staged chip, as a chat composer's Backspace does, so a pasted
/// image goes without reaching for its ×. A held key's repeat does not: holding Backspace to
/// clear the prompt stops at its start. The inline view's only: in the strip view (the default) an
/// attachment goes only by its × (Lucas, 2026-11-25), so the callers take none back there.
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
