// A dropped file is read by the session's own tools through its path, never copied into the
// prompt. Files without a usable path retain their existing preview and upload transport.
import {
  isImageFile,
  linkAttachment,
  linkItems,
  readAttachment,
  savedAttachment,
  type AttachmentError,
  type ComposerAttachment,
  type DroppedKind,
  type LinkItem,
  type KnownPaths,
  filesOnce,
} from "../attachments";
import { localImagePreview, previewForFile } from "./imagePool";
import { linkedImagePath } from "../conversation/userBubbleModel";
import { isVideoName } from "./videoAttachments";
import { videoShapeOf } from "./videoShape";
import type { UploadCancelled, UploadProgressReport, UploadResult } from "../cloudUploads";

export type IntakeOptions = {
  allowImages: boolean;
  /// The host knows a local drop's paths, matched by position. Never used for another machine.
  localPaths?(files: File[]): Promise<KnownPaths | undefined>;
  /// A drop or paste may expose a clipboard image twice. Each explicit file pick is kept.
  deduplicateImages?: boolean;
  /// Session storage owns transport limits and chunking; intake imposes no file or batch cap.
  upload?(files: File[], cancelled?: UploadCancelled, progress?: UploadProgressReport): Promise<UploadResult>;
  /// Whether the person cancelled file `index` (its tile's ×): it is left out of the upload.
  cancelled?: UploadCancelled;
};

/// `final`: the host refused the upload outright (it is still asked again on its own, slowly:
/// uploadRetry.ts).
export type IntakeError = AttachmentError | { text: string; final?: boolean };

/// What happens to each file of a batch, by its index, the moment it happens: a chip never waits
/// on the rest of its batch (Leo, 2026-10-24: "the attachments, they freeze").
export type IntakeEvents = {
  /// File `index` is this chip now.
  ready?(index: number, attachment: ComposerAttachment): void;
  /// The local path lookup missed these files. Their chips now show byte preparation or transfer.
  needsBytes?(indices: number[]): void;
  /// Another chip already represents this file.
  duplicate?(index: number): void;
  /// File `index` could not be attached, and why.
  failed?(index: number, error: IntakeError): void;
  /// File `index` is streaming to the session's machine (a send still waits for it).
  uploading?(index: number): void;
  /// How much of file `index` reached the session's machine, 0 to 1.
  progress?(index: number, done: number): void;
  /// Image `index`, already a chip, has its original saved at `path` (the agent reads it there).
  original?(index: number, path: string, name: string): void;
  /// Image `index`, already a chip, could not have its original saved, and why: the chip still
  /// sends its preview. Never for an original whose chip was sent or removed (`cancelled`).
  originalFailed?(index: number, error: IntakeError): void;
};

/// How long the host may take to say where a drop's or paste's files are (`chat.attach.dropped`
/// answers from memory; a native drop's come pushed with it, composer/dropPush.ts): past it the files
/// go as if it did not know, never held.
export const LOCAL_PATHS_DEADLINE_MS = 1500;

const SWALLOW = () => undefined;
const RETURN_TRUE = () => true;
const RETURN_FALSE = () => false;
const NOOP = () => {};
const EMPTY_EVENTS: IntakeEvents = {};

/// `promise`, or undefined once `ms` pass without it settling.
export function settleWithin<T>(promise: Promise<T>, ms: number): Promise<T | undefined> {
  return new Promise((resolve) => {
    const timer = setTimeout(() => resolve(undefined), ms);
    promise.then(
      (value) => {
        clearTimeout(timer);
        resolve(value);
      },
      () => {
        clearTimeout(timer);
        resolve(undefined);
      },
    );
  });
}

