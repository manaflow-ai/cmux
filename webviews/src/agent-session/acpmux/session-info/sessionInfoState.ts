// Session Info's state (SessionInfo.tsx): whether it is open, how wide it is, and which of its
// sections are folded. Each chat pane has its own (Leo, 2026-10-25: "it opens and closes on the
// other side too when you do one... they should all be individual per pane"): a toggle, a drag or a
// fold in one pane never reaches another. Every chat pane is its own page, so the page's copy is the
// pane's; it is kept in localStorage under the chat's session (``bindSessionInfoPane``) so the pane
// shows it again after a relaunch, and no page listens for another's writes. A pane with no state of
// its own yet (a new chat, a new tab on a chat) starts with it closed, whatever another pane chose
// (Leo, 2026-11-07: "don't have it constantly opened by default ... if you have it on your main agent
// pane, you don't necessarily want it to auto open on the next one"): opening it is a pane's own
// choice, kept for that pane and never copied into the next one. Its width and folds are the last ones
// set in any pane. With no storage (a private window, a test) the page's own copy holds them.
//
// A chat opened in a split beside another chat (a subagent's pane, a chat its agent started) starts
// with Session Info closed: it does not inherit the parent's or the last choice (Leo, 2026-11-03: "i
// also dont like how the session info overlay is when it goes to a right split honestly it's often
// fine to just not have it open by default on the right like it doesn't need to inherit that" and
// "like if they want it open they can just do it on the right split one but otherwise it really
// doesn't have that much space pretty often"). Such a pane keeps its state under its own key
// (``sessionInfoPaneKey``), so opening it there sticks for that pane and never reaches the parent's.
//
// One chat can be open in two tabs at once (Leo, 2026-11-03: "i feel like right split is fine on click
// by default (extra view doesn't really affect anything), and you can riht click to go to it. but of
// course we just have to be prepared to mitigate oddities"), so a pane that knows its tab (the host's
// handshake `tab`, or `acpmux-pane-tab` for a page a tab adopted later: ``setTab``) keeps its state
// under that tab's key (``tabEntry``): one tab's toggle or reload never takes the other's state. Each
// save writes the chat's key too, so the chat's key holds its latest state in any tab: what a tab with
// no state of its own takes its width and folds from (a tab opened on the chat later, a chat saved
// before keys were per tab); never its open, which was another tab's choice.
import { useSyncExternalStore } from "react";

export type SessionInfoSectionId =
  | "environment"
  | "context"
  | "usage"
  | "connectors"
  | "changes"
  | "sources"
  | "servers"
  | "subagents"
  | "tasks"
  | "outputs"
  /// Not a section: the panel's Show more line, an item of the order (sectionOrder.ts `MORE_LINE`).
  | "more"
  | `app:${string}#${string}`;
export type BuiltInSessionInfoSectionId = Exclude<SessionInfoSectionId, `app:${string}#${string}` | "more">;
export type SessionInfoSections = Readonly<Record<BuiltInSessionInfoSectionId, boolean>> &
  Partial<Record<SessionInfoSectionId, boolean>>;

/// The width a drag can give it, in px, and the width it opens at the first time.
export const SESSION_INFO_WIDTH = { min: 260, max: 560, fallback: 320 } as const;

/// Usage and Connectors start folded to their one-line values (as in Claude Code desktop). What runs
/// (Subagents, Background tasks) and what it made (Outputs) start open; what it read (Sources) starts
/// folded to its count (Lucas, 2026-11-05: "subagents and background tasks auto expanded", then
/// "outputs should always be expanded (by default)").
export const DEFAULT_SECTIONS: SessionInfoSections = {
  environment: true,
  // One line, its meter and tokens; a click unfolds the breakdown (Lucas, 2026-11-06).
  context: false,
  usage: false,
  connectors: false,
  changes: true,
  sources: false,
  servers: true,
  subagents: true,
  tasks: true,
  outputs: true,
};

