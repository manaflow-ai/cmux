// Session uploads use native staging: one bounded base64 chunk crosses the page bridge at a
// time. The native host binds the token to the session/gesture and enforces its storage quota.
// Older hosts keep the legacy upload call; only a missing staging method selects that path.
import { base64 } from "./attachments";
import { translate } from "./i18n";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/// Cancellation checks between chunks and notifications while the native finish is in flight.
export type UploadCancelled = ((index: number) => boolean) & {
  subscribe?(index: number, changed: () => void): () => void;
};

/// `final`: the host refused the file outright (the app could not save it), so trying again would
/// fail the same way; any other error (a link down, a timeout) may pass on the next try.
export type UploadResult =
  | { paths: string[] }
  | { paths: string[]; error: string; final?: boolean }
  | { error: string; final?: boolean }
  | undefined;
/// How much of file `index` of an upload reached the host, 0 to 1 (its tile's progress ring).
export type UploadProgressReport = (index: number, done: number) => void;
type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;
const NOT_TAKEN = new Set(["unsupported", "native.invalid_request"]);
/// Host error codes that fail the same way every time: the app could not save the file.
const REFUSED = new Set(["io", ...NOT_TAKEN]);
const CHUNK_BYTES = 512 * 1024;
const LEGACY_FRAME_SAFE_BYTES = 24 * 1024 * 1024;
export const UPLOAD_TIMED_OUT = "The upload timed out: the app did not answer.";
const NOOP = () => {};
const SWALLOW = () => undefined;
const ONCE_EVENT: AddEventListenerOptions = { once: true };
const NEVER_CANCELLED: UploadCancelled = () => false;
const EMPTY_OBJECT: Record<string, unknown> = {};

/// `call`, refused when the host does not answer within `ms`; null delegates its deadline to native.
export function callWithin(call: Call, ms: number | null = null, signal?: AbortSignal): Call {
  return (method, params) =>
    new Promise((resolve, reject) => {
      let late = false;
      let settled = false;
      let timer: ReturnType<typeof setTimeout> | undefined;
      let unsubscribe = NOOP;
      const stop = () => {
        settled = true;
        unsubscribe();
        if (timer !== undefined) {
          clearTimeout(timer);
          timer = undefined;
        }
        signal?.removeEventListener("abort", abort);
      };
      const abort = () => {
        late = true;
        stop();
        reject(CANCELLED);
      };
      signal?.addEventListener("abort", abort, ONCE_EVENT);
      if (signal?.aborted) {
        abort();
        return;
      }
      if (ms !== null) {
        const start = Date.now();
        const timeout = () => {
          if (settled) return;
          late = true;
          stop();
          reject(new Error(UPLOAD_TIMED_OUT));
        };
        const arm = (now = Date.now()) => {
          if (settled || timer !== undefined || isPageHidden()) return;
          const remaining = Math.max(0, ms - Math.max(0, now - start));
          if (remaining === 0) {
            timeout();
            return;
          }
          // timeout: bound upload IPC call to caller-supplied ms deadline (hibernates while hidden)
          timer = setTimeout(() => {
            timer = undefined;
            if (!settled && !isPageHidden()) timeout();
          }, remaining);
        };
        arm(start);
        if (!settled) {
          unsubscribe = onPageVisibilityChange((hidden) => {
            if (hidden) {
              if (timer !== undefined) {
                clearTimeout(timer);
                timer = undefined;
              }
              return;
            }
            arm();
          });
        }
      }
      Promise.resolve()
        .then(() => call(method, params))
        .then(
          (value) => {
            stop();
            // An upload the host started after the page gave up on it: the host drops its stage.
            const token = (value as { token?: unknown } | null)?.token;
            if (late && method === "chat.upload.begin" && typeof token === "string")
              void call("chat.upload.cancel", { token }).catch(SWALLOW);
            resolve(value);
          },
          (error: unknown) => {
            stop();
            reject(error);
          },
        );
    });
}