export async function intakeFiles(
  files: File[],
  options: IntakeOptions,
  events: IntakeEvents = EMPTY_EVENTS,
): Promise<{ attachments: ComposerAttachment[]; error?: IntakeError }> {
  const items = options.localPaths ? await settleWithin(options.localPaths(files), LOCAL_PATHS_DEADLINE_MS) : undefined;
  const known = items && items.length !== files.length ? alignPaths(files, items) : items;
  const images: (ComposerAttachment | undefined)[] = [];
  const links: ComposerAttachment[] = [];
  let error: IntakeError | undefined;
  const fail = (index: number, reason: IntakeError) => {
    if (error === undefined) error = reason;
    events.failed?.(index, reason);
  };
  const link = (index: number, chip: ComposerAttachment) => {
    links[index] = chip;
    events.ready?.(index, chip);
  };
  // Publish native links before reading anything, even when siblings have only clipboard bytes.
  let imagePaths: Set<string> | undefined;
  const missing: number[] = [];
  let linkedCount = 0;
  for (let index = 0; index < files.length; index += 1) {
    const file = files[index]!;
    const path = known?.[index];
    if (path) {
      if (options.deduplicateImages && !path.folder && isImageFile(file)) {
        if (imagePaths?.has(path.path)) {
          events.duplicate?.(index);
          continue;
        }
        if (!imagePaths) imagePaths = new Set();
        imagePaths.add(path.path);
      }
      const chip: ComposerAttachment = {
        ...linkAttachment(path.path, path.folder),
        mimeType: file.type || "application/octet-stream",
        size: file.size,
      };
      if (!path.folder && linkedImagePath({ path: path.path, mimeType: file.type }))
        chip[localImagePreview] = previewForFile(file);
      link(index, chip);
      linkedCount += 1;
    } else missing.push(index);
  }
  // Clipboard tools may hand the browser two copies of a screenshot. Distinct native paths
  // identify distinct files even when the contents match.
  if (missing.length === 0) {
    if (linkedCount === files.length) return { attachments: links };
    const dense: ComposerAttachment[] = [];
    for (let i = 0; i < links.length; i += 1) if (links[i]) dense.push(links[i]!);
    return { attachments: dense };
  }
  if (options.localPaths) events.needsBytes?.(missing);
  let pathless: File[];
  if (missing.length === files.length) {
    pathless = files;
  } else {
    pathless = [];
    for (let i = 0; i < missing.length; i += 1) pathless.push(files[missing[i]!]!);
  }
  const unique = options.deduplicateImages ? filesOnce(pathless) : pathless;
  const kept = Array.isArray(unique) ? unique : await unique;
  let next = 0;
  const skip: boolean[] = [];
  for (let index = 0; index < files.length; index += 1) {
    if (known?.[index]) {
      skip.push(true);
    } else if (kept[next] === files[index]) {
      next += 1;
      skip.push(false);
    } else {
      events.duplicate?.(index);
      skip.push(true);
    }
  }
  const prepared = files.map(async (file, index) => {
    if (skip[index]) return { image: undefined, result: undefined, videoShape: undefined };
    const videoShape = isVideoName(file.name) ? ((await videoShapeOf(file)) ?? 1) : undefined;
    const result = isImageFile(file) ? await readAttachment(file, options.allowImages).catch(SWALLOW) : undefined;
    const image = result && !("reason" in result) ? result : undefined;
    if (image) {
      images[index] = image;
      events.ready?.(index, image);
    }
    return videoShape ? { result, image, videoShape } : { result, image };
  });
  /// What each file becomes once its own preview is made (a link, or its failure): never awaited
  /// before the batch's upload starts.
  const outcomes: Promise<void>[] = [];
  const once = (index: number, then: (made: Awaited<(typeof prepared)[number]>) => void) =>
    outcomes.push(prepared[index]!.then(then));
  const entries = await Promise.all(
    files.map(async (file, index) => {
      if (skip[index]) return;
      if (options.upload) {
        // WebKit exposes folders as unreadable zero-byte Files. Do not let one prevent real files
        // in the batch from uploading. Files with bytes are left unread here for the streaming host.
        if (file.size === 0 && !(await file.arrayBuffer().then(RETURN_TRUE, RETURN_FALSE))) {
          once(index, ({ image }) => {
            if (!image) fail(index, { name: file.name, reason: "unsupported" });
          });
          return;
        }
        return { index, file };
      } else {
        once(index, ({ result, image }) => {
          if (!image)
            fail(index, { name: file.name, reason: result && "reason" in result ? result.reason : "unsupported" });
        });
      }
    }),
  );
  // One upload for the batch, in the order the files came (the host's batch token covers them),
  // without the files cancelled meanwhile.
  const waiting = entries.filter(
    (entry): entry is { index: number; file: File } => entry !== undefined && !options.cancelled?.(entry.index),
  );
  if (waiting.length) {
    let sending = true;
    // An image's tile holds a send until its preview is made; a file's (or an image that made none)
    // streams from then on.
    for (const { index, file } of waiting) {
      if (isImageFile(file)) {
        void prepared[index]!.then(() => {
          if (sending) events.uploading?.(index);
        });
      } else {
        events.uploading?.(index);
      }
    }
    const cancelled: UploadCancelled = Object.assign((at: number) => options.cancelled?.(waiting[at]!.index) ?? false, {
      subscribe: (at: number, changed: () => void) =>
        options.cancelled?.subscribe?.(waiting[at]!.index, changed) ?? NOOP,
    });
    const uploads: File[] = [];
    for (let i = 0; i < waiting.length; i += 1) uploads.push(waiting[i]!.file);
    const sent = await options
      .upload?.(uploads, cancelled, (at, done) => {
        const entry = waiting[at];
        if (entry && sending) events.progress?.(entry.index, done);
      })
      .catch((failure: unknown): UploadResult => ({
        error: failure instanceof Error ? failure.message : String(failure),
      }));
    sending = false;
    // Each file is its chip (or its image's original) on its own, never after a sibling's preview.
    await Promise.all(
      waiting.map(async ({ index, file }, at) => {
        const { image, videoShape } = await prepared[index]!;
        // A later file may fail after earlier files finished. Keep every returned path, even when
        // the batch also carries an error, so completed uploads remain attachable and only the
        // failed/unattempted chips are asked again (uploadRetry.ts).
        const path = sent && "paths" in sent ? sent.paths[at] : undefined;
        if (path && image) {
          image.originalPath = path;
          image.originalName = file.name;
          events.original?.(index, path, file.name);
        } else if (path) {
          const chip: ComposerAttachment = {
            ...savedAttachment(path, file.name),
            mimeType: file.type || "application/octet-stream",
            size: file.size,
          };
          if (videoShape) chip.videoShape = videoShape;
          link(index, chip);
        } else if (!options.cancelled?.(index)) {
          const reason: IntakeError =
            sent && "error" in sent
              ? { text: sent.error, final: sent.final }
              : { name: file.name, reason: "unsupported" };
          if (image) events.originalFailed?.(index, reason);
          else fail(index, reason);
        }
      }),
    );
  }
  await Promise.all([...prepared, ...outcomes]);
  const attachments: ComposerAttachment[] = [];
  for (let i = 0; i < images.length; i += 1) if (images[i]) attachments.push(images[i]!);
  for (let i = 0; i < links.length; i += 1) if (links[i]) attachments.push(links[i]!);
  return error ? { attachments, error } : { attachments };
}

