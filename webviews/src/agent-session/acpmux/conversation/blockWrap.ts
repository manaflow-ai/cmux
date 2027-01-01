// Whether a transcript block (an edit's diff, a command's Shell block, a call's output) wraps its
// long lines. Each kind of block has its own choice: prose (a Markdown or text file) wraps by
// default, and code does not. A call's output wraps down unless it is a table: Leo, 2026-11-11, on a
// Shell card whose one long output line ran off the right edge: "shouldn't this be... not
// horizontally scrolled? as in, it goes down instead of to the right?" A table (`ps`, `ls -l`, a
// test summary) keeps each printed row on its own line, columns aligned, the block scrolling
// sideways for what runs past (Leo, 2026-11-04, on a Shell card's folded `ps` output: "why isn't
// this just prettified by default?"); `outputWraps` tells the two apart. The wrap button in a
// block's header flips its kind's choice for every block of that kind, and the choice is the
// viewer's, kept in localStorage across chats and panes (in step by the `storage` event); until the
// viewer picks, each output block follows its own shape.
import { useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

export type BlockKind = "prose" | "code" | "output";

const DEFAULTS: Readonly<Record<BlockKind, boolean>> = { prose: true, code: false, output: true };
const KEY = "cmux.agentPane.blockWrap";
/// Each kind's field in storage. Output's choice was made against one fixed default (aligned, until
/// 2026-11-11); its field is new, so that choice does not pin every block to it now that output
/// follows its shape.
const FIELD: Readonly<Record<BlockKind, string>> = { prose: "prose", code: "code", output: "outputByShape" };

/// The lines `outputWraps` reads: enough for a table's header and rows, never a whole huge log.
const SHAPE_LINES = 200;
/// A table's column gap: two or more spaces, or a tab, between two printed characters (leading
/// indentation is not a gap). Box-drawing characters draw a tree or a diagram, which wrapping breaks.
const COLUMN_GAP = /\S(?: {2,}|\t+)\S|[\u2500-\u257f]/;

/// Whether an output block wraps until the viewer picks: everything but a table, which is at least
/// two rows with a column gap, and at least half its printed rows.
const WS_CHAR_RE = /\s/;

function hasNonWhitespace(text: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    const code = text.charCodeAt(i);
    if (code < 128) {
      if (code !== 32 && code !== 9 && code !== 13 && code !== 11 && code !== 12 && code !== 10) return true;
    } else if (!WS_CHAR_RE.test(text[i]!)) {
      return true;
    }
  }
  return false;
}

export function outputWraps(text: string | undefined): boolean {
  if (!text) return true;
  let rows = 0;
  let gapped = 0;
  let start = 0;
  const len = text.length;
  for (let read = 0; read < SHAPE_LINES && start <= len; read++) {
    const end = text.indexOf("\n", start);
    const lineEnd = end < 0 ? len : end;
    if (hasNonWhitespace(text, start, lineEnd)) {
      rows++;
      if (COLUMN_GAP.test(text.slice(start, lineEnd))) gapped++;
    }
    if (end < 0) break;
    start = end + 1;
  }
  return !(gapped >= 2 && gapped * 2 >= rows);
}

/// Files read as prose: wrapped by default, with a hanging indent.
const PROSE = new Set(["md", "markdown", "mdx", "txt", "text", "rst", "adoc", "asciidoc", "org", "tex"]);

/// The kind of an edit's block, from its file's name.
export function fileBlockKind(path: string): BlockKind {
  const slash = path.lastIndexOf("/");
  const name = slash >= 0 ? path.slice(slash + 1) : path;
  const dot = name.lastIndexOf(".");
  return dot > 0 && PROSE.has(name.slice(dot + 1).toLowerCase()) ? "prose" : "code";
}

type Choices = Readonly<Partial<Record<BlockKind, boolean>>>;

const KINDS: readonly BlockKind[] = ["prose", "code", "output"];
const EMPTY_CHOICES: Choices = {};
let cachedStorage: { raw: string | null; choices: Choices } | undefined;

function readRaw(): string | null {
  try {
    return globalThis.localStorage?.getItem(KEY) ?? null;
  } catch {
    return null;
  }
}

