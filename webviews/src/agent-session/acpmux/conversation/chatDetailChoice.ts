// Each agent chat's place on the detail ladder (chatDetail.ts): Messages, Normal, Thinking, Verbose.
// A chat keeps its own level here (localStorage, by acpmux session); a chat with none follows the
// setting `agentPane.display.detail` (chatDisplay.ts), which the chat menu's "Make … the default"
// writes. Rows read the level once from their providers' context (PresentationContext and the
// disclosure view), so a streamed token reads nothing new and a switch draws the rows on screen once,
// without the fold's animation.
//
// The two per-chat maps the ladder replaced still read: a chat the old Presentation menu put in
// Messages is at Messages, else its old Transcript View carries over, else a chat set to Transcript
// is at Normal. A new pick writes only the new map, which wins over both.
//
// A chat's own level is kept with the default it was picked under, and holds only while that default
// stands: the newer choice wins. Changing Chat Detail (Settings, the CLI, "Make … the default") reaches
// every chat, the ones picked in their own menu too; a pick made after it overrides it for that chat.
// Picking the level the default already gives keeps the chat on the default, so it follows the next
// change. Before, a pick held forever, so a chat once set from its menu (or the old Presentation and
// Transcript View menus) never moved again when the setting changed, and Settings > Chat Detail seemed
// to do nothing in it. A pick stored before (a bare level) and the old maps' choices count as picked
// under Normal, the setting's default.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useEffect, useSyncExternalStore } from "react";
import { DETAIL_KEY, isChatDetail, isTranscriptView, type ChatDetail } from "../chatDetail";
import { changeChatDisplay, defaultChatDetail, onDefaultChatDetail, useDefaultChatDetail } from "../chatDisplay";

const STORAGE_KEY = "cmux.acpmux.detail";
/// The maps of the two old knobs, read under the new one.
const LEGACY_PRESENTATION_KEY = "cmux.acpmux.presentation";
const LEGACY_VIEW_KEY = "cmux.acpmux.transcriptView";
const KEYS = new Set([STORAGE_KEY, LEGACY_PRESENTATION_KEY, LEGACY_VIEW_KEY]);
/// The chats whose own level is kept; the oldest choice goes first.
const LIMIT = 200;

/// A chat's own level and the default it was picked under (`under`): it holds while that default does.
interface Pick {
  readonly level: ChatDetail;
  readonly under: ChatDetail;
}
/// The default a bare stored level, or an old map's choice, was picked under.
const LEGACY_UNDER: ChatDetail = "normal";

/// A stored entry: a bare level is a pick under Normal (what every pick wrote before `under`), so a
/// pick under Normal is still written bare; any other is `{level, under}`. Anything else is not a pick.
function readPick(value: unknown): Pick | undefined {
  if (isChatDetail(value)) return { level: value, under: LEGACY_UNDER };
  if (!value || typeof value !== "object") return undefined;
  const { level, under } = value as Record<string, unknown>;
  return isChatDetail(level) && isChatDetail(under) ? { level, under } : undefined;
}
const storedPick = (pick: Pick): unknown => (pick.under === LEGACY_UNDER ? pick.level : pick);

/// The pick's level while the default it was picked under is the default now.
const pickedLevel = (pick: Pick | undefined, fallback: ChatDetail): ChatDetail | undefined =>
  pick && pick.under === fallback ? pick.level : undefined;

let own: Map<string, Pick> | undefined;
/// The new map as this page last wrote or read it (storage refused or unreadable keeps it here).
let ownEntries: Map<string, Entry> | undefined;
/// A chat's entry in the new map: its level, or null for "follows the default" (it hides an old map's
/// choice for that chat).
type Entry = Pick | null;
/// The choices storage refused: this page's only copy, laid over every read of storage and saved with
/// the next write that succeeds.
const unsaved = new Map<string, Entry>();
const listeners = new Set<() => void>();
const rawMapCache = new Map<string, { raw: string | null; parsed: Record<string, unknown> }>();
let localStateVersion = 0;
let lastRereadKey:
  | { ownRaw: string | null; presRaw: string | null; viewRaw: string | null; version: number }
  | undefined;

function rememberUnsaved(sessionId: string, entry: Entry): void {
  unsaved.delete(sessionId);
  unsaved.set(sessionId, entry);
  while (unsaved.size > LIMIT) {
    const oldest = unsaved.keys().next().value;
    if (oldest === undefined) break;
    unsaved.delete(oldest);
  }
}

function readMap(storage: Storage, key: string): Record<string, unknown> {
  const raw = storage.getItem(key);
  const hit = rawMapCache.get(key);
  if (hit && hit.raw === raw) return hit.parsed;
  const value = JSON.parse(raw ?? "null") as unknown;
  const parsed = value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : {};
  rawMapCache.set(key, { raw, parsed });
  return parsed;
}

