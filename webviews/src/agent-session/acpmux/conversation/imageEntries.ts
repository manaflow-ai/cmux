// Sent and inline chat image cache: preserves measured/header sizes (LRU) so frames never snap,
// reuses decoded sent image entries across remounts without placeholders, and fades in once only.

import { useEffect, useLayoutEffect, useReducer, useRef, useState } from "react";
import type { ComposerAttachment } from "../attachments";
import { localImagePreview } from "../composer/imagePool";
import { registerHiddenCacheTrimmer } from "./hiddenStringCache";
import { dataUrlSha256 } from "./sha256";
import { withAttachmentRetries } from "../../../pages/shared/attachmentRetry";

export type ImageSize = { width: number; height: number };
/// A sent image ready to draw: its data URL, its natural size when known, and whether the engine
/// decoded it ahead. The element that decoded it is not held: up to 128 decoded screenshots would
/// pin gigabytes, and the engine's own image cache serves the same src string again.
export type ImageEntry = { src: string; size?: ImageSize; decoded?: boolean; thumbnail?: boolean };

/// Sent images by acpmux id, most recently drawn last, within a count and a total data URL length.
const MAX_ENTRIES = 128;
const MAX_CHARS = 48_000_000;
/// Hidden-tab budget for sent image data URLs (matches `replyImageModel.ts`); measured `sizes` stay
/// warm so returning to the tab never shifts layout while shedding up to ~46 MB of base64 strings.
export const HIDDEN_SENT_IMAGE_MAX_ENTRIES = 8;
export const HIDDEN_SENT_IMAGE_MAX_CHARS = 2_000_000;
const entries = new Map<string, ImageEntry>();
let entryChars = 0;

/// Evicts oldest cached sent-image data URLs past the hidden budget while preserving `sizes` and `drawn`.
export function trimSentImageCacheForHidden(
  maxEntries = HIDDEN_SENT_IMAGE_MAX_ENTRIES,
  maxChars = HIDDEN_SENT_IMAGE_MAX_CHARS,
): number {
  let evicted = 0;
  while (entries.size > 0 && (entries.size > maxEntries || entryChars > maxChars)) {
    const oldest = entries.entries().next().value;
    if (oldest === undefined) break;
    entries.delete(oldest[0]);
    entryChars = Math.max(0, entryChars - oldest[1].src.length);
    evicted += 1;
  }
  return evicted;
}

/// Current sent-image data URL cache occupancy (tests & benchmarks).
export function sentImageCacheStats(): { entries: number; chars: number } {
  return { entries: entries.size, chars: entryChars };
}

registerHiddenCacheTrimmer(() => trimSentImageCacheForHidden());
/// Reads in flight, so two bubbles showing one image ask acpmux once.
const reading = new Map<string, Promise<ImageEntry | undefined>>();
// A sent file's existing worker job supplies its thumbnail even if the bubble mounts mid-decode.
const fileThumbnails = new Map<string, { job: Promise<unknown>; pending: Promise<ImageEntry | undefined> }>();
/// Measured sizes by acpmux id or source fingerprint; a size is a few bytes, so many are kept.
const MAX_SIZES = 4096;
const sizes = new Map<string, ImageSize>();
/// Images that have drawn once (by fingerprint): they never fade in again.
const drawn = new Set<string>();
/// Sources decoded ahead (`decodeImage`), by fingerprint: a bubble drawing one uses `decoding="sync"`.
const decodedSrcs = new Set<string>();
/// Data URLs whose header names no size (an SVG, a format it does not read), so it is read once.
const headless = new Set<string>();
/// Bubbles showing a sent image not kept yet, by acpmux id: each is told the moment the image is
/// kept, by whoever keeps it (the pane priming the image it sent, another bubble's read), so none
/// waits on its own read (Leo, 2026-10-21: a pasted image showed as an empty box; acpmux's echo
/// named it before the pane had primed it, and acpmux's read scans the whole chat log).
const waiting = new Map<string, Set<(entry: ImageEntry) => void>>();

/// Calls `tell` when the sent image `id` is kept; the returned function stops it.
export function watchSentImage(id: string, tell: (entry: ImageEntry) => void): () => void {
  let watchers = waiting.get(id);
  if (!watchers) waiting.set(id, (watchers = new Set()));
  watchers.add(tell);
  return () => {
    watchers.delete(tell);
    if (watchers.size === 0 && waiting.get(id) === watchers) waiting.delete(id);
  };
}