/// The last width and folds set in any pane: the defaults for a pane with no state of its own. These
/// were the one shared state before 2026-10-25, so an old install's choice is the default too. The open
/// choice once was too (OPEN_KEY); it is no longer read (a new pane starts closed), only cleared.
const OPEN_KEY = "cmux.agentPane.inspector.open";
const WIDTH_KEY = "cmux.agentPane.inspector.width";
const SECTIONS_KEY = "cmux.agentPane.inspector.sections";
/// The last Show more / Show less of the panel's less-used sections (sectionOrder.ts `MORE_SECTIONS`).
const MORE_KEY = "cmux.agentPane.inspector.more";
/// The first iMessage connector reveal is shared across panes and relaunches; later folds stay put.
const IMESSAGE_REVEALED_KEY = "cmux.agentPane.inspector.imessageRevealed";
/// Each chat's own state, one key per chat (`{ open, width, sections, at }`): a pane writes only its
/// chat's key, so two panes saving at once never undo each other's change.
export const SESSION_INFO_PANE_PREFIX = "cmux.agentPane.inspector.pane.";
/// The chats that have a key, newest first: `[sessionId, savedAt]` pairs, at most ``PANES_KEPT``.
/// A save prunes from it, so a toggle reads one small key, never every key in the page's storage.
export const SESSION_INFO_INDEX_KEY = "cmux.agentPane.inspector.index";
/// The chats kept: the newest ``PANES_KEPT`` seen in the last ``PANE_DAYS`` days, the pane's own always.
export const PANES_KEPT = 200;
const PANE_DAYS = 30;

/// The prefix of a split pane's key (``sessionInfoPaneKey``).
const SPLIT_PREFIX = "split:";
/// The prefix of a tab's own key (``tabEntry``).
const TAB_PREFIX = "tab:";

/// The entry tab `tab` keeps chat key `pane` (``sessionInfoPaneKey``) under; with no tab, the chat's.
export function tabEntry(pane: string, tab: string | undefined): string {
  return tab ? `${TAB_PREFIX}${tab}:${pane}` : pane;
}

/// The key pane state is saved under for chat `sessionId`: the chat's own, or (`split`: a pane opened
/// beside another chat) one of its own, which starts closed. A subagent's pane shows its chat's
/// session, so without it the pane would read and write the chat's own Session Info.
export function sessionInfoPaneKey(sessionId: string | undefined, split = false): string | undefined {
  return sessionId && split ? SPLIT_PREFIX + sessionId : sessionId || undefined;
}

export type SessionInfoState = {
  readonly open: boolean;
  readonly width: number;
  readonly sections: SessionInfoSections;
  readonly sourcesAll: boolean;
  /// The panel's Show more is open: its less-used sections show (sectionOrder.ts `tuckedSections`).
  readonly more: boolean;
};
type State = SessionInfoState;
type Stored = {
  open?: unknown;
  width?: unknown;
  sections?: unknown;
  sourcesAll?: unknown;
  more?: unknown;
  at?: unknown;
};

const clampWidth = (width: number) =>
  Math.round(Math.min(SESSION_INFO_WIDTH.max, Math.max(SESSION_INFO_WIDTH.min, width)));
const widthOf = (value: unknown) =>
  typeof value === "number" && Number.isFinite(value) && value > 0 ? clampWidth(value) : SESSION_INFO_WIDTH.fallback;

/// The saved sections' version. Each chat saves its whole state when a pane first shows it, so a
/// saved value matching an old default is that default, not the viewer's choice. A section whose
/// default changed reads a saved value only from the version that changed it: Context from 2
/// (before 2 every chat saved it folded), Sources from 3 (it starts folded since 3), Outputs from 4
/// (folded in 3, open again since 4), Context again from 5 (one line since 5, its breakdown a fold).
const SECTIONS_VERSION = 5;
const SINCE: Partial<Record<SessionInfoSectionId, number>> = { context: 5, sources: 3, outputs: 4 };
const DEFAULT_SECTION_IDS = Object.keys(DEFAULT_SECTIONS) as BuiltInSessionInfoSectionId[];

function compareIndexEntry(a: [string, number], b: [string, number]): number {
  return b[1] - a[1];
}

function sectionsOf(value: unknown): SessionInfoSections {
  if (!value || typeof value !== "object") return DEFAULT_SECTIONS;
  const stored = value as Partial<Record<SessionInfoSectionId | "v", unknown>>;
  const version = typeof stored.v === "number" ? stored.v : 1;
  const sections = { ...DEFAULT_SECTIONS };
  for (let i = 0; i < DEFAULT_SECTION_IDS.length; i += 1) {
    const id = DEFAULT_SECTION_IDS[i]!;
    const raw = stored[id];
    if (typeof raw === "boolean" && version >= (SINCE[id] ?? 0)) sections[id] = raw;
  }
  return sections;
}

/// The sections as they are saved: with their version.
const savedSections = (sections: SessionInfoSections) => ({ ...sections, v: SECTIONS_VERSION });

