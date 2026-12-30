// The chat's known GitHub references (Leo 2026-12-09: "we ought to have like a known db of github
// link refernces either per chat or across the app. while making sure it's performance, of
// course"). The store and its rules are Rust (cmux-tui crate cmux-github-refs, inlined as wasm in
// githubRefs.wasm.ts): this file only moves strings in and out and saves the app-wide part. A chat
// is a number to the store, a batch of rows is one call, and a reply's references are scanned once.
//
// - `observeText(chat, text)`: what a row shows (a reply, a command and its output) becomes evidence:
//   addresses, `owner/repo#N`, `-R owner/repo`. Short names (`hq`, `infra`, `cmux-ci`) come from the
//   repositories seen, never a list in the app.
// - `scanReferences(text)`: the `#N` references in a reply, each with the repository its text names
//   (`cmux-infra #3580 and #3095` both cmux-infra's), or none for `resolveBare`.
// - `resolveBare(chat, n)`: what this chat named `#n` with, else its folder's remote, else nothing:
//   a number is never bound to a repository without evidence (Leo: "this was erroneously marked hq
//   instead of infra"; "like this became cmux instead of cmuxterm-hq for some reason").
import { utf8Decoder, utf8Encoder } from "./ui/utf8";
import { isPageHidden, onPageVisibilityChange } from "./ui/visibleInterval";
import { GITHUB_REFS_WASM } from "./githubRefs.wasm";

type Exports = {
  memory: WebAssembly.Memory;
  gr_alloc(bytes: number): number;
  gr_free(ptr: number, bytes: number): void;
  gr_out_ptr(): number;
  gr_out32_ptr(): number;
  gr_chat_id(ptr: number, len: number): number;
  gr_chat(chat: number, folder: number, folderLen: number): void;
  gr_repo(ptr: number, len: number): void;
  gr_observe(chat: number, batch: number, len: number): number;
  gr_chat_version(chat: number): number;
  gr_repo_count(): number;
  gr_forget(chat: number): void;
  gr_scan(ptr: number, len: number): number;
  gr_repo_name(id: number): number;
  gr_resolve(chat: number, number: number, upto: number): number;
  gr_in_range(ptr: number, len: number, number: number): number;
  gr_export(): number;
  gr_import(ptr: number, len: number): void;
};

/** A `#N` in a reply: its span (UTF-16, a string's indices), number, whether the text wrote no
 *  repository, and the repository the text names (undefined: ask `resolveBare`). */
export type ScannedReference = { start: number; end: number; number: number; bare: boolean; repository?: string };

/** Where the app-wide part is kept between launches (`owner/repo n n n` lines). */
const SAVED = "cmux.githubRefs.v1";
const SAVE_AFTER_MS = 2_000;
const KNOWN_REPOSITORY = "manaflow-ai/cmux";
/** gr_observe's chat for app-wide only (Rust `u32::MAX`). */
const NO_CHAT = 0xffff_ffff;
/** Scan cache bounds: cap by entry count, total UTF-16 key characters (~4 MiB max), and per-entry
 *  key size so streaming deltas and large pastes cannot pin hundreds of megabytes in a long-lived
 *  renderer. */
export const MAX_SCANNED_ENTRIES = 4_096;
export const MAX_SCANNED_CHARS = 2_000_000;
export const MAX_SCANNED_ENTRY_CHARS = 65_536;
/** Most chats kept simultaneously in the per-chat store (and recycled WASM slots), in LRU order.
 *  Re-opening an evicted chat re-reads its rows via `bareReferences.ts` `setReferenceChat`. */
export const MAX_CHATS = 64;

let wasm: Exports | undefined;
const encoder = utf8Encoder;
const decoder = utf8Decoder;
/** Each tracked chat's WASM handle in LRU order (oldest first), capped at `MAX_CHATS`. */
let chats = new Map<string, number>();
/** Number of synthetic WASM chat slots allocated so far (never exceeds `MAX_CHATS`). */
let nextChatSlot = 0;
/** Each repository's name by its id, read once. */
let names: string[] = [];
/** Each reply text's references in LRU order (oldest first), while the store knows the same
 *  repositories (`scannedWith`). */