/// A short key for an image source: a data URL can be megabytes, so a key never holds the source
/// itself. Its length, its header and tail, and a sample through its middle.
/// The key holds only numbers: a slice of a data URL can keep the whole URL alive in V8.
export function sourceKey(src: string): string {
  if (src.length <= 256) return src;
  const step = Math.max(1, Math.floor(src.length / 2048));
  // Two FNV-1a hashes over the header, the tail and a sample through the middle.
  let first = 0x811c9dc5;
  let second = 0x01000193;
  const mix = (at: number) => {
    const char = src.charCodeAt(at);
    first = Math.imul(first ^ char, 0x01000193);
    second = Math.imul(second ^ char, 0x5bd1e995) ^ (second >>> 15);
  };
  for (let at = 0; at < 128; at++) mix(at);
  for (let at = src.length - 128; at < src.length; at++) mix(at);
  for (let at = 0; at < src.length; at += step) mix(at);
  return `${src.length}:${(first >>> 0).toString(36)}:${(second >>> 0).toString(36)}`;
}

function readSize(key: string): ImageSize | undefined {
  const size = sizes.get(key);
  if (size) {
    sizes.delete(key);
    sizes.set(key, size);
  }
  return size;
}
function remember(key: string, size: ImageSize) {
  sizes.delete(key);
  sizes.set(key, size);
  if (sizes.size > MAX_SIZES) sizes.delete(sizes.keys().next().value!);
}

/// Records an image's natural size, by acpmux id or by its source.
export function rememberImageSize(key: { id: string } | { src: string }, size: ImageSize): void {
  if (!(size.width > 0) || !(size.height > 0)) return;
  remember("id" in key ? `id:${key.id}` : `src:${sourceKey(key.src)}`, size);
}

/// An image's natural size before it decodes: the size it drew at before, else its data URL's
/// header (read once per image).
export function knownImageSize(src: string): ImageSize | undefined {
  const key = sourceKey(src);
  const known = readSize(`src:${key}`);
  if (known || headless.has(key)) return known;
  const header = dataUrlImageSize(src);
  if (header) remember(`src:${key}`, header);
  else {
    headless.add(key);
    if (headless.size > MAX_SIZES) headless.delete(headless.values().next().value!);
  }
  return header;
}

/// The size a sent image `id` drew at, or that the pane read when it sent it.
export function knownSentImageSize(id: string): ImageSize | undefined {
  return readSize(`id:${id}`) ?? entries.get(id)?.size;
}

/// Whether `src` has drawn in this pane before (it then draws without the fade-in).
export function hasDrawn(src: string): boolean {
  return drawn.has(sourceKey(src));
}

export function markDrawn(src: string, size?: ImageSize): void {
  const key = sourceKey(src);
  drawn.add(key);
  if (drawn.size > MAX_SIZES) drawn.delete(drawn.values().next().value!);
  if (size) rememberImageSize({ src }, size);
}

/// The sent image `id` when it is ready to draw: the same entry for as long as it is kept.
export function sentImageEntry(id: string): ImageEntry | undefined {
  const entry = entries.get(id);
  if (!entry) return undefined;
  entries.delete(id);
  entries.set(id, entry);
  return entry;
}

/// Keeps a sent image `id` when the composer already made its preview (e.g. a linked image's
/// worker thumbnail), so the sent bubble draws it on its first frame with no placeholder or
/// duplicate host read.
export function keepSentImage(id: string, entry: ImageEntry): ImageEntry {
  const current = entries.get(id);
  if (current && current.src === entry.src) {
    if (entry.size && !current.size) rememberImageSize({ id }, entry.size);
    return current;
  }
  return keep(id, entry);
}

function keep(id: string, entry: ImageEntry): ImageEntry {
  const before = entries.get(id);
  if (before) {
    entries.delete(id);
    entryChars -= before.src.length;
  }
  entries.set(id, entry);
  entryChars += entry.src.length;
  // The newest image always stays, even one longer than the whole budget.
  while (entries.size > 1 && (entries.size > MAX_ENTRIES || entryChars > MAX_CHARS)) {
    const [oldest, value] = entries.entries().next().value!;
    entries.delete(oldest);
    entryChars -= value.src.length;
  }
  if (entry.size) rememberImageSize({ id }, entry.size);
  for (const tell of waiting.get(id) ?? []) tell(entry);
  return entry;
}