/// The host's record of where the files of the person's last `kind` (a drop on the page or a paste)
/// are (`chat.attach.dropped`), for `files`: their items in order, undefined when the host does not
/// know them (another batch, a chat not on this Mac, an older host).
export async function droppedPaths(
  kind: DroppedKind,
  files: File[],
  call: (method: string, params: Record<string, unknown>) => Promise<unknown>,
  /// When the page took the gesture (`Date.now()`): the host answers from that gesture's own record,
  /// never a later one's with the same names (two fast pastes of screenshots).
  gestureAt?: number,
): Promise<KnownPaths | undefined> {
  try {
    const names: string[] = [];
    for (let i = 0; i < files.length; i += 1) names.push(files[i]!.name);
    const reply = await call(
      "chat.attach.dropped",
      gestureAt === undefined ? { kind, names } : { kind, names, gestureAt },
    );
    const items = linkItems(reply);
    if (items.length === 0) return undefined;
    const paths = alignPaths(files, items) as KnownPaths;
    const dropId = (reply as { dropId?: unknown } | null | undefined)?.dropId;
    if (typeof dropId === "string" && dropId) Object.defineProperty(paths, "dropId", { value: dropId });
    return paths;
  } catch {
    return undefined;
  }
}

/// The host's `items` for `files`, by index. The host answers in the order of their names, so an
/// answer with one item per file is used as it is. Any other answer keeps each path whose last
/// component names one of the files (a folder's too, which WebKit names `<name>.zip`), and only the
/// rest go without one: a mismatch never drops the paths the host did give. It is logged, with
/// counts only (the names are the person's files).
function normalizeNfcFast(text: string): string {
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    if (text.charCodeAt(i) >= 128) return text.normalize("NFC");
  }
  return text;
}