let scanned = new Map<string, ScannedReference[]>();
let scannedChars = 0;
let scannedWith = -1;

function instance(): Exports {
  if (wasm) return wasm;
  const binary = atob(GITHUB_REFS_WASM);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
  // 70 KB: compiled at once, so the first reply draws its links (WebKit compiles any size on the page).
  wasm = new WebAssembly.Instance(new WebAssembly.Module(bytes), {}).exports as unknown as Exports;
  const saved = storage()?.getItem(SAVED);
  if (saved) withUtf8(saved, (ptr, len) => wasm!.gr_import(ptr, len));
  // cmux's own repository, which every user of the app has reason to name (`cmux#12`).
  withUtf8(KNOWN_REPOSITORY, (ptr, len) => wasm!.gr_repo(ptr, len));
  return wasm;
}

function storage(): Storage | undefined {
  try {
    return globalThis.localStorage;
  } catch {
    return undefined;
  }
}

function withUtf8<T>(text: string, run: (ptr: number, len: number) => T): T {
  const exports = wasm!;
  const bytes = encoder.encode(text);
  const size = Math.max(bytes.length, 1);
  const ptr = exports.gr_alloc(size);
  new Uint8Array(exports.memory.buffer, ptr, bytes.length).set(bytes);
  try {
    return run(ptr, bytes.length);
  } finally {
    exports.gr_free(ptr, size);
  }
}

/** Writes `units` UTF-16 units from `fill` into wasm memory for `run`. */
function withUnits<T>(units: number, fill: (into: Uint16Array) => void, run: (ptr: number, len: number) => T): T {
  const exports = wasm!;
  const size = Math.max(units * 2, 2);
  const ptr = exports.gr_alloc(size);
  fill(new Uint16Array(exports.memory.buffer, ptr, units));
  try {
    return run(ptr, units);
  } finally {
    exports.gr_free(ptr, size);
  }
}

function put(into: Uint16Array, at: number, text: string): void {
  for (let index = 0; index < text.length; index++) into[at + index] = text.charCodeAt(index);
}

const answer = (len: number) =>
  len ? decoder.decode(new Uint8Array(wasm!.memory.buffer, wasm!.gr_out_ptr(), len)) : "";

function touchChat(chat: string): number | undefined {
  const id = chats.get(chat);
  if (id === undefined) return undefined;
  chats.delete(chat);
  chats.set(chat, id);
  return id;
}

function chatId(chat: string): number {
  const exports = instance();
  const existing = touchChat(chat);
  if (existing !== undefined) return existing;
  let id: number;
  if (chats.size >= MAX_CHATS) {
    const [oldestChat, recycledId] = chats.entries().next().value!;
    chats.delete(oldestChat);
    // Wipe the evicted chat's evidence and folder before rebinding the slot to `chat`.
    exports.gr_forget(recycledId);
    withUtf8("", (ptr, len) => exports.gr_chat(recycledId, ptr, len));
    id = recycledId;
  } else {
    // Synthetic slot key keeps WASM's `chat_ids` map capped at MAX_CHATS short keys and prevents
    // recycled slots from ever colliding with a previously evicted chat name.
    const slotName = `s${nextChatSlot++}`;
    id = withUtf8(slotName, (ptr, len) => exports.gr_chat_id(ptr, len));
  }
  chats.set(chat, id);
  return id;
}

function repoName(id: number): string {
  return (names[id] ??= answer(wasm!.gr_repo_name(id)));
}

let saveTimer: ReturnType<typeof setTimeout> | undefined;
let savePending = false;
let saveStart = 0;
let unsubscribeSaveVisibility: (() => void) | undefined;

