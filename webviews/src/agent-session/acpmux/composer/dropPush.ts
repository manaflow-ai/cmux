// Where the files of the person's native drop are, pushed by the host with the drop itself (Leo,
// 2026-11-18: "you can just send it instantly. Like, stop blocking."). The pane's host dispatches
// `cmux-files-dropped` on the window as it takes the native drop: WebKit gets it before the page's
// DOM drop (the host queues it in `performDragOperation`, ahead of the drop it hands WebKit),
// Chromium right after the page's own drop message. The page uses it with no request:
// - a chat on this Mac links each file where it is (`pushedDropPaths`), and asks the host
//   (`chat.attach.dropped`) only when no push comes, as an older host needs;
// - a chat on another machine has the host put each file there straight from its path
//   (`uploadDropped`: `chat.upload.begin` naming the push's token), so no byte of it crosses the
//   page bridge; a paste, or a drop with no path, still uploads through the bridge.
import type { KnownPaths, LinkItem } from "../attachments";
import type { UploadCancelled, UploadProgressReport, UploadResult } from "../cloudUploads";
import { trailingTimer } from "../../../ui/trailingTimer";
import { translate } from "../i18n";

/// The window event the host dispatches with a native drop's files (AgentPaneView+ContextMenu.swift).
export const DROP_PUSH_EVENT = "cmux-files-dropped";
/// How long a pushed drop is kept for the page to take: as the host keeps its own record.
const LIFETIME_MS = 5_000;
/// How long after a DOM drop the page waits for its push before it goes on without it (Chromium's
/// push follows the page's drop message by one round trip; an older host never pushes).
export const PUSH_WAIT_MS = 250;

/// One dropped file or folder: its path on this Mac, and for a chat on another machine the host's
/// token for putting it there.
export type PushedItem = { path: string; folder: boolean; token?: string };

type Held = { at: number; id?: string; local: boolean; items: (PushedItem & { taken?: boolean })[] };
let held: Held[] = [];
let lastDrop: { at: number; names: Set<string> } | undefined;
type IgnoredPush = { at: number; id: string };
/// A fallback answer won a DOM drop. A native push for that same drop may still arrive after the
/// answer (Chromium), and must not be left around to satisfy a later same-basename drop.
let ignored: IgnoredPush[] = [];
/// When the last push came: one after the last DOM drop is that drop's (it is not waited for again).
let lastPushAt = -Infinity;
const waiting = new Set<() => void>();

const fresh = () => {
  const now = performance.now();
  let write = 0;
  for (let i = 0; i < held.length; i += 1) {
    const drop = held[i]!;
    if (now - drop.at > LIFETIME_MS) continue;
    for (let j = 0; j < drop.items.length; j += 1) {
      if (!drop.items[j]!.taken) {
        held[write++] = drop;
        break;
      }
    }
  }
  held.length = write;
  write = 0;
  for (let i = 0; i < ignored.length; i += 1) {
    const entry = ignored[i]!;
    if (now - entry.at <= LIFETIME_MS) ignored[write++] = entry;
  }
  ignored.length = write;
};

/// Takes the host's push (the window event's detail).
export function receivePushedDrop(detail: unknown): void {
  const drop = (detail ?? {}) as { id?: unknown; local?: unknown; items?: unknown };
  if (!Array.isArray(drop.items)) return;
  const items: (PushedItem & { taken?: boolean })[] = [];
  for (let i = 0; i < drop.items.length; i += 1) {
    const entry = drop.items[i] as { path?: unknown; folder?: unknown; token?: unknown } | null | undefined;
    const path = entry?.path;
    if (typeof path !== "string" || !path.startsWith("/")) continue;
    const item: PushedItem & { taken?: boolean } = { path, folder: entry?.folder === true };
    if (typeof entry?.token === "string" && entry.token) item.token = entry.token;
    items.push(item);
  }
  if (!items.length) return;
  fresh();
  const at = performance.now();
  // The fallback may have answered before Chromium delivers its native push. Keep that push from
  // becoming a stale record that a later same-basename drop could accidentally take.
  const id = typeof drop.id === "string" && drop.id ? drop.id : undefined;
  if (id) {
    const ignoredAt = ignored.findIndex((entry) => at >= entry.at && entry.id === id);
    if (ignoredAt >= 0) {
      ignored.splice(ignoredAt, 1);
      return;
    }
  }
  lastPushAt = at;
  held.push({ at: lastPushAt, id, local: drop.local === true, items });
  for (const wake of waiting) wake();
}

