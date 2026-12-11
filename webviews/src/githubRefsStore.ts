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
  gr_resolve_group(chat: number, number: number, upto: number, siblings: number, len: number): number;
  gr_ids(chat: number, ptr: number, len: number): number;
  gr_agent(index: number): number;
  gr_export(): number;
  gr_import(ptr: number, len: number): void;
};

/** A `#N` in a reply: its span (UTF-16, a string's indices), number, whether the text wrote no
 *  repository, and the repository the text names (undefined: ask `resolveBare`). */
export type ScannedReference = {
  start: number;
  end: number;
  number: number;
  bare: boolean;
  repository?: string;
  /** The bare numbers of its list (`PRs: #1, #2 and #3`) it resolves with (`resolveBare`). */
  siblings?: readonly number[];
};

/** Where the app-wide part is kept between launches (`owner/repo n n n` lines). */
const SAVED = "cmux.githubRefs.v1";
const SAVE_AFTER_MS = 2_000;
const KNOWN_REPOSITORY = "manaflow-ai/cmux";
/** gr_observe's chat for app-wide only (Rust `u32::MAX`). */
const NO_CHAT = 0xffff_ffff;
/** The most reply texts whose references are kept (a long chat's replies, each scanned once). */
const MAX_SCANNED = 20_000;

let wasm: Exports | undefined;
const encoder = new TextEncoder();
const decoder = new TextDecoder();
/** Each chat's handle (gr_chat_id), so a call passes a number, not a string. */
let chats = new Map<string, number>();
/** Each repository's name by its id, read once. */
let names: string[] = [];
/** Each reply text's references, while the store knows the same repositories (`scannedWith`). */
let scanned = new Map<string, ScannedReference[]>();
let scannedWith = -1;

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

function chatId(chat: string): number {
  instance();
  let id = chats.get(chat);
  if (id === undefined) {
    id = withUtf8(chat, (ptr, len) => wasm!.gr_chat_id(ptr, len));
    chats.set(chat, id);
  }
  return id;
}

function repoName(id: number): string {
  return (names[id] ??= answer(wasm!.gr_repo_name(id)));
}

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

/** Whether `text` can name a repository at all; most rows (a command's output, prose) do not, and
 *  never reach the store. */
export const mayName = (text: string) =>
  /#|github\.com|-R|--repo|agent|session|helper|commit|\bsha\b|started|spawned|\[[\w./-]+ [0-9a-f]{7,40}\]/i.test(text);

/** Reads the texts a chat showed, each at its row (`chat` undefined: app-wide only), in one call;
 *  returns the chat's version after ([`chatVersion`]). */