function clearPendingSave(): void {
  savePending = false;
  unsubscribeSaveVisibility?.();
  unsubscribeSaveVisibility = undefined;
  if (saveTimer !== undefined) {
    clearTimeout(saveTimer);
    saveTimer = undefined;
  }
}

function flushSave(): void {
  clearPendingSave();
  const saved = answer(instance().gr_export());
  const store = storage();
  if (saved && store) {
    try {
      if (store.getItem(SAVED) !== saved) store.setItem(SAVED, saved);
    } catch {}
  }
}

function armSave(now = Date.now(), initial = false): void {
  if (!savePending || saveTimer !== undefined || isPageHidden()) return;
  const remaining = Math.max(0, SAVE_AFTER_MS - Math.max(0, now - saveStart));
  if (remaining === 0 && !initial) return flushSave();
  // timeout: debounce githubRefs localStorage export while visible (hibernates while hidden).
  saveTimer = setTimeout(() => {
    saveTimer = undefined;
    if (savePending && !isPageHidden()) flushSave();
  }, remaining);
}

/** Saves the app-wide part a while after it changed (one write for a burst of rows). */
function scheduleSave() {
  if (savePending || !storage()) return;
  savePending = true;
  saveStart = Date.now();
  armSave(saveStart, true);
  if (savePending && !unsubscribeSaveVisibility) {
    unsubscribeSaveVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (saveTimer !== undefined) {
          clearTimeout(saveTimer);
          saveTimer = undefined;
        }
        return;
      }
      armSave();
    });
  }
}

/** A chat's folder remote (`owner/repo`), or none. */
export function setChatFolder(chat: string, folder: string | undefined): void {
  if (folder === undefined && !chats.has(chat)) return;
  const id = chatId(chat);
  withUtf8(folder ?? "", (ptr, len) => wasm!.gr_chat(id, ptr, len));
}

/** A repository this machine has (a folder's remote). */
export function rememberRepository(repository: string): void {
  instance();
  withUtf8(repository, (ptr, len) => wasm!.gr_repo(ptr, len));
  scheduleSave();
}

/** Where nothing bounds a read (Rust's `u32::MAX`). */
const LAST = 0xffff_ffff;

const MAY_NAME_RE = /#|github\.com|-R|--repo/;

/** Whether `text` can name a repository at all; most rows (a command's output, prose) do not, and
 *  never reach the store. */
export const mayName = (text: string) => MAY_NAME_RE.test(text);

/** Reads the texts a chat showed, each at its row (`chat` undefined: app-wide only), in one call;
 *  returns the chat's version after ([`chatVersion`]). */
export function observeTexts(chat: string | undefined, texts: readonly (readonly [number, string])[]): number {
  let units = 0;
  let matching: (readonly [number, string])[] | undefined;
  for (let i = 0; i < texts.length; i += 1) {
    const entry = texts[i]!;
    if (!MAY_NAME_RE.test(entry[1])) continue;
    if (!matching) matching = [];
    matching.push(entry);
    units += 4 + entry[1].length;
  }
  if (!matching) return chat === undefined ? 0 : chatVersion(chat);
  const exports = instance();
  const id = chat === undefined ? NO_CHAT : chatId(chat);
  const version = withUnits(
    units,
    (into) => {
      let at = 0;
      for (let i = 0; i < matching.length; i += 1) {
        const [row, text] = matching[i]!;
        const where = Math.min(row, LAST);
        into[at] = where & 0xffff;
        into[at + 1] = where >>> 16;
        into[at + 2] = text.length & 0xffff;
        into[at + 3] = text.length >>> 16;
        put(into, at + 4, text);
        at += 4 + text.length;
      }
    },
    (ptr, len) => exports.gr_observe(id, ptr, len),
  );
  scheduleSave();
  return version;
}

/** Reads `text` a chat showed at row `at` into its evidence (`chat` undefined: app-wide only). */
export function observeText(chat: string | undefined, text: string, at = LAST): void {
  observeTexts(chat, [[at, text]]);
}