function parse(raw: string | null): unknown {
  try {
    return raw ? JSON.parse(raw) : undefined;
  } catch {
    return undefined;
  }
}

/// A chat's saved state, if it has one.
function storedState(raw: string | null): State | undefined {
  const stored = parse(raw) as Stored | undefined;
  if (!stored || typeof stored !== "object" || typeof stored.open !== "boolean") return undefined;
  return {
    open: stored.open,
    width: widthOf(stored.width),
    sections: sectionsOf(stored.sections),
    sourcesAll: stored.sourcesAll === true,
    // A chat saved before Show more existed starts compact (Leo, 2026-11-03: "a bit too much stuff by
    // default"); its folds and the order are the person's and stay.
    more: stored.more === true,
  };
}

/// One pane's Session Info state: what it shows, and the chat it is saved under while that chat has a
/// session. `storage` is the page's localStorage (a test passes its own).
export function createSessionInfoStore(storage: () => Storage | undefined = () => globalThis.localStorage) {
  const read = (key: string): string | null => {
    try {
      return storage()?.getItem(key) ?? null;
    } catch {
      return null;
    }
  };
  const write = (key: string, value: string | null) => {
    try {
      if (value === null) storage()?.removeItem(key);
      else storage()?.setItem(key, value);
    } catch {
      // Storage off: the page's copy still holds it.
    }
  };
  const paneKeys = (): string[] => {
    try {
      const all = storage();
      if (!all) return [];
      const keys: string[] = [];
      for (let index = 0; index < all.length; index++) {
        const key = all.key(index);
        if (key?.startsWith(SESSION_INFO_PANE_PREFIX)) keys.push(key);
      }
      return keys;
    } catch {
      return [];
    }
  };
  /// Closed: a pane opens it itself, and that opening is the pane's own, never the next pane's.
  const defaults = (): State => ({
    open: false,
    width: widthOf(Number(read(WIDTH_KEY))),
    sections: sectionsOf(parse(read(SECTIONS_KEY))),
    sourcesAll: false,
    more: read(MORE_KEY) === "1",
  });
  const indexOf = (): [string, number][] => {
    const value = parse(read(SESSION_INFO_INDEX_KEY));
    if (!Array.isArray(value)) return [];
    return value.filter(
      (entry): entry is [string, number] =>
        Array.isArray(entry) && typeof entry[0] === "string" && typeof entry[1] === "number",
    );
  };
  /// Once per page: a chat whose key is in no index (a save another pane's index write lost) joins
  /// the index, so pruning reaches it. The only full scan of the storage.
  let swept = false;
  let imessageRevealed = false;
  const adoptStrays = (index: [string, number][]) => {
    if (swept) return index;
    swept = true;
    const known = new Set<string>();
    for (let i = 0; i < index.length; i += 1) known.add(index[i]![0]);
    const strays: [string, number][] = [];
    const keys = paneKeys();
    for (let i = 0; i < keys.length; i += 1) {
      const key = keys[i]!;
      const sessionId = key.slice(SESSION_INFO_PANE_PREFIX.length);
      if (known.has(sessionId)) continue;
      const at = (parse(read(key)) as Stored | undefined)?.at;
      strays.push([sessionId, typeof at === "number" ? at : 0]);
    }
    return strays.length > 0 ? [...index, ...strays] : index;
  };
  /// Saves `sessionId`'s state, and drops chats past the newest ``PANES_KEPT`` or older than
  /// ``PANE_DAYS`` from the index and their keys; never the pane's own (a clock set back, or a tie,
  /// must not drop the chat the pane shows). Only the small index is read and written again: a save
  /// another pane's index write loses delays its pruning, and a chat another pane saved after this
  /// pane read the index is never dropped (each chat's key carries its own time); neither loses a
  /// chat's state.
  /// A tab's pane (``setTab``) saves under the tab's entry and the chat's (the default for a tab with
  /// none of its own); both are entries of the index, kept and pruned alike.
  const save = (sessionId: string, next: State) => {
    const now = Date.now();
    const ids = tab ? [tabEntry(sessionId, tab), sessionId] : [sessionId];
    const value = JSON.stringify({ ...next, sections: savedSections(next.sections), at: now });
    for (const id of ids) write(SESSION_INFO_PANE_PREFIX + id, value);
    const allEntries = adoptStrays(indexOf());
    const others: [string, number][] = [];
    for (let i = 0; i < allEntries.length; i += 1) {
      const entry = allEntries[i]!;
      if (!ids.includes(entry[0])) others.push(entry);
    }
    others.sort(compareIndexEntry);
    const kept: [string, number][] = [];
    for (let i = 0; i < ids.length; i += 1) kept.push([ids[i]!, now]);
    for (const [id, at] of others) {
      if (kept.length < PANES_KEPT && now - at < PANE_DAYS * 86_400_000) {
        kept.push([id, at]);
        continue;
      }
      // The index this pane read may be stale: another pane may have saved this chat since. Its own
      // key carries its `at`, so it goes only while that is exactly the one the index named; a chat
      // saved since stays, listed with its new time, even an earlier one (a clock set back), and the
      // next save prunes it if it is still due.
      const key = SESSION_INFO_PANE_PREFIX + id;
      const raw = read(key);
      if (raw === null) continue;
      const savedAt = (parse(raw) as Stored | undefined)?.at;
      if (typeof savedAt === "number" && savedAt !== at) kept.push([id, savedAt]);
      else write(key, null);
    }
    write(SESSION_INFO_INDEX_KEY, JSON.stringify(kept));
  };

  let pane: string | undefined;
  /// The tab this page is (``setTab``); none (an older host, a page no tab adopted yet, a test): by chat.
  let tab: string | undefined;
  let state: State | undefined;
  /// The last saved state `shownFor` read for a chat the pane does not show yet, so the snapshot
  /// stays the same object while nothing changed.
  let peeked: { key: string; raw: string | null; state: State | undefined } | undefined;
  const listeners = new Set<() => void>();
  let listenersSnapshot: (() => void)[] | null = null;
  const notifyListeners = () => {
    if (listeners.size === 0) return;
    if (listenersSnapshot === null) {
      const snap: (() => void)[] = [];
      for (const listener of listeners) snap.push(listener);
      listenersSnapshot = snap;
    }
    const snap = listenersSnapshot;
    for (let i = 0; i < snap.length; i += 1) snap[i]!();
  };
  const current = (): State => (state ??= defaults());
  /// Chat key `key`'s saved state for this pane: its tab's own, else the chat's (``tabEntry``), with
  /// the raw value it was read from (``shownFor``'s cache). A tab with no entry of its own takes the
  /// chat's width and folds but starts closed: the chat's open was another tab's choice.
  const savedFor = (key: string): { raw: string | null; state: State | undefined } => {
    if (tab) {
      const raw = read(SESSION_INFO_PANE_PREFIX + tabEntry(key, tab));
      const own = storedState(raw);
      if (own) return { raw, state: own };
    }
    const raw = read(SESSION_INFO_PANE_PREFIX + key);
    const chat = storedState(raw);
    return { raw, state: tab && chat?.open ? { ...chat, open: false } : chat };
  };
  /// What a pane with no saved state of its own starts with: what it shows now, closed (a new chat, a
  /// split pane), so an open in the chat it showed before never carries over. The same object while
  /// `current()` is, so a snapshot read stays stable. A choice made before the chat had a session
  /// (``setOpen`` with no pane bound) is that chat's.
  let freshOf: { from: State; open: boolean; state: State } | undefined;
  let unboundChoice = false;
  const fresh = (): State => {
    const now = current();
    const open = unboundChoice ? now.open : false;
    if (now.open === open) return now;
    if (freshOf?.from !== now || freshOf.open !== open) freshOf = { from: now, open, state: { ...now, open } };
    return freshOf.state;
  };
  const update = (next: State, persist: boolean) => {
    if (persist && pane) save(pane, next);
    const changed = next !== state;
    state = next;
    if (changed) notifyListeners();
  };
  const store = {
    current,
    /// Claims the initial Connect reveal before changing any fold; no storage still remembers per page.
    claimIMessageReveal(): boolean {
      if (imessageRevealed || read(IMESSAGE_REVEALED_KEY) === "1") return false;
      imessageRevealed = true;
      write(IMESSAGE_REVEALED_KEY, "1");
      return true;
    },
    /// What the pane shows for chat `sessionId`, read before the pane is bound to it, so a pane
    /// switched to another chat draws that chat's state from its first frame: the chat's saved
    /// state, else closed (a new chat, with or without its session yet, inherits only width and folds).
    shownFor(sessionId: string | undefined): State {
      if (sessionId === pane) return current();
      if (!sessionId) return fresh();
      const key = tabEntry(sessionId, tab);
      const saved = savedFor(sessionId);
      if (peeked?.key !== key || peeked.raw !== saved.raw) peeked = { key, raw: saved.raw, state: saved.state };
      return peeked.state ?? fresh();
    },
    subscribe(listener: () => void) {
      listeners.add(listener);
      listenersSnapshot = null;
      return () => {
        if (listeners.delete(listener)) listenersSnapshot = null;
      };
    },
    /// The pane shows chat `sessionId` (a relaunch, a new chat's first session, another chat in the
    /// pane): it shows that chat's saved state, or starts closed and saves that as the chat's.
    /// No session (a new chat not started yet, a harness switch): nothing is saved until one comes;
    /// a pane leaving a chat for a new one starts closed, and an open made before the session comes
    /// is the new chat's.
    bind(sessionId: string | undefined) {
      if (sessionId === pane) return;
      if (!sessionId) {
        const start = fresh();
        pane = undefined;
        return update(start, false);
      }
      pane = sessionId;
      const saved = savedFor(pane).state;
      const start = saved ?? fresh();
      unboundChoice = false;
      if (saved) return update(saved, false);
      save(pane, start);
      update(start, false);
    },
    /// The page is tab `next`'s (the handshake's `tab`, `acpmux-pane-tab`): its state is kept under the
    /// tab's own key from here, and the chat it shows is read again under it.
    setTab(next: string | undefined) {
      next = next || undefined;
      if (next === tab) return;
      tab = next;
      peeked = undefined;
      const shown = pane;
      pane = undefined;
      if (shown) store.bind(shown);
      else notifyListeners();
    },
    setOpen(open: boolean) {
      if (!pane) unboundChoice = true;
      update({ ...current(), open }, true);
    },
    /// A drag's width; `persist` stores it (at the drag's end, not on every step).
    setWidth(width: number, persist = true) {
      const next = clampWidth(width);
      if (persist) write(WIDTH_KEY, String(next));
      if (next !== current().width) update({ ...current(), width: next }, persist);
      else if (persist && pane) save(pane, current());
    },
    setSection(id: SessionInfoSectionId, open: boolean) {
      const sections = { ...current().sections, [id]: open };
      write(SECTIONS_KEY, JSON.stringify(savedSections(sections)));
      update({ ...current(), sections }, true);
    },
    setSourcesAll(all: boolean) {
      update({ ...current(), sourcesAll: all }, true);
    },
    setMore(more: boolean) {
      write(MORE_KEY, more ? "1" : "0");
      update({ ...current(), more }, true);
    },
    /// Forgets every choice, every chat's too (the gallery and tests; it scans the storage).
    reset() {
      for (const key of [
        OPEN_KEY,
        WIDTH_KEY,
        SECTIONS_KEY,
        MORE_KEY,
        IMESSAGE_REVEALED_KEY,
        SESSION_INFO_INDEX_KEY,
        ...paneKeys(),
      ])
        write(key, null);
      swept = false;
      imessageRevealed = false;
      unboundChoice = false;
      pane = undefined;
      tab = undefined;
      state = undefined;
      peeked = undefined;
      freshOf = undefined;
      update(defaults(), false);
    },
  };
  return store;
}