/// Decodes `src` off screen, so the <img> that shows it paints in its first frame, and measures it.
/// Undefined size where the engine cannot decode ahead (the <img> then measures it when it loads).
export async function decodeImage(src: string): Promise<{ size?: ImageSize; decoded?: boolean }> {
  const header = dataUrlImageSize(src);
  if (typeof Image !== "function") return { size: header };
  const image = new Image();
  image.decoding = "async";
  image.src = src;
  if (typeof image.decode !== "function") return { size: header };
  try {
    await image.decode();
  } catch {
    return { size: header };
  }
  const key = sourceKey(src);
  decodedSrcs.add(key);
  if (decodedSrcs.size > MAX_SIZES) decodedSrcs.delete(decodedSrcs.values().next().value!);
  const size =
    image.naturalWidth && image.naturalHeight ? { width: image.naturalWidth, height: image.naturalHeight } : header;
  return { size, decoded: true };
}

/// The sent image `id`, read with `read` (acpmux's `_acpmux/attachment`) and decoded once; every
/// caller gets the same entry. Undefined when acpmux has none. A read that throws (the socket
/// reconnecting, acpmux busy) is tried again on its own a few times (pages/shared/attachmentRetry.ts);
/// one that still fails rejects and is not kept, so the bubble's Retry reads it again.
export function loadSentImage(
  id: string,
  read: (id: string) => Promise<string | undefined>,
): Promise<ImageEntry | undefined> {
  const known = sentImageEntry(id);
  if (known) return Promise.resolve(known);
  const inFlight = reading.get(id);
  if (inFlight) return inFlight;
  const load = (async () => {
    try {
      const pendingThumb = fileThumbnails.get(id)?.pending;
      if (pendingThumb) {
        const thumb = await pendingThumb;
        if (thumb) return thumb;
        const primed = entries.get(id);
        if (primed) return primed;
      }
      const src = await withAttachmentRetries(() => read(id));
      if (!src) return undefined;
      const raced = entries.get(id);
      if (raced) return raced;
      const { size, decoded } = await decodeImage(src);
      return entries.get(id) ?? keep(id, { src, size: size ?? knownSentImageSize(id), ...(decoded && { decoded }) });
    } finally {
      reading.delete(id);
    }
  })();
  reading.set(id, load);
  return load;
}

/// The bytes of each image the pane is priming, by the id acpmux names it by, from the moment its
/// hash is known until it is kept: only while it decodes, so this holds no image for long.
const digested = new Map<string, string>();

/// The pane is the producer of an image it sends: it keeps each one under the id acpmux will name
/// it by (the SHA-256 of its bytes, hub/prompt_images.rs), with its size, so the sent bubble draws
/// it at its own shape in the frame acpmux's echo arrives, without reading it back.
export async function primeSentImages(attachments: readonly ComposerAttachment[]): Promise<void> {
  const digest = globalThis.crypto?.subtle?.digest?.bind(globalThis.crypto.subtle);
  await Promise.all(
    attachments.map(async (attachment) => {
      const preview = attachment[localImagePreview];
      if (preview && attachment.kind === "link" && attachment.path) {
        const id = `file:${attachment.path}`;
        const job = preview();
        const existing = fileThumbnails.get(id);
        if (existing?.job === job) {
          await existing.pending;
          return;
        }
        const entry: { job: Promise<unknown>; pending: Promise<ImageEntry | undefined> } = {
          job,
          pending: job
            .then((thumb) =>
              thumb && fileThumbnails.get(id) === entry
                ? keepSentImage(id, {
                    src: thumb.url,
                    size: { width: thumb.width, height: thumb.height },
                    thumbnail: true,
                  })
                : undefined,
            )
            .catch(() => undefined),
        };
        fileThumbnails.set(id, entry);
        await entry.pending;
        if (fileThumbnails.get(id) === entry) fileThumbnails.delete(id);
        return;
      }
      if (!digest || attachment.kind !== "image" || !attachment.data) return;
      try {
        const text = atob(attachment.data);
        const bytes = new Uint8Array(text.length);
        for (let index = 0; index < text.length; index++) bytes[index] = text.charCodeAt(index);
        const hash = new Uint8Array(await digest("SHA-256", bytes));
        const id = Array.from(hash, (byte) => byte.toString(16).padStart(2, "0")).join("");
        if (entries.has(id)) return;
        const src = `data:${attachment.mimeType};base64,${attachment.data}`;
        // Known by its id from here, while it decodes: acpmux's echo pairs it by id (withSentShapes).
        digested.set(id, src);
        try {
          const { size, decoded } = await decodeImage(src);
          if (!entries.has(id)) keep(id, { src, ...(size && { size }), ...(decoded && { decoded }) });
        } finally {
          if (digested.get(id) === src) digested.delete(id);
        }
      } catch {
        // Not base64 or not an image: the bubble reads it from acpmux as before.
      }
    }),
  );
}