export function observeTexts(chat: string | undefined, texts: readonly (readonly [number, string])[]): number {
  const id = chat === undefined ? NO_CHAT : chatId(chat);
  let units = 0;
  for (const [, text] of texts) if (mayName(text)) units += 4 + text.length;
  if (!units) return chat === undefined ? 0 : wasm!.gr_chat_version(id);
  instance();
  const version = withUnits(
    units,
    (into) => {
      let at = 0;
      for (const [row, text] of texts) {
        if (!mayName(text)) continue;
        const where = Math.min(row, LAST);
        into[at] = where & 0xffff;
        into[at + 1] = where >>> 16;
        into[at + 2] = text.length & 0xffff;
        into[at + 3] = text.length >>> 16;
        put(into, at + 4, text);
        at += 4 + text.length;
      }
    },
    (ptr, len) => wasm!.gr_observe(id, ptr, len),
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
  return wasm!.gr_chat_version(chatId(chat));
}

/** Forgets what `chat` named, before its rows are read again from the first. */
export function forgetChat(chat: string): void {
  wasm!.gr_forget(chatId(chat));
}

/** The `#N` references in a reply's `text`, in order; a text read before is answered from memory
 *  while the store knows the same repositories (a short name changes only when it learns one). */
export function scanReferences(text: string): ScannedReference[] {
  if (!text.includes("#")) return [];
  const exports = instance();
  const known = exports.gr_repo_count();
  if (known !== scannedWith || scanned.size > MAX_SCANNED) {
    scanned = new Map();
    scannedWith = known;
  }
  const kept = scanned.get(text);
  if (kept) return kept;
  const count = withUnits(
    text.length,
    (into) => put(into, 0, text),
    (ptr, len) => exports.gr_scan(ptr, len),
  );
  const out: ScannedReference[] = [];
  const fields = new Uint32Array(exports.memory.buffer, exports.gr_out32_ptr(), count * 7);
  const groups: number[] = [];
  for (let at = 0; at < fields.length; at += 7) {
    const repo = fields[at + 5]!;
    groups.push(fields[at + 6]!);
    out.push({
      start: fields[at]!,
      end: fields[at + 1]!,
      number: fields[at + 2]! + fields[at + 3]! * 0x1_0000_0000,
      bare: fields[at + 4] === 1,
      ...(repo ? { repository: repoName(repo - 1) } : {}),
    });
  }
  // Each open bare number's list: the open bare numbers of its group, shared by them.
  const lists = new Map<number, number[]>();
  out.forEach((ref, index) => {
    if (!ref.bare || ref.repository) return;
    const group = groups[index]!;
    let list = lists.get(group);
    if (!list) lists.set(group, (list = []));
    list.push(ref.number);
  });
  out.forEach((ref, index) => {
    const list = lists.get(groups[index]!);
    if (list && list.length > 1 && ref.bare && !ref.repository) ref.siblings = list;
  });
  scanned.set(text, out);
  return out;
}

/** The repository a bare `#n` in the turn ending at row `upto` means in `chat` (what the chat
 *  named up to there), or undefined (it stays text). */
export function resolveBare(
  chat: string | undefined,
  number: number,
  upto = LAST,
  siblings?: readonly number[],
): string | undefined {
  if (chat === undefined) return undefined;
  const id = chatId(chat);
  const where = Math.min(upto, LAST);
  const repo = siblings?.length
    ? withUnits(
        siblings.length * 4,
        (into) =>
          siblings.forEach((n, at) => {
            // Four 16-bit parts, lowest first: GitHub's numbers are under 2^53.
            for (let part = 0; part < 4; part++) into[at * 4 + part] = Math.floor(n / 2 ** (16 * part)) & 0xffff;
          }),
        (ptr, len) => wasm!.gr_resolve_group(id, number, where, ptr, len),
      )
    : wasm!.gr_resolve(id, number, where);
  return repo ? repoName(repo - 1) : undefined;
}

/** A commit or an agent in a reply's text (Rust `Store::prose_ids`): a hex word links only when
 *  the store saw it as a commit or the words before it say so ("commit", "sha", "merged"), and an
 *  id the chat's tool results named as a helper or session is that agent, never GitHub (Leo
 *  2026-12-10: "this shouldn't be linked to the github then. linking to helpers maybe can be
 *  special? idk"). */
export type TextId =
  | { start: number; end: number; kind: "commit"; repository?: string }
  | { start: number; end: number; kind: "agent"; agent: string };

/** Each chat's ids per text, while the chat names the same things (`chatVersion`). */
let idsByChat = new Map<number, { version: number; texts: Map<string, TextId[]> }>();

/** The commits and agents in `text` as `chat` reads it (undefined: no chat, only the app's). */
export function textIds(chat: string | undefined, text: string): TextId[] {
  const exports = instance();
  const id = chat === undefined ? NO_CHAT : chatId(chat);
  const version = chat === undefined ? exports.gr_repo_count() : exports.gr_chat_version(id);
  let kept = idsByChat.get(id);
  if (!kept || kept.version !== version || kept.texts.size > MAX_SCANNED) {
    kept = { version, texts: new Map() };
    idsByChat.set(id, kept);
  }
  const known = kept.texts.get(text);
  if (known) return known;
  const count = withUnits(
    text.length,
    (into) => put(into, 0, text),
    (ptr, len) => exports.gr_ids(id, ptr, len),
  );
  const fields = Array.from(new Uint32Array(exports.memory.buffer, exports.gr_out32_ptr(), count * 4));
  const out: TextId[] = [];
  for (let at = 0; at < fields.length; at += 4) {
    const [start, end, kind, value] = [fields[at]!, fields[at + 1]!, fields[at + 2]!, fields[at + 3]!];
    if (kind === 2) out.push({ start, end, kind: "agent", agent: answer(exports.gr_agent(value)) });
    else out.push({ start, end, kind: "commit", ...(value ? { repository: repoName(value - 1) } : {}) });
  }
  kept.texts.set(text, out);
  return out;
}

/** Forgets everything (tests). */
export function resetGithubRefs(): void {
  wasm = undefined;
  chats = new Map();
  names = [];
  scanned = new Map();
  scannedWith = -1;
  idsByChat = new Map();
  if (saveTimer !== undefined) clearTimeout(saveTimer);
  saveTimer = undefined;
}

/** Forgets the scanned texts, so the next scan reads each again (benches). */
export function forgetScans(): void {
  scanned = new Map();
}
