// Runs an attached image's pixel work (imageWork.ts) in one worker beside the page, so pasting
// several Retina screenshots never blocks typing (Leo, 2026-10-24: "they freeze the composer").
// The bundled page starts `image-worker.js` from its own origin, as the code highlighter does
// (conversation/highlightPool.ts); the Vite dev server serves the module itself. Where there is no
// Worker, or the engine cannot draw in one, the work runs on the page as before; a worker that fails
// or stops answering fails its jobs (the file then goes as a file) and is replaced, never handing
// them to the page.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { registerHiddenCacheTrimmer } from "../conversation/hiddenStringCache";
import { prepareImage, thumbnailOf, type PreparedImage, type Thumb } from "./imageWork";

/// The worker's file, beside the bundled page.
export const IMAGE_WORKER_FILE = "image-worker.js";
/// A job the worker has not answered in this long fails, and the worker is replaced (a test may
/// shorten it).
export const imageJobDeadline = { ms: 20_000 };
/// How long idle image workers stay warm after their last job on a visible page before terminating
/// to release DedicatedWorker V8 isolates (a test may shorten it).
export const imageIdleTerminate = { ms: 30_000 };

export type ImageJob =
  | { id: number; kind: "prepare"; file: Blob }
  | { id: number; kind: "fileThumb"; file: Blob }
  | { id: number; kind: "thumb"; image: { mimeType: string; data: string } };
/// `unsupported`: the worker cannot draw (no OffscreenCanvas there); the page does the job.
export type ImageJobResult = { id: number; value: PreparedImage | Thumb | undefined; unsupported?: boolean };
type Job = ImageJob extends infer J ? (J extends ImageJob ? Omit<J, "id"> : never) : never;

/// Maximum image workers kept alive: pasting several Retina screenshots runs their decode/encode
/// in parallel instead of serializing behind one worker.
const MAX_WORKERS = 4;

type WorkerSlot = { worker: Worker; active: number };
/// The worker pool; null when workers are unsupported on this page (the page does the work).
let pool: WorkerSlot[] | null | undefined;
let idleTimer: ReturnType<typeof setTimeout> | undefined;
let stopLifecycle: (() => void) | undefined;
let nextId = 1;
/// Each job a worker holds, with the worker it went to: a late event of a worker already
/// replaced never touches its successor's jobs.
const waiting = new Map<
  number,
  { slot: WorkerSlot; settle(value: PreparedImage | Thumb | undefined, onPage?: boolean): void }
>();

function maxWorkers(): number {
  const cores = typeof navigator !== "undefined" && navigator.hardwareConcurrency ? navigator.hardwareConcurrency : 2;
  return Math.max(1, Math.min(MAX_WORKERS, cores));
}

function spawnWorker(): WorkerSlot | null {
  if (typeof Worker === "undefined" || typeof location === "undefined") return null;
  // The bundled page ships the worker beside it; the Vite dev server (import.meta.hot) serves the
  // module. Anywhere else (a unit test's DOM) the work runs here, in the engine the test gave it.
  // The bundled page's schemes, as conversation/highlightPool.ts usesHighlightWorker (not imported:
  // it loads the diff renderer's web components into every importer of attachments.ts).
  const bundled = location.protocol === "cmux-agent:" || location.protocol === "cmux-page:";
  if (!bundled && !import.meta.hot) return null;
  try {
    const started = bundled
      ? new Worker(new URL(IMAGE_WORKER_FILE, location.href), { type: "module" })
      : new Worker(new URL("./imageWorker.ts", import.meta.url), { type: "module" });
    const slot: WorkerSlot = { worker: started, active: 0 };
    started.onmessage = ({ data }: MessageEvent<ImageJobResult>) => {
      if (data.unsupported) return stopWorker(slot, "page");
      const job = waiting.get(data.id);
      if (job?.slot !== slot) return;
      waiting.delete(data.id);
      slot.active = Math.max(0, slot.active - 1);
      job.settle(data.value);
      scheduleIdleCleanup();
    };
    // A worker that failed (its script did not load, or it crashed): its jobs fail, never rerun on
    // the page, and the next job starts a new one. Only a worker that says it cannot draw hands
    // work to the page.
    started.onerror = () => stopWorker(slot, "fresh");
    return slot;
  } catch {
    return null;
  }
}