/// The images acpmux's echo of a prompt names (by the SHA-256 of their bytes, with no bytes or
/// size of their own), each given the bytes and size the pane's own row drew it with (`sent`, the
/// composer's bytes). The echo then draws each image in the frame it lands, at the shape the
/// pane's row drew it, never a square slot that reshapes once the pane's priming or acpmux's read
/// lands (Leo, 2026-11-07: "know beforehand the size we're going to go for rather than say, like,
/// Oh wait, well now we're going to expand").
///
/// An echoed image takes the pane's bytes only by its identity, never by its position: the echo
/// adds a video's note and frames, so its images do not line up with the row's, and two
/// screenshots are often both `image.png`. See `matchSentImages`. An image with no sure match (a
/// video's frame, a preview sent as its original's link) keeps no `src` and is read by its id,
/// which always draws its own bytes.
export function withSentShapes<
  Image extends {
    id: string;
    attachmentId?: string;
    mimeType: string;
    name?: string;
    width?: number;
    height?: number;
    src?: string;
  },
>(
  named: readonly Image[],
  sent: readonly { attachmentId?: string; mimeType: string; name?: string; src?: string }[] | undefined,
): Image[] {
  // A queued send has no pane row left to pair with (`sent` is undefined or empty), but its bytes
  // are primed by id at send: the id match still gives the echo its bytes and shape.
  return matchSentImages(named, sent ?? []).map((match, index) => {
    const image = named[index]!;
    if (!match) return image;
    const size = image.width && image.height ? undefined : knownImageSize(match.src);
    const attachmentId =
      image.attachmentId ?? (match.sent !== undefined ? sent?.[match.sent]?.attachmentId : undefined);
    return {
      ...image,
      ...(attachmentId && { attachmentId }),
      src: match.src,
      ...(size && { width: size.width, height: size.height }),
    };
  });
}

/// For each echoed image (`named`), the pane's bytes for it and which of `sent` they are:
/// - by its id: the bytes the pane is priming or keeps under that id are that image's, whatever its
///   name or place (primeSentImages names them by the same SHA-256);
/// - else by type and name, only when exactly one unclaimed sent image fits it and it is the only
///   echoed image without bytes that fits that one;
/// - else, when several alike fit (two `image.png` screenshots whose echo came before the pane's
///   hash of them), by hashing those candidates' bytes here, synchronously: acpmux's id is their
///   SHA-256, so each echoed image takes exactly its own bytes and size and lands at its final
///   shape, never a square slot that reshapes once priming or a read lands;
/// - else none.
export function matchSentImages(
  named: readonly { id: string; mimeType: string; name?: string }[],
  sent: readonly { mimeType: string; name?: string; src?: string }[],
): ({ src: string; sent?: number } | undefined)[] {
  const claimed = new Set<number>();
  const matches: ({ src: string; sent?: number } | undefined)[] = named.map((image) => {
    const src = digested.get(image.id) ?? entries.get(image.id)?.src;
    if (!src) return undefined;
    const own = sent.findIndex((candidate, at) => !claimed.has(at) && candidate.src === src);
    if (own < 0) return { src };
    claimed.add(own);
    return { src, sent: own };
  });
  const fits = (image: { mimeType: string; name?: string }, own: { mimeType: string; name?: string }) =>
    own.mimeType === image.mimeType && (!own.name || !image.name || own.name === image.name);
  const open: number[] = [];
  for (let at = 0; at < sent.length; at += 1) {
    if (sent[at]!.src && !claimed.has(at)) open.push(at);
  }
  const unmatched: number[] = [];
  for (let at = 0; at < named.length; at += 1) {
    if (!matches[at]) unmatched.push(at);
  }
  const ambiguous: number[] = [];
  for (let u = 0; u < unmatched.length; u += 1) {
    const at = unmatched[u]!;
    const image = named[at]!;
    let matchedOwn = -1;
    let candidateCount = 0;
    for (let o = 0; o < open.length; o += 1) {
      const own = open[o]!;
      if (fits(image, sent[own]!)) {
        matchedOwn = own;
        candidateCount += 1;
        if (candidateCount > 1) break;
      }
    }
    if (candidateCount === 0) continue;
    if (candidateCount > 1) {
      ambiguous.push(at);
      continue;
    }
    const targetSent = sent[matchedOwn]!;
    let competingCount = 0;
    for (let o = 0; o < unmatched.length; o += 1) {
      if (fits(named[unmatched[o]!]!, targetSent)) {
        competingCount += 1;
        if (competingCount > 1) break;
      }
    }
    if (competingCount !== 1) {
      ambiguous.push(at);
      continue;
    }
    matches[at] = { src: targetSent.src!, sent: matchedOwn };
  }
  if (!ambiguous.length) return matches;
  // Only the alike candidates are hashed, each once; a hash names its bytes, never a guess.
  const hashes = new Map<number, string | undefined>();
  const hashOf = (own: number) => {
    if (!hashes.has(own)) hashes.set(own, dataUrlSha256(sent[own]!.src!));
    return hashes.get(own);
  };
  for (const at of ambiguous) {
    const image = named[at]!;
    const own = open.find(
      (candidate) => !claimed.has(candidate) && fits(image, sent[candidate]!) && hashOf(candidate) === image.id,
    );
    if (own === undefined) continue;
    claimed.add(own);
    matches[at] = { src: sent[own]!.src!, sent: own };
  }
  return matches;
}