/// The page took a DOM drop of `files`: their push, if it has not come yet, is waited for.
export function noteDomDrop(files: ArrayLike<File>): void {
  const names = new Set<string>();
  for (let i = 0; i < files.length; i += 1) {
    names.add(files[i]!.name.normalize("NFC"));
  }
  lastDrop = { at: performance.now(), names };
}

/// Forgets every push (tests).
export function clearPushedDrops(): void {
  held = [];
  ignored = [];
  lastDrop = undefined;
  lastPushAt = -Infinity;
}

/// Listens on `target` (the page's window) for the host's push and the page's DOM drops.
export function listenForDropPush(target: EventTarget): void {
  target.addEventListener(DROP_PUSH_EVENT, (event) => receivePushedDrop((event as CustomEvent).detail));
  // Capture: before the composer's own drop handler reads the files.
  target.addEventListener(
    "drop",
    (event) => {
      const files = (event as DragEvent).dataTransfer?.files;
      if (files?.length) noteDomDrop(files);
    },
    true,
  );
}

if (typeof window !== "undefined" && typeof window.addEventListener === "function") listenForDropPush(window);

const TRAILING_SLASHES_RE = /\/+$/;
const basename = (path: string) => {
  const trimmed = path.endsWith("/") ? path.replace(TRAILING_SLASHES_RE, "") : path;
  const slash = trimmed.lastIndexOf("/");
  return slash >= 0 ? trimmed.slice(slash + 1) : trimmed;
};
/// Whether WebKit names the file at `path` `name`: its own name, or `<name>.zip` for a folder.
const named = (path: string, name: string) => {
  const last = basename(path).normalize("NFC");
  const asked = name.normalize("NFC");
  return asked === last || asked === `${last}.zip`;
};

/// The newest local push that holds exactly `files`, in their order, used up; undefined otherwise.
function takeLocal(files: readonly File[]): LinkItem[] | undefined {
  fresh();
  for (let i = held.length - 1; i >= 0; i -= 1) {
    const drop = held[i]!;
    if (!drop.local || drop.items.length !== files.length || drop.items.some((item) => item.taken)) continue;
    const left = [...drop.items];
    const picked: PushedItem[] = [];
    for (const file of files) {
      const at = left.findIndex((item) => named(item.path, file.name));
      if (at < 0) break;
      picked.push(left.splice(at, 1)[0]!);
    }
    if (picked.length !== files.length) continue;
    for (const item of drop.items) item.taken = true;
    // A folder: the host says so, or WebKit named it `<name>.zip`.
    return picked.map((item, index) => ({
      path: item.path,
      folder: item.folder || basename(item.path).normalize("NFC") !== files[index]!.name.normalize("NFC"),
    }));
  }
  return undefined;
}

/// Whether a push for a chat on another machine holds every file of `files`, untaken.
function heldRemote(files: readonly File[]): boolean {
  fresh();
  return held.some(
    (drop) =>
      !drop.local && files.every((file) => drop.items.some((item) => !item.taken && named(item.path, file.name))),
  );
}

/// The newest remote push's untaken item for a file named `name`, used up.
function takeRemote(name: string): PushedItem | undefined {
  fresh();
  for (let i = held.length - 1; i >= 0; i -= 1) {
    const drop = held[i]!;
    if (drop.local) continue;
    const item = drop.items.find((entry) => !entry.taken && entry.token && named(entry.path, name));
    if (item) {
      item.taken = true;
      return item;
    }
  }
  return undefined;
}