/// The new map alone, as stored now; undefined when storage cannot be read.
function storedOwn(): Map<string, Entry> | undefined {
  try {
    const storage = globalThis.localStorage;
    if (!storage) return undefined;
    const raw = readMap(storage, STORAGE_KEY);
    const levels = new Map<string, Entry>();
    for (const sessionId in raw) {
      if (!Object.hasOwn(raw, sessionId)) continue;
      const value = raw[sessionId];
      if (value === null) levels.set(sessionId, null);
      else {
        const pick = readPick(value);
        if (pick) levels.set(sessionId, pick);
      }
    }
    return levels;
  } catch {
    // Private windows, test DOMs and full storage keep the choices for this page only.
    return undefined;
  }
}

/// The old maps' choices for chats the new map does not name, each a pick under Normal.
function legacy(): Map<string, Pick> {
  const picks = new Map<string, Pick>();
  try {
    const storage = globalThis.localStorage;
    if (!storage) return picks;
    const presentations = readMap(storage, LEGACY_PRESENTATION_KEY);
    const views = readMap(storage, LEGACY_VIEW_KEY);
    for (const sessionId in views) {
      if (!Object.hasOwn(views, sessionId)) continue;
      const view = views[sessionId];
      if (isTranscriptView(view)) picks.set(sessionId, { level: view, under: LEGACY_UNDER });
    }
    for (const sessionId in presentations) {
      if (!Object.hasOwn(presentations, sessionId)) continue;
      const presentation = presentations[sessionId];
      if (presentation === "messages") picks.set(sessionId, { level: "messages", under: LEGACY_UNDER });
      else if (presentation === "transcript" && !picks.has(sessionId)) {
        picks.set(sessionId, { level: "normal", under: LEGACY_UNDER });
      }
    }
  } catch {
    // Nothing old to read.
  }
  return picks;
}

/// What storage holds now (else this page's last copy): the old choices under the new ones, with the
/// choices storage refused laid over it.
function reread(): Map<string, Pick> {
  const all = legacy();
  for (const [sessionId, level] of entries()) {
    all.delete(sessionId);
    if (level) all.set(sessionId, level);
  }
  return all;
}

/// The new map now: storage's (else this page's last copy), with the refused choices over it.
function entries(): Map<string, Entry> {
  const mine = storedOwn() ?? (ownEntries ? new Map(ownEntries) : new Map<string, Entry>());
  for (const [sessionId, level] of unsaved) {
    mine.delete(sessionId);
    mine.set(sessionId, level);
  }
  return mine;
}

/// Reloads `own` from storage and clears `lastRereadKey` so a later listener-free read cannot
/// match an older raw-storage snapshot against the newly loaded map.
function reloadOwn(): Map<string, Pick> {
  lastRereadKey = undefined;
  own = reread();
  return own;
}

/// The choices. While a level is drawn the storage listener keeps this page's copy current; with none
/// drawn nothing hears another pane, so a read checks storage's raw strings and re-parses only on change.
function load(): Map<string, Pick> {
  if (!own) return reloadOwn();
  if (listeners.size === 0) {
    try {
      const storage = globalThis.localStorage;
      if (storage) {
        const ownRaw = storage.getItem(STORAGE_KEY);
        const presRaw = storage.getItem(LEGACY_PRESENTATION_KEY);
        const viewRaw = storage.getItem(LEGACY_VIEW_KEY);
        if (
          lastRereadKey &&
          lastRereadKey.version === localStateVersion &&
          lastRereadKey.ownRaw === ownRaw &&
          lastRereadKey.presRaw === presRaw &&
          lastRereadKey.viewRaw === viewRaw
        ) {
          return own;
        }
        own = reread();
        lastRereadKey = { ownRaw, presRaw, viewRaw, version: localStateVersion };
        return own;
      }
    } catch {
      // Storage unavailable: fall through to reread().
    }
    return reloadOwn();
  }
  return own;
}

/// Writes one chat's choice (or its removal) over what the new map holds now, not this page's copy:
/// another pane's choices made since this page read them stay, and so do the ones storage refused. A
/// removal is written as the default's level when an old map still names the chat, so the old choice
/// does not come back.
function write(sessionId: string, pick: Pick | undefined): void {
  writeAll(new Map([[sessionId, pick]]));
}