/// `blob` as base64. The browser encodes it off the main thread (FileReader's data: URL): a 512 KiB
/// chunk encoded here took a few ms of the main thread per chunk, between the person's keys, all
/// through a 2 GB upload (agent-pane-attach-huge-files' typing p95 on the CI runner). Where there is
/// no FileReader (a test host) it is encoded here.
async function blobBase64(blob: Blob): Promise<string> {
  if (typeof FileReader === "undefined") return base64(new Uint8Array(await blob.arrayBuffer()));
  const url = await new Promise<string>((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result));
    reader.onerror = () => reject(reader.error ?? new Error(translate("upload.notRead")));
    reader.readAsDataURL(blob);
  });
  const data = url.slice(url.indexOf(",") + 1);
  if (blob.size > 0 && !data) throw new Error(translate("upload.notRead"));
  return data;
}

/// Thrown inside an upload the person cancelled; never a note.
const CANCELLED = new Error("cancelled");

function notTaken(error: unknown): boolean {
  return NOT_TAKEN.has((error as { code?: string } | null)?.code ?? "");
}

/// The answer for a failed upload: its words, and whether the host refused it outright.
function uploadError(error: unknown, paths?: string[]): UploadResult {
  const text = error instanceof Error ? error.message : String(error);
  const isFinal = REFUSED.has((error as { code?: string } | null)?.code ?? "");
  if (paths?.some(Boolean)) {
    const nextPaths: string[] = [];
    for (let i = 0; i <= paths.length; i += 1) nextPaths.push(paths[i] ?? "");
    return isFinal ? { paths: nextPaths, error: text, final: true } : { paths: nextPaths, error: text };
  }
  return isFinal ? { error: text, final: true } : { error: text };
}

function object(value: unknown): Record<string, unknown> {
  return value && typeof value === "object" ? (value as Record<string, unknown>) : EMPTY_OBJECT;
}

function uploadedPaths(value: unknown): string[] {
  const reply = object(value);
  if (typeof reply.path === "string" && reply.path.startsWith("/")) return [reply.path];
  if (!Array.isArray(reply.uploads)) return [];
  const out: string[] = [];
  for (const upload of reply.uploads) {
    const path = object(upload).path;
    if (typeof path === "string" && path.startsWith("/")) out.push(path);
  }
  return out;
}