/// Resolves when a push comes, or after `ms`; `stop` ends the wait early.
function nextPush(ms: number): Promise<void> {
  return new Promise((resolve) => {
    const wake = () => {
      waiting.delete(wake);
      timer.stop();
      resolve();
    };
    const timer = trailingTimer(wake);
    waiting.add(wake);
    timer.push(ms);
  });
}

/// Where the files of the person's paste on a chat on this Mac are: from the host's push when it
/// already arrived (no request, and no wait when it did not, so clipboard images with no file URLs
/// never pay PUSH_WAIT_MS), else `ask` (`chat.attach.dropped`).
export function pushedPastePaths(
  files: readonly File[],
  ask: () => Promise<KnownPaths | undefined>,
): Promise<KnownPaths | undefined> {
  const now = takeLocal(files);
  if (now) return Promise.resolve(now);
  if (heldRemote(files)) return Promise.resolve(undefined);
  return ask();
}

/// Where the files of the person's drop on a chat on this Mac are: from the host's push when it has
/// come (no request), else the first of the push and `ask` (`chat.attach.dropped`, an older host) to
/// know them. Undefined when neither does.
export function pushedDropPaths(
  files: readonly File[],
  ask: () => Promise<KnownPaths | undefined>,
): Promise<KnownPaths | undefined> {
  const now = takeLocal(files);
  if (now) return Promise.resolve(now);
  // The host pushed these files for a chat on another machine: nothing links, and nothing waits.
  if (heldRemote(files)) return Promise.resolve(undefined);
  return new Promise((resolve) => {
    let done = false;
    let asked = false;
    let waited = false;
    const finish = (items: KnownPaths | undefined) => {
      if (done) return;
      done = true;
      waiting.delete(wake);
      timer.stop();
      resolve(items);
    };
    const wake = () => {
      const items = takeLocal(files);
      if (items) finish(items);
      else if (heldRemote(files)) finish(undefined);
    };
    waiting.add(wake);
    const timer = trailingTimer(() => {
      waited = true;
      if (asked) finish(undefined);
    });
    timer.push(PUSH_WAIT_MS);
    void ask().then(
      (items) => {
        if (done) return;
        asked = true;
        if (items) {
          // The older host answered for this DOM drop. Tombstone the native record by its host
          // identity so a later same-basename drop remains eligible.
          const dropId = (items as KnownPaths).dropId;
          if (typeof dropId === "string" && dropId) ignored.push({ at: performance.now(), id: dropId });
          finish(items);
        }
        // Past the wait, or the drop's push already came and named other files: none come.
        else if (waited || (lastDrop && lastPushAt >= lastDrop.at)) finish(undefined);
      },
      () => {
        if (done) return;
        asked = true;
        if (waited) finish(undefined);
      },
    );
  });
}

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;
type Upload = (files: File[], cancelled?: UploadCancelled, progress?: UploadProgressReport) => Promise<UploadResult>;
/// Codes of a host that cannot put a file from its path: the file goes through the bridge instead.
const NOT_TAKEN = new Set(["unsupported", "native.invalid_request"]);

type Put = { path: string } | { error: string; final?: boolean } | "bridge";

/// Puts the dropped file `file` on the chat's machine from its path on this Mac (the host streams
/// it, off the page). The tile's x cancels it by its token.
async function put(
  call: Call,
  file: File,
  token: string,
  index: number,
  cancelled: UploadCancelled,
  progress?: UploadProgressReport,
): Promise<Put> {
  if (cancelled(index)) return { path: "" };
  const stop = cancelled.subscribe?.(index, () => {
    if (cancelled(index)) void call("chat.upload.cancel", { token }).catch(() => undefined);
  });
  try {
    const reply = (await call("chat.upload.begin", { name: file.name, size: file.size, batchToken: token })) as {
      path?: unknown;
      uploads?: { path?: unknown }[];
    } | null;
    if (cancelled(index)) return { path: "" };
    // As a staged upload's finish answers: `{path}` (a peer), or `{uploads: [{name, path}]}` (Cloud).
    const found = reply?.path ?? (Array.isArray(reply?.uploads) ? reply.uploads[0]?.path : undefined);
    const path = typeof found === "string" && found.startsWith("/") ? found : undefined;
    if (!path) return { error: translate("upload.notCompleted") };
    progress?.(index, 1);
    return { path };
  } catch (error) {
    if (cancelled(index)) return { path: "" };
    const code = (error as { code?: string } | null)?.code ?? "";
    if (NOT_TAKEN.has(code)) return "bridge";
    const message = error instanceof Error ? error.message : String(error);
    return code === "io" ? { error: message, final: true } : { error: message };
  } finally {
    stop?.();
  }
}