/// What an image source is: a data URL the page already has (a reply's image), or a sent image
/// acpmux names by `id` and `read` reads (TurnActions.promptImage).
export type StableImageSource = { src: string } | { id: string; read?: (id: string) => Promise<string | undefined> };

export type StableImage = {
  /// The source to draw, the same string for one image on every render; undefined while it is read.
  src?: string;
  /// The image's natural size when known (metadata, a previous draw, its header): reserve its
  /// frame from it (`width`/`height` attributes or `aspect-ratio`) before it decodes.
  width?: number;
  height?: number;
  /// "loading" while a sent image is read, "missing" when acpmux has none to read, "failed" when
  /// its read still failed after its tries again or went unanswered past IMAGE_READ_MS (the bubble
  /// then shows Retry, `retry`; a late answer still draws).
  status: "loading" | "ready" | "missing" | "failed";
  thumbnail?: boolean;
  /// Reads a "failed" image again.
  retry(): void;
  /// The first time this image draws in the pane: fade it in then only, never on a remount.
  fresh: boolean;
  /// Decoded ahead or drawn before: draw it with `decoding="sync"` so it paints in its first frame.
  decoded: boolean;
  /// The <img>'s onLoad: keeps its natural size and that it drew.
  onLoad(event: { currentTarget: HTMLImageElement }): void;
};

/// How long a sent image's slot waits for its read before it says the image failed: no slot waits
/// forever (Leo, 2026-11-22, on tiles that only spun: "What is this situation man with these
/// ATTACHMENTS!?").
export const IMAGE_READ_MS = 15_000;

/// One chat image that never blinks or reshapes on a re-render: the same `src` every render (a sent
/// image is read and decoded once, shared by every bubble that shows it), its size before it decodes
/// (`meta`, else a previous draw or its header), and whether it should fade in (its first draw only).
/// The reader is held, not depended on: App rebuilds it whenever a turn moves, and an id names the
/// image's bytes, so a new reader never means a new image.
function createStableImageCache() {
  let held: { id: string; entry: ImageEntry } | undefined;
  let fade: { src: string; fresh: boolean } | undefined;
  return {
    resolveEntry(
      id: string | undefined,
      loadedEntry: ImageEntry | undefined,
      cachedEntry: ImageEntry | undefined,
    ): ImageEntry | undefined {
      if (id === undefined) return undefined;
      const entry = loadedEntry ?? cachedEntry ?? (held?.id === id ? held.entry : undefined);
      if (entry && (held?.id !== id || held.entry !== entry)) held = { id, entry };
      return entry;
    },
    matchesHeld(id: string, entry: ImageEntry): boolean {
      return held?.id === id && held.entry === entry;
    },
    isFresh(src: string | undefined): boolean {
      if (src !== undefined && fade?.src !== src) fade = { src, fresh: !hasDrawn(src) };
      return fade?.fresh ?? true;
    },
  };
}