/// `cancelled(index)`: the person took file `index` away (its tile's x). Checked before each chunk:
/// its upload stops there, the host drops what it staged, and its path is "" (Leo, 2026-10-25:
/// "...from cancelling the thing").
export async function uploadToMachine(
  files: File[],
  host: Call,
  cancelled: UploadCancelled = NEVER_CANCELLED,
  progress?: UploadProgressReport,
  /// The person's Send these files go with (sendUploads.ts): each begin holds its ticket instead of
  /// a gesture, with no batch, and an older host's one-frame upload, which needs the gesture, is
  /// not tried.
  send?: { sessionId: string; promptId: string; ticket: string },
): Promise<UploadResult> {
  const call = callWithin(host);
  if (!files.length || files.some((file) => !file.name)) return undefined;
  const paths: string[] = [];
  const manifest = files.length > 1 && !send ? files.map(({ name, size }) => ({ name, size })) : undefined;
  let batchToken: string | undefined;
  /// Whether the host took a begin (an older host refuses the first, which selects the one-frame upload).
  let begun = false;
  for (let index = 0; index < files.length; index += 1) {
    const file = files[index]!;
    // A file cancelled before its upload begins is begun all the same and cancelled at once: a
    // batch's host takes its files in the manifest's order, so skipping one would stop the rest.
    let started: unknown;
    try {
      const beginParams: Record<string, unknown> = { name: file.name, size: file.size };
      // A Send's files begin one by one, each under its ticket: the host refuses a held begin
      // with a batch, whose token would let the later files skip the ticket.
      if (index === 0 && manifest !== undefined) beginParams.batch = manifest;
      if (batchToken) beginParams.batchToken = batchToken;
      if (send) {
        beginParams.sessionId = send.sessionId;
        beginParams.promptId = send.promptId;
        beginParams.ticket = send.ticket;
      }
      started = await call("chat.upload.begin", beginParams);
    } catch (error) {
      if (!begun && notTaken(error) && !send) {
        // An old host can only accept one complete JSON frame. Refuse oversized files
        // explicitly instead of rebuilding the removed composer cap as a connection reset.
        if (files.some((entry, at) => !cancelled(at) && entry.size > LEGACY_FRAME_SAFE_BYTES))
          return { error: translate("upload.hostTooLarge") };
        return legacyUpload(files, call, cancelled);
      }
      return uploadError(error, paths);
    }
    begun = true;
    const begin = object(started);
    if (index === 0 && typeof begin.batchToken === "string" && begin.batchToken) batchToken = begin.batchToken;
    const token = begin.token;
    if (typeof token !== "string" || !token) return uploadError(new Error(translate("upload.notStarted")), paths);
    const controller = new AbortController();
    const unsubscribe = cancelled.subscribe?.(index, () => {
      if (cancelled(index)) controller.abort();
    });
    const step = callWithin(host, null, controller.signal);
    const finishCall = callWithin(host, null, controller.signal);
    try {
      if (begin.size !== file.size || !Number.isSafeInteger(begin.chunkSize) || Number(begin.chunkSize) <= 0)
        throw new Error(translate("upload.notStarted"));
      const chunkSize = Math.min(Number(begin.chunkSize), CHUNK_BYTES);
      const encodeSlice = (start: number, end: number): Promise<string> => {
        const slice = file.slice(start, end);
        if (slice.size !== end - start) return Promise.reject(new Error(translate("upload.notRead")));
        return blobBase64(slice);
      };
      let nextEncoded: Promise<string> | undefined;
      try {
        for (let offset = 0; offset < file.size;) {
          if (cancelled(index)) throw CANCELLED;
          const end = Math.min(file.size, offset + chunkSize);
          const data = await (nextEncoded ?? encodeSlice(offset, end));
          nextEncoded = undefined;
          if (cancelled(index)) throw CANCELLED;
          // Overlap next-chunk FileReader/base64 encoding with this chunk's bridge IPC + disk write.
          // Strictly one chunk stays in flight on the wire and at most one slice is buffered ahead.
          if (end < file.size) {
            const nextEnd = Math.min(file.size, end + chunkSize);
            nextEncoded = encodeSlice(end, nextEnd);
            void nextEncoded.catch(SWALLOW);
          }
          const answer = object(await step("chat.upload.chunk", { token, offset, data }));
          if (answer.offset !== end) throw new Error(translate("upload.notCompleted"));
          offset = end;
          progress?.(index, end / file.size);
        }
      } finally {
        void nextEncoded?.catch(SWALLOW);
      }
      if (cancelled(index)) throw CANCELLED;
      const [path, extra] = uploadedPaths(await finishCall("chat.upload.finish", { token }));
      if (!path || extra) throw new Error(translate("upload.notCompleted"));
      if (cancelled(index)) throw CANCELLED;
      paths[index] = path;
    } catch (error) {
      // Keep cancellation owned until the host has stopped reading and removed its stage.
      await call("chat.upload.cancel", { token }).catch(SWALLOW);
      if (error === CANCELLED) {
        paths[index] = "";
        continue;
      }
      return uploadError(error, paths);
    } finally {
      unsubscribe?.();
    }
  }
  return { paths };
}

/// An older host's one-frame upload (24 MiB at most): it cannot stop once sent, so a file cancelled
/// before it goes is left out, and one cancelled while it goes gets no path (its copy stays unused).
async function legacyUpload(
  files: File[],
  call: Call,
  cancelled: UploadCancelled = NEVER_CANCELLED,
): Promise<UploadResult> {
  try {
    const sending: Array<{ file: File; index: number }> = [];
    for (let index = 0; index < files.length; index++) {
      if (!cancelled(index)) sending.push({ file: files[index]!, index });
    }
    if (!sending.length) return { paths: files.map(() => "") };
    const payload = await Promise.all(
      sending.map(async ({ file }) => ({ name: file.name, data: base64(new Uint8Array(await file.arrayBuffer())) })),
    );
    const sent = uploadedPaths(await call("chat.upload", { files: payload }));
    if (sent.length !== sending.length) return undefined;
    const paths: string[] = [];
    for (let i = 0; i < files.length; i += 1) paths.push("");
    for (let at = 0; at < sending.length; at += 1) {
      const { index } = sending[at]!;
      if (!cancelled(index)) paths[index] = sent[at]!;
    }
    return { paths };
  } catch (error) {
    if (notTaken(error)) return undefined;
    return { error: error instanceof Error ? error.message : String(error) };
  }
}