/// The chat's upload of `files` (a chat on another machine): each file of the person's drop whose
/// path the host pushed goes from that path (`put`); the rest, and any the host cannot put, through
/// `bridge` (cloudUploads.ts `uploadToMachine`), as before.
const NOOP = () => {};
const RETURN_FALSE = () => false;

export async function uploadDropped(
  files: File[],
  call: Call,
  bridge: Upload,
  cancelled: UploadCancelled = RETURN_FALSE,
  progress?: UploadProgressReport,
): Promise<UploadResult> {
  const tokens: (string | undefined)[] = [];
  for (let i = 0; i < files.length; i += 1) tokens.push(takeRemote(files[i]!.name)?.token);
  // A file of the drop the page just took whose push has not come yet (Chromium): wait for it.
  const recent =
    lastDrop && performance.now() - lastDrop.at <= LIFETIME_MS && lastPushAt < lastDrop.at ? lastDrop.names : undefined;
  const late = () =>
    recent !== undefined && files.some((file, at) => !tokens[at] && recent.has(file.name.normalize("NFC")));
  if (late()) {
    const until = performance.now() + PUSH_WAIT_MS;
    while (late() && performance.now() < until) {
      await nextPush(until - performance.now());
      for (let at = 0; at < files.length; at += 1) {
        if (!tokens[at] && recent?.has(files[at]!.name.normalize("NFC")))
          tokens[at] = takeRemote(files[at]!.name)?.token;
      }
    }
  }
  if (!tokens.some(Boolean)) return bridge(files, cancelled, progress);
  const through = async (indices: number[]): Promise<UploadResult> => {
    if (!indices.length) return { paths: [] };
    const subset = Object.assign((at: number) => cancelled(indices[at]!), {
      subscribe: (at: number, changed: () => void) => cancelled.subscribe?.(indices[at]!, changed) ?? NOOP,
    });
    const batch: File[] = [];
    for (let i = 0; i < indices.length; i += 1) batch.push(files[indices[i]!]!);
    return bridge(batch, subset, progress ? (at, done) => progress(indices[at]!, done) : undefined);
  };
  const paths: string[] = [];
  for (let i = 0; i < files.length; i += 1) paths.push("");
  let failure: { error: string; final?: boolean } | undefined;
  const take = (indices: number[], sent: UploadResult) => {
    if (sent && "paths" in sent) {
      for (let at = 0; at < indices.length; at += 1) paths[indices[at]!] = sent.paths[at] ?? "";
    }
    if (sent && "error" in sent && failure === undefined) {
      failure = sent.final ? { error: sent.error, final: true } : { error: sent.error };
    }
  };
  const unknown: number[] = [];
  const putPromises: (Promise<Put> | undefined)[] = [];
  for (let index = 0; index < files.length; index += 1) {
    const token = tokens[index];
    if (token) putPromises.push(put(call, files[index]!, token, index, cancelled, progress));
    else {
      unknown.push(index);
      putPromises.push(undefined);
    }
  }
  const [puts, rest] = await Promise.all([Promise.all(putPromises), through(unknown)]);
  take(unknown, rest);
  const again: number[] = [];
  for (let index = 0; index < puts.length; index += 1) {
    const made = puts[index];
    if (made === undefined) continue;
    if (made === "bridge") again.push(index);
    else if ("path" in made) paths[index] = made.path;
    else if (failure === undefined) failure = made;
  }
  if (again.length) take(again, await through(again));
  return failure ? { paths, ...failure } : { paths };
}