function resolveStableImageSize(
  id: string | undefined,
  src: string | undefined,
  meta: { width?: number; height?: number } | undefined,
  entry: ImageEntry | undefined,
  _measuredTick: number,
): ImageSize | undefined {
  return (
    (id !== undefined ? readSize(`id:${id}`) : undefined) ??
    (src !== undefined ? readSize(`src:${sourceKey(src)}`) : undefined) ??
    (meta?.width && meta.height ? { width: meta.width, height: meta.height } : undefined) ??
    entry?.size ??
    (src !== undefined ? knownImageSize(src) : undefined)
  );
}

function isStableImageDecoded(entry: ImageEntry | undefined, src: string | undefined, _measuredTick: number): boolean {
  return entry?.decoded === true || (src !== undefined && (hasDrawn(src) || decodedSrcs.has(sourceKey(src))));
}

export function useStableImage(source: StableImageSource, meta?: { width?: number; height?: number }): StableImage {
  const id = "id" in source ? source.id : undefined;
  const direct = "src" in source ? source.src : undefined;
  const read = "id" in source ? source.read : undefined;
  const reader = useRef(read);
  useLayoutEffect(() => {
    reader.current = read;
  }, [read]);
  const canRead = read !== undefined;
  const [loaded, setLoaded] = useState<{ id: string; entry?: ImageEntry; failed?: boolean }>();
  /// Bumped by Retry: the read effect runs again.
  const [attempt, again] = useReducer((count: number) => count + 1, 0);
  const [measuredTick, measured] = useReducer((count: number) => count + 1, 0);
  /// The id whose read passed IMAGE_READ_MS unanswered: its slot stops waiting and says so.
  const [late, setLate] = useState<string>();
  // The entry this image drew from stays with it: the cache may forget the image (other images
  // pushed it out) while the bubble is still on screen, and the effect below reads only on mount
  // or a new id, so the bubble must never depend on the cache still holding what it shows.
  const [cache] = useState(createStableImageCache);
  const entry = cache.resolveEntry(
    id,
    loaded && loaded.id === id ? loaded.entry : undefined,
    id !== undefined ? sentImageEntry(id) : undefined,
  );
  useEffect(() => {
    if (id === undefined || !canRead) return;
    // Kept between this render and its effect (the pane's priming landed): draw it now.
    const kept = sentImageEntry(id);
    if (kept) {
      if (!cache.matchesHeld(id, kept)) setLoaded({ id, entry: kept });
      return;
    }
    let live = true;
    // The image kept by anyone else first (the pane's priming, another bubble) draws at once.
    const stop = watchSentImage(id, (found) => {
      if (!live) return;
      setLoaded({ id, entry: found });
      stop();
    });
    void loadSentImage(id, (key) => reader.current?.(key) ?? Promise.resolve(undefined)).then(
      (found) => live && setLoaded((before) => (before?.id === id && before.entry ? before : { id, entry: found })),
      // A read that still fails after its tries again (a reconnect that outlasted them): the slot
      // says so and offers Retry, never a stale image and never nothing.
      () => live && setLoaded((before) => (before?.id === id && before.entry ? before : { id, failed: true })),
    );
    // timeout: a read never answered (acpmux gone quiet, a host that dropped the call) ends the wait
    // once; the watch above stays, so the image still draws if it comes. Cleared with the slot.
    const timer = setTimeout(() => live && setLate(id), IMAGE_READ_MS);
    return () => {
      live = false;
      clearTimeout(timer);
      stop();
    };
  }, [id, canRead, attempt, cache]);
  const src = direct ?? entry?.src;
  const fresh = cache.isFresh(src);
  // A size the pane measured wins, then the producer's metadata, then the image's header.
  const size = resolveStableImageSize(id, src, meta, entry, measuredTick);
  const status =
    src !== undefined
      ? "ready"
      : id !== undefined && canRead && loaded?.id !== id
        ? late === id
          ? "failed"
          : "loading"
        : loaded?.id === id && loaded?.failed
          ? "failed"
          : "missing";
  const onLoad = (event: { currentTarget: HTMLImageElement }) => {
    const { naturalWidth: width, naturalHeight: height, currentSrc } = event.currentTarget;
    const drawnSrc = src ?? currentSrc;
    const natural = entry?.thumbnail ? entry.size : width && height ? { width, height } : undefined;
    markDrawn(drawnSrc, natural);
    if (id !== undefined && natural) rememberImageSize({ id }, natural);
    // A header that said another size (or none) reserves the frame again at the real one.
    if (natural && (natural.width !== size?.width || natural.height !== size?.height)) measured();
  };
  return {
    ...(src !== undefined && { src }),
    ...(entry?.thumbnail && { thumbnail: true }),
    ...(size && { width: size.width, height: size.height }),
    status,
    fresh,
    decoded: isStableImageDecoded(entry, src, measuredTick),
    onLoad,
    retry: () => {
      setLoaded(undefined);
      setLate(undefined);
      again();
    },
  };
}