/// `write` for several chats at once, in one storage write.
function writeAll(changes: ReadonlyMap<string, Pick | undefined>): void {
  const mine = entries();
  const old = legacy();
  for (const [sessionId, pick] of changes) {
    mine.delete(sessionId);
    // A removal keeps a null while an old map names the chat, so its old choice does not come back.
    if (pick) mine.set(sessionId, pick);
    else if (old.has(sessionId)) mine.set(sessionId, null);
  }
  while (mine.size > LIMIT) mine.delete(mine.keys().next().value!);
  ownEntries = mine;
  localStateVersion += 1;
  lastRereadKey = undefined;
  try {
    const storage = globalThis.localStorage;
    // l10n-allow: an internal bug message, not shown
    if (!storage) throw new Error("no storage");
    const out: Record<string, unknown> = {};
    for (const [id, entry] of mine) {
      const value = entry && storedPick(entry);
      if (id === "__proto__") {
        Object.defineProperty(out, id, { value, writable: true, enumerable: true, configurable: true });
      } else {
        out[id] = value;
      }
    }
    const serialized = JSON.stringify(out);
    storage.setItem(STORAGE_KEY, serialized);
    rawMapCache.delete(STORAGE_KEY);
    unsaved.clear();
  } catch {
    // The in-memory choice still lasts for this page.
    for (const [sessionId, pick] of changes) rememberUnsaved(sessionId, pick ?? null);
  }
  reloadOwn();
}

/// Drops the picks the default `fallback` superseded (picked under another default), from storage too,
/// so a later return to that default does not bring them back: the default's change is newer than
/// them. Run on each default the host sends (chatDisplay.ts `onDefaultChatDetail`), its first included,
/// so a page opened after the change drops them as well.
function dropSuperseded(fallback: ChatDetail): void {
  let stale: Map<string, undefined> | undefined;
  for (const [sessionId, pick] of reread()) {
    if (pick.under !== fallback) {
      stale ??= new Map();
      stale.set(sessionId, undefined);
    }
  }
  if (!stale) return;
  for (const sessionId of stale.keys()) beforeVerbose.delete(sessionId);
  writeAll(stale);
  for (const listener of listeners) listener();
}

// Another pane (another page on the same origin) changed a chat's level: read it again. Heard only
// while a level is drawn (`subscribe`), so loading this module adds no listener.
function onStorage(event: StorageEvent): void {
  if (event.key !== null && !KEYS.has(event.key)) return;
  rawMapCache.clear();
  reloadOwn();
  for (const listener of listeners) listener();
}

/// Set while a switch opens or closes the rows on screen: their folds snap instead of playing
/// (useAnchoredCollapse.ts). Cleared on the next frame, after the switch has drawn.
let switching = false;
let clearFrame: number | undefined;
let clearTimer: ReturnType<typeof setTimeout> | undefined;
let stopClearVisibility: (() => void) | undefined;

function cancelSnapClear(): void {
  if (clearFrame !== undefined) {
    globalThis.cancelAnimationFrame?.(clearFrame);
    clearFrame = undefined;
  }
  if (clearTimer !== undefined) {
    clearTimeout(clearTimer);
    clearTimer = undefined;
  }
  stopClearVisibility?.();
  stopClearVisibility = undefined;
}

function snapNextDraw(): void {
  cancelSnapClear();
  switching = true;
  const clear = () => {
    cancelSnapClear();
    switching = false;
  };
  const doc = typeof document === "undefined" ? undefined : document;
  if (!isPageHidden(doc) && typeof globalThis.requestAnimationFrame === "function") {
    clearFrame = globalThis.requestAnimationFrame(clear);
    if (doc && typeof doc.addEventListener === "function") {
      stopClearVisibility = onPageVisibilityChange((hidden) => {
        if (hidden) clear();
      }, doc);
      if (isPageHidden(doc)) clear();
    }
  } else {
    clearTimer = setTimeout(clear, 0);
  }
}

/// Whether a fold plays now: not while a level switch draws.
export const foldPlays = (): boolean => !switching;

function notify(): void {
  snapNextDraw();
  for (const listener of listeners) listener();
}

/// The first level drawn adds the storage listener (and reads what changed while none was heard); the
/// last one gone removes it.
const subscribe = (listener: () => void) => {
  if (listeners.size === 0 && typeof globalThis.addEventListener === "function") {
    globalThis.addEventListener("storage", onStorage);
    reloadOwn();
  }
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) {
      lastRereadKey = undefined;
      globalThis.removeEventListener?.("storage", onStorage);
    }
  };
};

/// The chat's own level while it holds (picked under the default now), else undefined.
const ownLevel = (sessionId: string | undefined): ChatDetail | undefined =>
  sessionId ? pickedLevel(load().get(sessionId), defaultChatDetail()) : undefined;

/// The chat's level: its own, else the default setting.
export const chatDetailOf = (sessionId: string | undefined): ChatDetail => ownLevel(sessionId) ?? defaultChatDetail();

