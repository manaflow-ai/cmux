// The chat's known GitHub references (Leo 2026-12-09: "we ought to have like a known db of github
// link refernces either per chat or across the app. while making sure it's performance, of
// course"). The store and its rules are Rust (cmux-tui crate cmux-github-refs, inlined as wasm in
// githubRefs.wasm.ts): this file only moves strings in and out and saves the app-wide part.
//
// - `observeText(chat, text)`: what a row shows (a reply, a command and its output) becomes evidence:
//   addresses, `owner/repo#N`, `-R owner/repo`. Short names (`hq`, `infra`, `cmux-ci`) come from the
//   repositories seen, never a list in the app.
// - `scanReferences(text)`: the `#N` references in a reply, each with the repository its text names
//   (`cmux-infra #3580 and #3095` both cmux-infra's), or none for `resolveBare`.
// - `resolveBare(chat, n)`: what this chat named `#n` with, else its folder's remote, else nothing:
//   a number is never bound to a repository without evidence (Leo: "this was erroneously marked hq
//   instead of infra"; "like this became cmux instead of cmuxterm-hq for some reason").
import { GITHUB_REFS_WASM } from "./githubRefs.wasm";

type Exports = {
  memory: WebAssembly.Memory;
  gr_alloc(bytes: number): number;
  gr_free(ptr: number, bytes: number): void;
  gr_out_ptr(): number;
  gr_chat(chat: number, chatLen: number, folder: number, folderLen: number): void;
  gr_repo(ptr: number, len: number): void;
  gr_observe(chat: number, chatLen: number, text: number, len: number, at: number): void;
  gr_forget(chat: number, chatLen: number): void;
  gr_scan(ptr: number, len: number): number;
  gr_resolve(chat: number, chatLen: number, number: number, upto: number): number;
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

let wasm: Exports | undefined;
const encoder = new TextEncoder();
const decoder = new TextDecoder();

function instance(): Exports {
  if (wasm) return wasm;
  const bytes = Uint8Array.from(atob(GITHUB_REFS_WASM), (c) => c.charCodeAt(0));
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

function withUtf16<T>(text: string, run: (ptr: number, len: number) => T): T {
  const exports = wasm!;
  const size = Math.max(text.length * 2, 2);
  const ptr = exports.gr_alloc(size);
  const units = new Uint16Array(exports.memory.buffer, ptr, text.length);
  for (let at = 0; at < text.length; at++) units[at] = text.charCodeAt(at);
  try {
    return run(ptr, text.length);
  } finally {
    exports.gr_free(ptr, size);
  }
}

const answer = (len: number) =>
  len ? decoder.decode(new Uint8Array(wasm!.memory.buffer, wasm!.gr_out_ptr(), len)) : "";

let saveTimer: ReturnType<typeof setTimeout> | undefined;
/** Saves the app-wide part a while after it changed (one write for a burst of rows). */
function scheduleSave() {
  if (saveTimer !== undefined || !storage()) return;
  saveTimer = setTimeout(() => {
    saveTimer = undefined;
    const saved = answer(instance().gr_export());
    if (saved) storage()?.setItem(SAVED, saved);
  }, SAVE_AFTER_MS);
}

/** A chat's folder remote (`owner/repo`), or none. */
export function setChatFolder(chat: string, folder: string | undefined): void {
  instance();
  withUtf8(chat, (c, cl) => withUtf8(folder ?? "", (f, fl) => wasm!.gr_chat(c, cl, f, fl)));
}

/** A repository this machine has (a folder's remote). */
export function rememberRepository(repository: string): void {
  instance();
  withUtf8(repository, (ptr, len) => wasm!.gr_repo(ptr, len));
  scheduleSave();
}

/** Where nothing bounds a read (Rust's `u32::MAX`). */
const LAST = 0xffff_ffff;

/** Reads `text` a chat showed at row `at` into its evidence (`chat` undefined: app-wide only). */
export function observeText(chat: string | undefined, text: string, at = LAST): void {
  if (!/#|github\.com|-R|--repo/.test(text)) return;
  instance();
  withUtf8(chat ?? "", (c, cl) => withUtf16(text, (t, tl) => wasm!.gr_observe(c, cl, t, tl, at)));
  scheduleSave();
}

/** Forgets what `chat` named, before its rows are read again from the first. */
export function forgetChat(chat: string): void {
  instance();
  withUtf8(chat, (ptr, len) => wasm!.gr_forget(ptr, len));
}

/** The `#N` references in a reply's `text`, in order. */
export function scanReferences(text: string): ScannedReference[] {
  if (!text.includes("#")) return [];
  instance();
  const lines = answer(withUtf16(text, (ptr, len) => wasm!.gr_scan(ptr, len)));
  const out: ScannedReference[] = [];
  for (const line of lines.split("\n")) {
    if (!line) continue;
    const [start, end, number, bare, repository] = line.split(" ");
    out.push({
      start: Number(start),
      end: Number(end),
      number: Number(number),
      bare: bare === "1",
      ...(repository && repository !== "-" ? { repository } : {}),
    });
  }
  return out;
}

/** The repository a bare `#n` in the turn ending at row `upto` means in `chat` (what the chat
 *  named up to there), or undefined (it stays text). */
export function resolveBare(chat: string | undefined, number: number, upto = LAST): string | undefined {
  if (chat === undefined) return undefined;
  instance();
  return answer(withUtf8(chat, (ptr, len) => wasm!.gr_resolve(ptr, len, number, Math.min(upto, LAST)))) || undefined;
}

/** Forgets everything (tests). */
export function resetGithubRefs(): void {
  wasm = undefined;
  if (saveTimer !== undefined) clearTimeout(saveTimer);
  saveTimer = undefined;
}