/// Forgets every image (tests).
export function clearImageEntries(): void {
  entries.clear();
  entryChars = 0;
  reading.clear();
  fileThumbnails.clear();
  sizes.clear();
  drawn.clear();
  decodedSrcs.clear();
  headless.clear();
  digested.clear();
}

// --- Image headers -----------------------------------------------------------------------------

/// The pixel size a data URL's image header declares (PNG, GIF, WebP, JPEG with its EXIF orientation,
/// base64; SVG's root size, base64 or percent-encoded), or undefined for any other source or a header
/// it cannot read.
const BASE64_META_RE = /;base64$/i;
const SVG_ROOT_TAG_RE = /<svg\b[^>]*>/i;
const SVG_WIDTH_ATTR_RE = /\swidth\s*=\s*["']([^"']*)["']/i;
const SVG_HEIGHT_ATTR_RE = /\sheight\s*=\s*["']([^"']*)["']/i;
const SVG_VIEWBOX_ATTR_RE = /\sviewBox\s*=\s*["']([^"']*)["']/i;
const SVG_VIEWBOX_SEP_RE = /[\s,]+/;
const SVG_PIXELS_RE = /^\d+(?:\.\d+)?(?:px)?$/;
const TRAILING_PCT_RE = /%[0-9a-f]?$/i;

export function dataUrlImageSize(src: string): ImageSize | undefined {
  if (!src.startsWith("data:image/")) return undefined;
  const comma = src.indexOf(",");
  if (comma < 0) return undefined;
  const meta = src.slice(0, comma);
  const bodyStart = comma + 1;
  if (src.startsWith("data:image/svg+xml")) return svgSize(meta, src, bodyStart);
  if (!BASE64_META_RE.test(meta)) return undefined;
  const bodyLen = src.length - bodyStart;
  const bytes = (length: number) => {
    const chars = Math.min(bodyLen, Math.ceil(length / 3) * 4);
    const usable = chars - (chars % 4);
    try {
      const text = atob(src.slice(bodyStart, bodyStart + usable));
      const out = new Uint8Array(text.length);
      for (let index = 0; index < text.length; index += 1) out[index] = text.charCodeAt(index);
      return out;
    } catch {
      return undefined;
    }
  };
  const head = bytes(32);
  if (!head || head.length < 10) return undefined;
  const size = (width: number, height: number) => (width > 0 && height > 0 ? { width, height } : undefined);
  const u16be = (b: Uint8Array, at: number) => (b[at]! << 8) | b[at + 1]!;
  const u16le = (b: Uint8Array, at: number) => b[at]! | (b[at + 1]! << 8);
  const u32be = (b: Uint8Array, at: number) =>
    ((b[at]! << 24) | (b[at + 1]! << 16) | (b[at + 2]! << 8) | b[at + 3]!) >>> 0;
  // PNG: the IHDR chunk's width and height.
  if (head[0] === 0x89 && head[1] === 0x50 && head[2] === 0x4e && head[3] === 0x47 && head.length >= 24)
    return size(u32be(head, 16), u32be(head, 20));
  // GIF: the logical screen size.
  if (head[0] === 0x47 && head[1] === 0x49 && head[2] === 0x46) return size(u16le(head, 6), u16le(head, 8));
  // WebP: lossy (VP8), lossless (VP8L) or extended (VP8X).
  if (head[0] === 0x52 && head[1] === 0x49 && head[8] === 0x57 && head[9] === 0x45 && head.length >= 30) {
    const chunk = String.fromCharCode(head[12]!, head[13]!, head[14]!, head[15]!);
    if (chunk === "VP8 ") return size(u16le(head, 26) & 0x3fff, u16le(head, 28) & 0x3fff);
    if (chunk === "VP8L") {
      const bits = head[21]! | (head[22]! << 8) | (head[23]! << 16) | (head[24]! << 24);
      return size((bits & 0x3fff) + 1, ((bits >>> 14) & 0x3fff) + 1);
    }
    if (chunk === "VP8X")
      return size(
        1 + (head[24]! | (head[25]! << 8) | (head[26]! << 16)),
        1 + (head[27]! | (head[28]! << 8) | (head[29]! << 16)),
      );
    return undefined;
  }
  // JPEG: the first start-of-frame segment, past any EXIF (read for its orientation).
  if (head[0] === 0xff && head[1] === 0xd8) {
    const jpeg = bytes(256 * 1024);
    if (!jpeg) return undefined;
    let rotated = false;
    for (let at = 2; at + 9 < jpeg.length;) {
      if (jpeg[at] !== 0xff) return undefined;
      const marker = jpeg[at + 1]!;
      if (marker === 0xff) {
        at += 1;
        continue;
      }
      const length = u16be(jpeg, at + 2);
      if (marker === 0xe1) rotated ||= exifRotates(jpeg, at + 4, at + 2 + length);
      // SOF0-SOF15, but not DHT (C4), JPG (C8) or DAC (CC).
      if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
        const height = u16be(jpeg, at + 5);
        const width = u16be(jpeg, at + 7);
        return rotated ? size(height, width) : size(width, height);
      }
      at += 2 + length;
    }
  }
  return undefined;
}