/// This page's pane.
const page = createSessionInfoStore();

/// The live state the pane shows for chat `sessionId` (the chat it shows; omitted: whatever it is bound to).
export const useSessionInfoState = (sessionId?: string): State => {
  const snapshot = () => page.shownFor(sessionId);
  return useSyncExternalStore(page.subscribe, snapshot, snapshot);
};
export const sessionInfoState = page.current;
/// Whether it is open, alone: a pane that needs only that is not drawn again on every drag step.
export const useSessionInfoOpen = (sessionId?: string): boolean => {
  const open = () => page.shownFor(sessionId).open;
  return useSyncExternalStore(page.subscribe, open, open);
};
/// Keys this pane's state by the chat it shows (useSessionInfo, from the snapshot's session).
export const bindSessionInfoPane = page.bind;
/// Keys this pane's state by the tab the page is (App.tsx, from the handshake and `acpmux-pane-tab`).
export const setSessionInfoTab = page.setTab;
export const setSessionInfoOpen = page.setOpen;
export const setSessionInfoWidth = page.setWidth;
export const setSessionInfoSection = page.setSection;
export const claimSessionInfoIMessageReveal = page.claimIMessageReveal;
export const setSessionInfoSourcesAll = page.setSourcesAll;
export const setSessionInfoMore = page.setMore;
/// Forgets every choice: the gallery and the tests start each case on a clean slate.
export const resetSessionInfoState = page.reset;