function clearIdleTimer(): void {
  if (idleTimer !== undefined) {
    clearTimeout(idleTimer);
    idleTimer = undefined;
  }
}

/// Terminates every idle image worker (active === 0) while leaving pool reusable (`[]`, not `null`).
function terminateIdleWorkers(): void {
  clearIdleTimer();
  if (!pool || pool.length === 0) return;
  for (let i = pool.length - 1; i >= 0; i -= 1) {
    const slot = pool[i]!;
    if (slot.active === 0) {
      slot.worker.terminate();
      pool.splice(i, 1);
    }
  }
}

function scheduleIdleCleanup(): void {
  clearIdleTimer();
  if (!pool || pool.length === 0) return;
  const doc = typeof document === "undefined" ? undefined : document;
  if (isPageHidden(doc)) {
    terminateIdleWorkers();
    return;
  }
  if (waiting.size > 0) return;
  const wait = imageIdleTerminate.ms;
  if (wait <= 0) {
    terminateIdleWorkers();
    return;
  }
  idleTimer = setTimeout(() => {
    idleTimer = undefined;
    if (waiting.size === 0) terminateIdleWorkers();
  }, wait);
}

function ensureLifecycle(): void {
  if (stopLifecycle || typeof document === "undefined") return;
  const doc = document;
  const onPageHide = () => terminateIdleWorkers();
  const unsubscribe = onPageVisibilityChange((hidden) => {
    if (hidden) terminateIdleWorkers();
    else scheduleIdleCleanup();
  }, doc);
  const view = doc.defaultView;
  view?.addEventListener("pagehide", onPageHide);
  stopLifecycle = () => {
    clearIdleTimer();
    unsubscribe();
    view?.removeEventListener("pagehide", onPageHide);
  };
}

function pickWorker(): WorkerSlot | null {
  if (pool === null) return null;
  clearIdleTimer();
  ensureLifecycle();
  if (!pool) pool = [];
  let best: WorkerSlot | undefined;
  for (const slot of pool) {
    if (!best || slot.active < best.active) best = slot;
  }
  if ((!best || best.active > 0) && pool.length < maxWorkers()) {
    const started = spawnWorker();
    if (started) {
      pool.push(started);
      return started;
    }
    if (pool.length === 0) {
      pool = null;
      return null;
    }
  }
  return best ?? null;
}

/// Ends `stopped` if it is still in the pool. `page`: the engine cannot draw in a worker, its jobs
/// run here. `fresh`: it failed or stopped answering; its jobs fail (never rerun on the page, where a Retina
/// screenshot would stall typing) and the next job starts a new worker.
function stopWorker(stopped: WorkerSlot, then: "page" | "fresh") {
  stopped.worker.terminate();
  if (then === "page") {
    if (pool) {
      for (const slot of pool) {
        if (slot !== stopped) slot.worker.terminate();
      }
    }
    pool = null;
    stopLifecycle?.();
    stopLifecycle = undefined;
  } else if (pool) {
    const index = pool.indexOf(stopped);
    if (index >= 0) pool.splice(index, 1);
  }
  for (const [id, job] of waiting) {
    if (then !== "page" && job.slot !== stopped) continue;
    waiting.delete(id);
    job.slot.active = Math.max(0, job.slot.active - 1);
    job.settle(undefined, then === "page");
  }
}

function here(job: Job): Promise<PreparedImage | Thumb | undefined> {
  // Path links are already sendable. Display work for them never falls back to the typing thread.
  if (job.kind === "fileThumb") return Promise.resolve(undefined);
  return job.kind === "prepare" ? prepareImage(job.file) : thumbnailOf(job.image);
}

function run(job: Job): Promise<PreparedImage | Thumb | undefined> {
  const slot = pickWorker();
  if (!slot) return here(job);
  const id = nextId++;
  slot.active += 1;
  return new Promise((resolve) => {
    const deadline = setTimeout(() => {
      if (waiting.has(id)) stopWorker(slot, "fresh");
    }, imageJobDeadline.ms);
    const fallback = job.kind === "fileThumb" ? undefined : job;
    waiting.set(id, {
      slot,
      settle: (value, onPage) => {
        clearTimeout(deadline);
        resolve(onPage && fallback ? here(fallback) : value);
      },
    });
    try {
      slot.worker.postMessage({ ...job, id });
    } catch {
      waiting.delete(id);
      slot.active = Math.max(0, slot.active - 1);
      clearTimeout(deadline);
      scheduleIdleCleanup();
      resolve(undefined);
    }
  });
}