/// An SVG's drawn size: its root's `width` and `height` in pixels, else its `viewBox`'s, from the
/// first 4 KB of its text.
function svgSize(meta: string, src: string, bodyStart: number): ImageSize | undefined {
  let text: string;
  try {
    text = BASE64_META_RE.test(meta)
      ? atob(src.slice(bodyStart, bodyStart + 5464))
      : decodeURIComponent(src.slice(bodyStart, bodyStart + 4096).replace(TRAILING_PCT_RE, ""));
  } catch {
    return undefined;
  }
  const root = SVG_ROOT_TAG_RE.exec(text)?.[0];
  if (!root) return undefined;
  const pixels = (pattern: RegExp) => {
    const value = pattern.exec(root)?.[1]?.trim();
    return value && SVG_PIXELS_RE.test(value) ? Number.parseFloat(value) : undefined;
  };
  const width = pixels(SVG_WIDTH_ATTR_RE);
  const height = pixels(SVG_HEIGHT_ATTR_RE);
  if (width && height) return { width, height };
  const viewBox = SVG_VIEWBOX_ATTR_RE.exec(root)?.[1]?.trim();
  if (viewBox) {
    const parts = viewBox.split(SVG_VIEWBOX_SEP_RE);
    if (parts.length === 4) {
      const w = Number(parts[2]);
      const h = Number(parts[3]);
      if (w > 0 && h > 0) return { width: w, height: h };
    }
  }
  return undefined;
}

/// Whether an APP1 segment's EXIF orientation turns the image a quarter (5-8), which the engine
/// applies, so it draws with its width and height swapped.
function exifRotates(b: Uint8Array, start: number, end: number): boolean {
  if (
    end > b.length ||
    start + 4 > end ||
    b[start] !== 0x45 ||
    b[start + 1] !== 0x78 ||
    b[start + 2] !== 0x69 ||
    b[start + 3] !== 0x66
  ) {
    return false;
  }
  const tiff = start + 6;
  const little = b[tiff] === 0x49;
  const u16 = (at: number) => (little ? b[at]! | (b[at + 1]! << 8) : (b[at]! << 8) | b[at + 1]!);
  const u32 = (at: number) =>
    (little
      ? b[at]! | (b[at + 1]! << 8) | (b[at + 2]! << 16) | (b[at + 3]! << 24)
      : (b[at]! << 24) | (b[at + 1]! << 16) | (b[at + 2]! << 8) | b[at + 3]!) >>> 0;
  const ifd = tiff + u32(tiff + 4);
  if (ifd + 2 > end) return false;
  const count = u16(ifd);
  for (let index = 0; index < count; index++) {
    const entry = ifd + 2 + index * 12;
    if (entry + 12 > end) return false;
    if (u16(entry) === 0x0112) return u16(entry + 8) >= 5;
  }
  return false;
}