/** How many times what `chat` named changed: the same number, the same links. */
export function chatVersion(chat: string): number {
  const id = touchChat(chat);
  if (id === undefined || !wasm) return 0;
  return wasm.gr_chat_version(id);
}

/** Forgets what `chat` named, before its rows are read again from the first. */
export function forgetChat(chat: string): void {
  const id = chats.get(chat);
  if (id === undefined || !wasm) return;
  wasm.gr_forget(id);
}

/** The `#N` references in a reply's `text`, in order; a text read before is answered from memory
 *  while the store knows the same repositories (a short name changes only when it learns one). */
export function scanReferences(text: string): ScannedReference[] {
  if (!text.includes("#")) return [];
  const exports = instance();
  const known = exports.gr_repo_count();
  if (known !== scannedWith) {
    scanned = new Map();
    scannedChars = 0;
    scannedWith = known;
  }
  const kept = scanned.get(text);
  if (kept) {
    scanned.delete(text);
    scanned.set(text, kept);
    return kept;
  }
  const count = withUnits(
    text.length,
    (into) => put(into, 0, text),
    (ptr, len) => exports.gr_scan(ptr, len),
  );
  const out: ScannedReference[] = [];
  if (count > 0) {
    const fields = new Uint32Array(exports.memory.buffer, exports.gr_out32_ptr(), count * 6);
    for (let at = 0; at < fields.length; at += 6) {
      const repo = fields[at + 5]!;
      out.push({
        start: fields[at]!,
        end: fields[at + 1]!,
        number: fields[at + 2]! + fields[at + 3]! * 0x1_0000_0000,
        bare: fields[at + 4] === 1,
        ...(repo ? { repository: repoName(repo - 1) } : {}),
      });
    }
  }
  if (text.length <= MAX_SCANNED_ENTRY_CHARS) {
    scanned.set(text, out);
    scannedChars += text.length;
    while (scanned.size > MAX_SCANNED_ENTRIES || (scannedChars > MAX_SCANNED_CHARS && scanned.size > 1)) {
      const oldest = scanned.keys().next().value!;
      scanned.delete(oldest);
      scannedChars -= oldest.length;
    }
  }
  return out;
}

/** The repository a bare `#n` in the turn ending at row `upto` means in `chat` (what the chat
 *  named up to there), or undefined (it stays text). */
export function resolveBare(chat: string | undefined, number: number, upto = LAST): string | undefined {
  if (chat === undefined) return undefined;
  const id = touchChat(chat);
  if (id === undefined || !wasm) return undefined;
  const repo = wasm.gr_resolve(id, number, Math.min(upto, LAST));
  return repo ? repoName(repo - 1) : undefined;
}

/** Whether a bare `#n` is plausible for `repository` given the largest PR/issue number observed
 *  for `repository` across chats (Rust `Store::in_repo_range_name`). */
export function inRepoRange(repository: string, number: number): boolean {
  instance();
  return withUtf8(repository, (ptr, len) => wasm!.gr_in_range(ptr, len, number) !== 0);
}

/** Forgets everything (tests). */
export function resetGithubRefs(): void {
  wasm = undefined;
  chats = new Map();
  nextChatSlot = 0;
  names = [];
  scanned = new Map();
  scannedChars = 0;
  scannedWith = -1;
  clearPendingSave();
}

/** Forgets the scanned texts, so the next scan reads each again (benches). */
export function forgetScans(): void {
  scanned = new Map();
  scannedChars = 0;
}

/** Current occupancy of the scan cache (entries and total UTF-16 key characters), for tests. */
export function scannedCacheStats(): { entries: number; chars: number } {
  return { entries: scanned.size, chars: scannedChars };
}

/** Current occupancy of the per-chat store (tracked chats and allocated WASM slots), for tests. */
export function chatCacheStats(): { chats: number; wasmSlots: number } {
  return { chats: chats.size, wasmSlots: nextChatSlot };
}
