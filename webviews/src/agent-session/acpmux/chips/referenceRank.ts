// Which repository a bare `#N` means, by what its sentence says (Leo 2026-12-05: "honestly cant we
// have fast semantic search?"). The index and the ranking are Rust (cmux-tui crate
// cmux-reference-rank, built to reference_rank.wasm by scripts/build-reference-rank-wasm.sh): each
// pull request the chips' cache reads (referenceExistence.ts) is put in with its title and branch,
// and a chip whose number two or more candidate repositories have asks which one its sentence
// matches best, synchronously (microseconds). The wasm loads in the background on the first ask;
// until then, or when it can't load, the chips keep the transcript's order (bareReferences.ts rule
// c), and each chip draws again when it has loaded (useReferenceRankVersion).
import { useSyncExternalStore } from "react";

type Exports = {
  memory: WebAssembly.Memory;
  rr_alloc(len: number): number;
  rr_put(ptr: number, len: number, cap: number): void;
  rr_rank(ptr: number, len: number, cap: number): number;
  rr_named(ptr: number, len: number, cap: number): number;
  rr_out_ptr(): number;
  rr_out_len(): number;
};

let wasm: Exports | undefined;
let loading = false;
/** Puts made before the wasm loaded, put in when it does (the newest MAX_WAITING). */
let waiting: string[] = [];
const MAX_WAITING = 4_000;
let version = 0;
let bumping = false;
const listeners = new Set<() => void>();
const encoder = new TextEncoder();
const decoder = new TextDecoder();

function bump() {
  if (bumping) return;
  bumping = true;
  queueMicrotask(() => {
    bumping = false;
    version += 1;
    for (const listener of listeners) listener();
  });
}

function call(fn: (ptr: number, len: number, cap: number) => unknown, text: string) {
  const bytes = encoder.encode(text);
  const cap = Math.max(1, bytes.length);
  const ptr = wasm!.rr_alloc(cap);
  new Uint8Array(wasm!.memory.buffer, ptr, bytes.length).set(bytes);
  return fn(ptr, bytes.length, cap);
}

const lines = () =>
  decoder
    .decode(new Uint8Array(wasm!.memory.buffer, wasm!.rr_out_ptr(), wasm!.rr_out_len()))
    .split("\n")
    .filter(Boolean);

/** Uses an instantiated reference_rank.wasm (tests pass one read from disk); the first one stays. */
export function setReferenceRankInstance(instance: WebAssembly.Instance): void {
  if (wasm) return;
  wasm = instance.exports as unknown as Exports;
  for (const line of waiting) call(wasm.rr_put, line);
  waiting = [];
  bump();
}

function load() {
  if (wasm || loading || typeof fetch !== "function" || typeof WebAssembly === "undefined") return;
  loading = true;
  void WebAssembly.instantiateStreaming(fetch(new URL("./reference_rank.wasm", import.meta.url)))
    .then((module) => setReferenceRankInstance(module.instance))
    .catch(() => undefined);
}

const clean = (text: string) => text.replace(/[\t\n\r]/g, " ").replaceAll("\u001f", " ");

/** Keeps `repository`'s pull request `number` with its title and branch. */
export function putPullRequest(repository: string, number: number, words: string): void {
  const line = `${clean(repository)}\t${number}\t${clean(words).slice(0, 600)}`;
  if (wasm) {
    call(wasm.rr_put, line);
    bump();
    return;
  }
  waiting.push(line);
  if (waiting.length > MAX_WAITING) waiting = waiting.slice(-MAX_WAITING);
  load();
}

/** `candidates` that have pull request `number`, best match for `sentence` first; undefined until
 *  the wasm has loaded. */
export function rankRepositories(
  sentence: string,
  number: number,
  candidates: readonly string[],
): string[] | undefined {
  if (!wasm) {
    load();
    return undefined;
  }
  call(wasm.rr_rank, `${number}\t${candidates.map(clean).join("\x1f")}\t${clean(sentence)}`);
  return lines().map((line) => line.split("\t")[0]!);
}

/** The `repositories` `sentence` names by name (`hq #48596`: cmuxterm-hq); empty until loaded. */
export function repositoriesNamedIn(sentence: string, repositories: readonly string[]): string[] {
  if (!repositories.length) return [];
  if (!wasm) {
    load();
    return [];
  }
  call(wasm.rr_named, `${clean(sentence)}\t${repositories.map(clean).join("\x1f")}`);
  return lines();
}

/** The sentence around `[start, end)` of `text`: from the last `.`, `!`, `?` or line break before
 *  it to the next after it, at most 240 characters each side. */
export function sentenceAround(text: string, start: number, end: number): string {
  let from = Math.max(0, start - 240);
  for (let at = start - 1; at >= from; at--)
    if (/[\n!?]/.test(text[at]!) || (text[at] === "." && /\s/.test(text[at + 1] ?? ""))) {
      from = at + 1;
      break;
    }
  let to = Math.min(text.length, end + 240);
  for (let at = end; at < to; at++)
    if (/[\n!?]/.test(text[at]!) || (text[at] === "." && /\s|$/.test(text[at + 1] ?? ""))) {
      to = at;
      break;
    }
  return text.slice(from, to);
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};
const read = () => version;

/** Changes when the wasm loads or learns a pull request, so a chip ranks again. */
export function useReferenceRankVersion(): number {
  return useSyncExternalStore(subscribe, read, read);
}