/// An image's metadata-free preview and its thumbnail, made off the main thread.
export function prepareImageOffThread(file: Blob): Promise<PreparedImage | undefined> {
  return run({ kind: "prepare", file }) as Promise<PreparedImage | undefined>;
}

/// A fresh chip's worker preview survives object spreads, but is omitted from drafts and prompts.
export const localImagePreview = Symbol("local image preview");

export function previewForFile(file: Blob): () => Promise<Thumb | undefined> {
  let original: Blob | undefined = file;
  let preview: Promise<Thumb | undefined>;
  return () => {
    if (original) {
      preview = run({ kind: "fileThumb", file: original }) as Promise<Thumb | undefined>;
      original = undefined;
    }
    return preview;
  };
}

/// The thumbnail of a staged image's bytes, made off the main thread.
export function thumbnailOffThread(image: { mimeType: string; data: string }): Promise<Thumb | undefined> {
  return run({ kind: "thumb", image }) as Promise<Thumb | undefined>;
}

/// How long a picture's decode may hold what shows it (`decoded`).
const DECODE_WAIT_MS = 100;

/// Answers once `url`'s picture is decoded, so an `<img>` of it paints in its first frame instead of
/// one frame empty; at once where the engine cannot decode ahead (a test's DOM), and after
/// DECODE_WAIT_MS at most.
export function decoded(url: string): Promise<void> {
  if (typeof Image === "undefined" || typeof Image.prototype.decode !== "function") return Promise.resolve();
  const image = new Image();
  image.src = url;
  let deadline: ReturnType<typeof setTimeout> | undefined;
  return Promise.race([
    image.decode().catch(() => {}),
    // timeout: a decode that never answers must not hold its chip; cleared when the decode answers.
    new Promise<void>((resolve) => {
      deadline = setTimeout(resolve, DECODE_WAIT_MS);
    }),
  ]).finally(() => clearTimeout(deadline));
}

/// Thumbnails made with their image's preview, by the chip's id, so its chip draws one at once
/// instead of decoding the image again. The newest few are kept.
const thumbs = new Map<string, Thumb>();
const KEPT_THUMBS = 64;
export const MAX_THUMB_CHARS = 4_000_000;
export const HIDDEN_THUMB_MAX_ENTRIES = 8;
export const HIDDEN_THUMB_MAX_CHARS = 512_000;
let thumbChars = 0;

export function keepThumb(id: string, thumb: Thumb) {
  const prev = thumbs.get(id);
  if (prev !== undefined) {
    thumbs.delete(id);
    thumbChars = Math.max(0, thumbChars - prev.url.length);
  }
  thumbs.set(id, thumb);
  thumbChars += thumb.url.length;
  while (thumbs.size > 1 && (thumbs.size > KEPT_THUMBS || thumbChars > MAX_THUMB_CHARS)) {
    const oldest = thumbs.entries().next().value;
    if (oldest === undefined) break;
    thumbs.delete(oldest[0]);
    thumbChars = Math.max(0, thumbChars - oldest[1].url.length);
  }
}

export function trimThumbsForHidden(maxEntries = HIDDEN_THUMB_MAX_ENTRIES, maxChars = HIDDEN_THUMB_MAX_CHARS): number {
  let evicted = 0;
  while (thumbs.size > 0 && (thumbs.size > maxEntries || thumbChars > maxChars)) {
    const oldest = thumbs.entries().next().value;
    if (oldest === undefined) break;
    thumbs.delete(oldest[0]);
    thumbChars = Math.max(0, thumbChars - oldest[1].url.length);
    evicted += 1;
  }
  return evicted;
}

registerHiddenCacheTrimmer(() => trimThumbsForHidden());

export function keptThumb(id: string): Thumb | undefined {
  const hit = thumbs.get(id);
  if (hit) {
    thumbs.delete(id);
    thumbs.set(id, hit);
  }
  return hit;
}