function lastPathName(path: string): string {
  let end = path.length;
  while (end > 0 && path.charCodeAt(end - 1) === 47 /* / */) end -= 1;
  if (end === 0) return "";
  const slash = path.lastIndexOf("/", end - 1);
  const start = slash + 1;
  return normalizeNfcFast(start === 0 && end === path.length ? path : path.slice(start, end));
}

function hasZipSuffix(name: string): boolean {
  const len = name.length;
  return (
    len >= 4 &&
    name.charCodeAt(len - 4) === 46 /* . */ &&
    name.charCodeAt(len - 3) === 122 /* z */ &&
    name.charCodeAt(len - 2) === 105 /* i */ &&
    name.charCodeAt(len - 1) === 112 /* p */
  );
}

type PathQueue = { indices: number[]; head: number };

function nextQueueIndex(entry: number | PathQueue | undefined): number {
  if (entry === undefined) return -1;
  if (typeof entry === "number") return entry;
  return entry.head < entry.indices.length ? entry.indices[entry.head]! : -1;
}

export function alignPaths(files: readonly File[], items: readonly (LinkItem | undefined)[]): KnownPaths {
  if (items.length === files.length) return items;
  const byName = new Map<string, number | PathQueue>();
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i];
    if (!item) continue;
    const key = lastPathName(item.path);
    const existing = byName.get(key);
    if (existing === undefined) byName.set(key, i);
    else if (typeof existing === "number") byName.set(key, { indices: [existing, i], head: 0 });
    else existing.indices.push(i);
  }
  const aligned: (LinkItem | undefined)[] = [];
  let kept = 0;
  for (let i = 0; i < files.length; i += 1) {
    const asked = normalizeNfcFast(files[i]!.name);
    const exactEntry = byName.get(asked);
    const exactIdx = nextQueueIndex(exactEntry);
    const zipKey = hasZipSuffix(asked) ? asked.slice(0, asked.length - 4) : "";
    const zipEntry = zipKey ? byName.get(zipKey) : undefined;
    const zipIdx = nextQueueIndex(zipEntry);
    let chosen: LinkItem | undefined;
    if (exactIdx >= 0 && (zipIdx < 0 || exactIdx < zipIdx)) {
      chosen = items[exactIdx];
      if (typeof exactEntry === "number") byName.delete(asked);
      else exactEntry!.head += 1;
      kept += 1;
    } else if (zipIdx >= 0) {
      chosen = items[zipIdx];
      if (typeof zipEntry === "number") byName.delete(zipKey);
      else zipEntry!.head += 1;
      kept += 1;
    }
    aligned.push(chosen);
  }
  console.warn(`agent pane: the host gave ${items.length} paths for ${files.length} files; kept ${kept} by name`);
  return aligned;
}

/// Whether the page's file `name` is the file or folder at `path` (as AgentPaneDroppedPaths.named).
export function namesFile(path: string, name: string): boolean {
  const last = lastPathName(path);
  const asked = normalizeNfcFast(name);
  if (asked === last) return true;
  return asked.length === last.length + 4 && hasZipSuffix(asked) && asked.startsWith(last);
}