/// Whether the chat has a level of its own that holds now (picked in its menu under today's default).
export const hasOwnChatDetail = (sessionId: string | undefined): boolean => ownLevel(sessionId) !== undefined;

/// The chat's level as a hook: a change of the default reaches it, whether its own level holds or not.
export function useChatDetail(sessionId: string | undefined): ChatDetail {
  const fallback = useDefaultChatDetail();
  const mine = useSyncExternalStore(
    subscribe,
    () => (sessionId ? pickedLevel(load().get(sessionId), fallback) : undefined),
    () => undefined,
  );
  return mine ?? fallback;
}

/// The chat menu's Messages, Normal, Thinking or Verbose: this chat only, until the default changes.
/// The default's own level keeps the chat on the default (no pick of its own), so it follows the next
/// change of the setting.
export function setChatDetail(sessionId: string, level: ChatDetail): void {
  const under = defaultChatDetail();
  if (level === under) {
    // On the default with nothing stored for it: nothing to clear.
    if (!load().has(sessionId) && !storedOwn()?.get(sessionId)) return;
    write(sessionId, undefined);
  } else {
    const current = load().get(sessionId);
    const stored = storedOwn()?.get(sessionId);
    if (current?.level === level && current.under === under && stored?.level === level && stored.under === under)
      return;
    write(sessionId, { level, under });
  }
  notify();
}

/// Each chat's level before Show Verbose Transcript put it at Verbose: its own level, or undefined when
/// it followed the default. Memory only: a reload returns a Verbose chat to the default.
const beforeVerbose = new Map<string, ChatDetail | undefined>();

function rememberBeforeVerbose(sessionId: string, level: ChatDetail | undefined): void {
  beforeVerbose.delete(sessionId);
  beforeVerbose.set(sessionId, level);
  while (beforeVerbose.size > LIMIT) {
    const oldest = beforeVerbose.keys().next().value;
    if (oldest === undefined) break;
    beforeVerbose.delete(oldest);
  }
}

onDefaultChatDetail(dropSuperseded);

/// Show Verbose Transcript (palette, `agentPane.toggleVerboseTranscript`; Claude Code's Ctrl-O): puts
/// the chat at Verbose, or, already there, back where it was before (else on the default, Normal when
/// the default is Verbose). Returns the chat's level after.
/// Leo, 2026-12-03: "why dont we have verbose mode for claude code/the transcript".
export function toggleVerbose(sessionId: string): ChatDetail {
  if (chatDetailOf(sessionId) !== "verbose") {
    rememberBeforeVerbose(sessionId, ownLevel(sessionId));
    setChatDetail(sessionId, "verbose");
    return "verbose";
  }
  const before = beforeVerbose.get(sessionId);
  beforeVerbose.delete(sessionId);
  if (before && before !== "verbose") setChatDetail(sessionId, before);
  else if (defaultChatDetail() === "verbose") setChatDetail(sessionId, "normal");
  else {
    write(sessionId, undefined);
    notify();
  }
  return chatDetailOf(sessionId);
}

/// The page command `toggleVerboseTranscript` (pane/paneSnapshot.ts dispatches it as a window event)
/// toggles the chat on screen.
export function useVerboseToggleCommand(sessionId: string | undefined): void {
  useEffect(() => {
    if (!sessionId) return;
    const toggle = () => void toggleVerbose(sessionId);
    window.addEventListener("cmux-acpmux-toggleVerboseTranscript", toggle);
    return () => window.removeEventListener("cmux-acpmux-toggleVerboseTranscript", toggle);
  }, [sessionId]);
}

/// "Make … the default": every chat shows `level`, this one included (it follows the default from now
/// on), and so do the chats picked in their own menus under the old default: the newer choice wins.
/// Normal is the setting's default, so it removes the key.
export function makeChatDetailDefault(sessionId: string | undefined, level: ChatDetail): void {
  snapNextDraw();
  changeChatDisplay(DETAIL_KEY, level === "normal" ? null : level);
  if (sessionId && load().has(sessionId)) write(sessionId, undefined);
  for (const listener of listeners) listener();
}

/// Test and gallery reset: every chat follows the default again.
export function resetChatDetails(): void {
  own = new Map();
  beforeVerbose.clear();
  ownEntries = new Map();
  rawMapCache.clear();
  lastRereadKey = undefined;
  localStateVersion += 1;
  unsaved.clear();
  try {
    for (const key of KEYS) globalThis.localStorage?.removeItem(key);
  } catch {
    // Storage keeps them: this page drops each one it still holds.
    for (const sessionId of reread().keys()) unsaved.set(sessionId, null);
  }
  for (const listener of listeners) listener();
}