function read(): Choices {
  try {
    const raw = globalThis.localStorage?.getItem(KEY) ?? null;
    if (cachedStorage && cachedStorage.raw === raw) return cachedStorage.choices;
    if (raw === null) {
      cachedStorage = { raw: null, choices: EMPTY_CHOICES };
      return EMPTY_CHOICES;
    }
    const value: unknown = JSON.parse(raw);
    const choices: Partial<Record<BlockKind, boolean>> = {};
    if (value && typeof value === "object") {
      for (let i = 0; i < KINDS.length; i += 1) {
        const kind = KINDS[i]!;
        const choice = (value as Record<string, unknown>)[FIELD[kind]];
        if (typeof choice === "boolean") choices[kind] = choice;
      }
    }
    cachedStorage = { raw, choices };
    return choices;
  } catch {
    return EMPTY_CHOICES;
  }
}

/// The page's copy, for a page with no storage (a private window); storage's when there is one.
let fallback: Choices = EMPTY_CHOICES;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = [...listeners];
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}

let storageAttached = false;
let stopVisibility: (() => void) | undefined;
let hiddenRaw: string | null | undefined;

function current(): Choices {
  try {
    return globalThis.localStorage ? read() : fallback;
  } catch {
    return fallback;
  }
}

const onStorage = (event: StorageEvent) => {
  if (event.key !== null && event.key !== KEY) return;
  cachedStorage = undefined;
  notifyListeners();
};

function attachStorage() {
  if (storageAttached) return;
  globalThis.addEventListener?.("storage", onStorage);
  storageAttached = true;
}

function detachStorage() {
  if (!storageAttached) return;
  globalThis.removeEventListener?.("storage", onStorage);
  storageAttached = false;
}

function subscribe(listener: () => void) {
  if (listeners.size === 0) {
    const doc = typeof document === "undefined" ? undefined : document;
    if (isPageHidden(doc)) {
      hiddenRaw = readRaw();
    } else {
      attachStorage();
    }
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        detachStorage();
        hiddenRaw = readRaw();
      } else {
        attachStorage();
        const nextRaw = readRaw();
        if (nextRaw !== hiddenRaw) {
          hiddenRaw = undefined;
          cachedStorage = undefined;
          notifyListeners();
        } else {
          hiddenRaw = undefined;
        }
      }
    }, doc);
  }
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
    if (listeners.size === 0) {
      detachStorage();
      stopVisibility?.();
      stopVisibility = undefined;
      hiddenRaw = undefined;
    }
  };
}

/// Sets `kind`'s choice for every block of that kind, and remembers it.
export function setBlockWrap(kind: BlockKind, wrap: boolean) {
  fallback = { ...current(), [kind]: wrap };
  const stored: Record<string, boolean> = {};
  for (let i = 0; i < KINDS.length; i += 1) {
    const each = KINDS[i]!;
    const choice = fallback[each];
    if (choice !== undefined) stored[FIELD[each]] = choice;
  }
  const raw = JSON.stringify(stored);
  try {
    if (globalThis.localStorage) {
      if (globalThis.localStorage.getItem(KEY) !== raw) globalThis.localStorage.setItem(KEY, raw);
      cachedStorage = { raw, choices: fallback };
      if (hiddenRaw !== undefined) hiddenRaw = raw;
    }
  } catch {
    // Storage off: the page's copy still holds it.
  }
  notifyListeners();
}

/// Whether blocks of `kind` wrap now (outside React: the chat menu's Wrap lines row).
export function blockWrapOf(kind: BlockKind): boolean {
  return current()[kind] ?? DEFAULTS[kind];
}

/// Whether blocks of `kind` wrap, and the toggle the block's wrap button calls. `shaped` is what this
/// block does until the viewer picks (an output's `outputWraps`); the kind's default otherwise.
export function useBlockWrap(kind: BlockKind, shaped?: boolean): [wrap: boolean, toggle: () => void] {
  const read = () => current()[kind] ?? shaped ?? DEFAULTS[kind];
  const wrap = useSyncExternalStore(subscribe, read, read);
  return [wrap, () => setBlockWrap(kind, !wrap)];
}
