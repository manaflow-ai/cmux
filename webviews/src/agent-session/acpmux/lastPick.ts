// The harness and model picked last (Leo 2026-10-11): a New Tab, a new chat and a relaunch start on
// it instead of a harness's first model. Kept for every folder and for the folder it was picked in;
// in that folder its own pick wins. The app keeps it (`newTab.remember`): this page's storage ends
// with the launch (its web view's store is not persistent), so the New Tab context brings the app's
// copy back (`lastPicks`, seedLastPicks). A missing or blocked store only means the harness's own
// default.
import { useCallback, useMemo, useState, useSyncExternalStore } from "react";
import { isDefaultChoice } from "./defaultChoice";
import { postNative } from "./native";

export type LastPick = { harness: string; model: string };
/// `picked`: this page picked since its storage began. The app's copy a later context carries can
/// be older than that pick (a context built before it, a reloaded page), so it no longer seeds.
/// `seq`: how many picks this page's storage has seen, so a pick that names the same harness and model
/// as before still counts as one (``chipPick``).
/// `harnesses`: the model last picked on each harness, oldest pick first, so leaving a harness and
/// coming back starts on the model it last ran (Claude Code → OpenCode → Claude Code keeps Claude
/// Code's model), and a family tab opens on the route picked last (``lastHarnessOf``).
type Stored = {
  global?: LastPick;
  folders?: Record<string, LastPick>;
  harnesses?: Record<string, string>;
  picked?: boolean;
  seq?: number;
};

const STORAGE_KEY = "cmux.acpmux.lastPick";
/// The folders kept; the oldest pick goes first.
const MAX_FOLDERS = 50;
/// The harnesses whose last model is kept; the oldest pick goes first.
const MAX_HARNESSES = 50;

function isPick(value: unknown): value is LastPick {
  const pick = value as Partial<LastPick> | null;
  return (
    typeof pick?.harness === "string" && typeof pick.model === "string" && pick.harness !== "" && pick.model !== ""
  );
}

type FolderPick = LastPick & { folder: string };

function isFolderPick(value: unknown): value is FolderPick {
  return (
    isPick(value) && typeof (value as Partial<FolderPick>).folder === "string" && (value as FolderPick).folder !== ""
  );
}

type PageEvent =
  | { kind: "pick"; picked: LastPick; folder?: string; pageSeq: number }
  | { kind: "harness"; picked: LastPick }
  | { kind: "seed"; stored: Stored }
  | { kind: "adopt"; stored: Stored; pageSeq: number };

type HookState = {
  stored: Stored;
  pageSeq: number;
  seqAtOpen: number;
  version: number;
};

const listeners = new Set<(event: PageEvent, version: number) => void>();
let listenersSnapshot: ((event: PageEvent, version: number) => void)[] | null = null;
/// Picks made on this page (in-memory only): another tab's write to localStorage never advances it,
/// so `useChipPick` never mistakes another tab's pick for one made here.
const MAX_PAGE_EVENTS = 64;
let pageSeq = 0;
let pageEventVersion = 0;
let pendingSubscribes = 0;
const pageEvents: Array<{ version: number; event: PageEvent }> = [];

function emit(event: PageEvent): void {
  pageEventVersion += 1;
  // Only buffer events while a freshly created store has not subscribed yet; reclaim on full
  // snapshot events and cap the buffer so discarded concurrent renders never leak memory.
  if (pendingSubscribes > 0) {
    if (event.kind === "adopt" || event.kind === "seed") pageEvents.length = 0;
    pageEvents.push({ version: pageEventVersion, event });
    if (pageEvents.length > MAX_PAGE_EVENTS) pageEvents.splice(0, pageEvents.length - MAX_PAGE_EVENTS);
  }
  if (listeners.size === 0) return;
  if (listenersSnapshot === null) {
    const snap: ((event: PageEvent, version: number) => void)[] = [];
    for (const listener of listeners) snap.push(listener);
    listenersSnapshot = snap;
  }
  const snap = listenersSnapshot;
  for (let i = 0; i < snap.length; i += 1) snap[i]!(event, pageEventVersion);
}

function applyPageEvent(state: HookState, event: PageEvent, version: number): HookState {
  if (version <= state.version) return state;
  if (event.kind === "adopt") {
    return { stored: event.stored, pageSeq: event.pageSeq, seqAtOpen: event.pageSeq, version };
  }
  if (event.kind === "seed") {
    return { ...state, stored: event.stored, version };
  }
  if (event.kind === "harness") {
    return {
      ...state,
      stored: { ...state.stored, harnesses: withLast(state.stored.harnesses ?? {}, event.picked) },
      version,
    };
  }
  const folders = { ...state.stored.folders };
  if (event.folder) {
    delete folders[event.folder];
    folders[event.folder] = event.picked;
  }
  return {
    ...state,
    stored: {
      global: event.picked,
      folders: trimRecordTail(folders, MAX_FOLDERS),
      harnesses: withLast(state.stored.harnesses ?? {}, event.picked),
      picked: true,
      seq: (state.stored.seq ?? 0) + 1,
    },
    pageSeq: event.pageSeq,
    version,
  };
}

function createPageStore() {
  let state: HookState = { stored: read(), pageSeq, seqAtOpen: pageSeq, version: pageEventVersion };
  let subscribed = false;
  pendingSubscribes += 1;
  return {
    subscribe(notify: () => void) {
      const onEvent = (event: PageEvent, version: number) => {
        const next = applyPageEvent(state, event, version);
        if (next === state) return;
        state = next;
        notify();
      };
      listeners.add(onEvent);
      listenersSnapshot = null;
      let caughtUp = state;
      for (const entry of pageEvents) {
        if (entry.version > caughtUp.version) caughtUp = applyPageEvent(caughtUp, entry.event, entry.version);
      }
      if (!subscribed) {
        subscribed = true;
        pendingSubscribes = Math.max(0, pendingSubscribes - 1);
        if (pendingSubscribes === 0) pageEvents.length = 0;
      }
      if (caughtUp !== state) {
        state = caughtUp;
        notify();
      }
      return () => {
        if (listeners.delete(onEvent)) listenersSnapshot = null;
      };
    },
    getSnapshot: () => state,
  };
}

function usePageStored(): HookState {
  const [store] = useState(createPageStore);
  return useSyncExternalStore(store.subscribe, store.getSnapshot, store.getSnapshot);
}

function pickIn(stored: Stored, folder?: string): LastPick | undefined {
  return (folder ? stored.folders?.[folder] : undefined) ?? stored.global;
}

function storedModelIn(stored: Stored, harness: string, folder?: string): string | undefined {
  const inFolder = folder ? stored.folders?.[folder] : undefined;
  if (inFolder?.harness === harness) return inFolder.model;
  if (stored.global?.harness === harness) return stored.global.model;
  return stored.harnesses?.[harness];
}

/// Page-scoped `lastModel(harness, folder)` reader: uses the component's per-mount snapshot
/// (updated by same-page picks, seeds, and spare adoption) instead of re-reading live localStorage.
export function useLastModelLookup(): (harness: string, folder?: string) => string | undefined {
  const state = usePageStored();
  return useCallback(
    (harness: string, folder?: string) => {
      const model = storedModelIn(state.stored, harness, folder);
      return model && !isDefaultChoice({ id: model }) ? model : undefined;
    },
    [state.stored],
  );
}

const EMPTY_STORED: Stored = {};
let cachedRead: { raw: string | null; stored: Stored } | undefined;

function write(stored: Stored): void {
  try {
    const storage = globalThis.localStorage;
    if (!storage) return;
    const raw = JSON.stringify(stored);
    storage.setItem(STORAGE_KEY, raw);
    cachedRead = { raw, stored };
  } catch {
    // Storage unavailable: the next new chat starts on the harness's own default.
  }
}

/// The app's copy (the New Tab context's `lastPicks`: `{global, folders: [{folder, harness, model}],
/// harnesses: [{harness, model}]}`, oldest first) replaces this page's until the page picks.
export function seedLastPicks(value: unknown): void {
  if (read().picked || !value || typeof value !== "object") return;
  const { global, folders, harnesses } = value as { global?: unknown; folders?: unknown; harnesses?: unknown };
  const folderMap: Record<string, LastPick> = {};
  if (Array.isArray(folders)) {
    const validFolders: FolderPick[] = [];
    for (let i = 0; i < folders.length; i += 1) {
      const entry = folders[i];
      if (isFolderPick(entry)) validFolders.push(entry);
    }
    const start = validFolders.length > MAX_FOLDERS ? validFolders.length - MAX_FOLDERS : 0;
    for (let i = start; i < validFolders.length; i += 1) {
      const pick = validFolders[i]!;
      folderMap[pick.folder] = { harness: pick.harness, model: pick.model };
    }
  }
  const harnessMap: Record<string, string> = {};
  if (Array.isArray(harnesses)) {
    const validHarnesses: LastPick[] = [];
    for (let i = 0; i < harnesses.length; i += 1) {
      const entry = harnesses[i];
      if (isPick(entry)) validHarnesses.push(entry);
    }
    const start = validHarnesses.length > MAX_HARNESSES ? validHarnesses.length - MAX_HARNESSES : 0;
    for (let i = start; i < validHarnesses.length; i += 1) {
      const pick = validHarnesses[i]!;
      harnessMap[pick.harness] = pick.model;
    }
  }
  const validGlobal = isPick(global) ? global : undefined;
  const seeded: Stored = {
    ...(validGlobal ? { global: { harness: validGlobal.harness, model: validGlobal.model } } : {}),
    folders: folderMap,
    harnesses: withLast(harnessMap, validGlobal),
  };
  write(seeded);
  emit({ kind: "seed", stored: seeded });
}

/// Re-reads the remembered picks from shared storage when a parked spare page is adopted by a new
/// tab (App.tsx `adoptForTab`), resetting its page-open sequence so another tab's earlier pick is
/// inherited cleanly without ever mutating an already-open composer.
export function refreshLastPickForAdoption(): void {
  emit({ kind: "adopt", stored: read(), pageSeq });
}

/// `lastPick(folder)` for this page: snapshotted when the page opens (and refreshed on spare
/// adoption), updated by picks made on this page or the app's seed, never overwritten mid-compose
/// by another tab's write to localStorage.
export function useLastPick(folder?: string): LastPick | undefined {
  const state = usePageStored();
  return useMemo(() => pickIn(state.stored, folder), [state.stored, folder]);
}

/// The pick a new chat's agent and model chips name: `folder`'s own last pick, until a pick is made
/// while the page is open (`newest.seq` past `seqAtOpen`, even one naming the same harness and model
/// as before); from then that newest pick, whatever folder is picked after it. A folder pick never
/// swaps the agent or model the person just picked (cmux#47677: the folder, the place and the model
/// are each their own pick).
export function chipPick(
  inFolder: LastPick | undefined,
  newest: { pick?: LastPick; seq: number },
  seqAtOpen: number,
): LastPick | undefined {
  return newest.seq > seqAtOpen && newest.pick ? newest.pick : inFolder;
}

/// ``chipPick`` for this page: isolated from other tabs' writes while open, and refreshed when a
/// parked spare page is adopted by a new tab.
/// `startAs`: the chat a split left (chatStartPick.ts), which stands in for the folder's last pick until a
/// pick is made on this page; it is never remembered, so the next Cmd+N keeps the last pick.
export function useChipPick(folder?: string, startAs?: LastPick): LastPick | undefined {
  const state = usePageStored();
  const startHarness = startAs?.harness;
  const startModel = startAs?.model;
  return useMemo(
    () =>
      chipPick(
        startHarness
          ? { harness: startHarness, model: startModel ?? DEFAULT_PICK_MODEL }
          : pickIn(state.stored, folder),
        { ...(state.stored.global ? { pick: state.stored.global } : {}), seq: state.pageSeq },
        state.seqAtOpen,
      ),
    [state.stored, state.pageSeq, state.seqAtOpen, folder, startHarness, startModel],
  );
}

function trimRecordTail<T>(record: Record<string, T>, max: number): Record<string, T> {
  const keys = Object.keys(record);
  if (keys.length <= max) return record;
  const trimmed: Record<string, T> = {};
  for (let i = keys.length - max; i < keys.length; i += 1) {
    const key = keys[i]!;
    trimmed[key] = record[key]!;
  }
  return trimmed;
}

/// `harnesses` with `pick` as its newest entry (a re-pick moves to the end), oldest dropped past the cap.
function withLast(harnesses: Record<string, string>, pick: LastPick | undefined): Record<string, string> {
  const next = { ...harnesses };
  if (pick) {
    delete next[pick.harness];
    next[pick.harness] = pick.model;
  }
  return trimRecordTail(next, MAX_HARNESSES);
}

function read(): Stored {
  try {
    const raw = globalThis.localStorage?.getItem(STORAGE_KEY) ?? null;
    if (cachedRead && cachedRead.raw === raw) return cachedRead.stored;
    if (raw === null) {
      cachedRead = { raw: null, stored: EMPTY_STORED };
      return EMPTY_STORED;
    }
    let stored: Stored = EMPTY_STORED;
    try {
      const parsed: unknown = JSON.parse(raw);
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        const { global, folders, harnesses, picked, seq } = parsed as Stored;
        const cleanHarnesses: Record<string, string> = {};
        if (harnesses && typeof harnesses === "object") {
          const harnessMap = harnesses as Record<string, unknown>;
          for (const key in harnessMap) {
            if (!Object.prototype.hasOwnProperty.call(harnessMap, key) || key === "") continue;
            const value = harnessMap[key];
            if (typeof value === "string" && value !== "") cleanHarnesses[key] = value;
          }
        }
        const cleanFolders: Record<string, LastPick> = {};
        if (folders && typeof folders === "object") {
          const folderMap = folders as Record<string, unknown>;
          for (const key in folderMap) {
            if (!Object.prototype.hasOwnProperty.call(folderMap, key)) continue;
            const value = folderMap[key];
            if (isPick(value)) cleanFolders[key] = value;
          }
        }
        const next: Stored = { harnesses: cleanHarnesses, folders: cleanFolders };
        if (isPick(global)) next.global = global;
        if (picked === true) next.picked = true;
        if (typeof seq === "number" && Number.isFinite(seq)) next.seq = seq;
        stored = next;
      }
    } catch {
      stored = EMPTY_STORED;
    }
    cachedRead = { raw, stored };
    return stored;
  } catch {
    return EMPTY_STORED;
  }
}

/// The model a harness's own default is remembered as: a pick of the harness that names no model.
export const DEFAULT_PICK_MODEL = "default";

/// Remembers `pick` for every folder and for `folder`: the harness the next New Tab, new chat and
/// split starts on. Every harness choice is a pick, also one on the agent's own default model and
/// one that names no model (an account, a fork, a New Tab agent row): that one keeps the model of
/// the last pick while it is on the same harness, else names the harness's default.
/// `post` sends it to the app (a page's `callNative`); else the page's native bridge.
export function rememberPick(
  pick: { harness: string; model?: string },
  folder?: string,
  post?: (method: string, params: Record<string, unknown>) => Promise<unknown>,
): void {
  const { harness } = pick;
  // The app keeps what it can take (AgentPaneRequest+Decoding): a longer value is no pick.
  if (!harness || harness.length > 128 || (pick.model?.length ?? 0) > 256 || (folder?.length ?? 0) > 4096) return;
  const model = !pick.model
    ? (storedModel(harness, folder) ?? DEFAULT_PICK_MODEL)
    : isDefaultChoice({ id: pick.model })
      ? DEFAULT_PICK_MODEL
      : pick.model;
  const picked: LastPick = { harness, model };
  const stored = read();
  const folders = { ...stored.folders };
  if (folder) {
    delete folders[folder];
    folders[folder] = picked;
  }
  write({
    global: picked,
    folders: trimRecordTail(folders, MAX_FOLDERS),
    harnesses: withLast(stored.harnesses ?? {}, picked),
    picked: true,
    seq: (stored.seq ?? 0) + 1,
  });
  pageSeq += 1;
  emit({ kind: "pick", picked, ...(folder ? { folder } : {}), pageSeq });
  const params = { agent: harness, model, ...(folder ? { folder } : {}) };
  const direct = post ? undefined : window.cmuxAcpmuxActions?.["newTab.remember"];
  const send = post ?? ((method: string, body: typeof params) => (direct ? direct(body) : postNative(method, body)));
  void send("newTab.remember", params).catch(() => undefined);
}

/// Remembers `pick` as its harness's own last choice only (cmux#74125): the model and route that
/// harness's tab comes back on (``lastModel``, ``lastHarnessOf``) after another harness was picked,
/// also across a relaunch (the app's `harnesses`). A started chat's pick is one: it never names
/// the next New Tab's harness (Leo 2026-11-27: "it should purely just be new tab"), so the
/// New Tab's own picks (`global`, `folders`) stay as they were. One that names no model (an
/// account or launch row) keeps the model last picked on that harness.
export function rememberHarnessPick(
  pick: { harness: string; model?: string },
  post?: (method: string, params: Record<string, unknown>) => Promise<unknown>,
): void {
  const { harness } = pick;
  if (!harness || harness.length > 128 || (pick.model?.length ?? 0) > 256) return;
  const stored = read();
  const model = !pick.model
    ? (stored.harnesses?.[harness] ?? DEFAULT_PICK_MODEL)
    : isDefaultChoice({ id: pick.model })
      ? DEFAULT_PICK_MODEL
      : pick.model;
  const picked: LastPick = { harness, model };
  write({ ...stored, harnesses: withLast(stored.harnesses ?? {}, picked) });
  emit({ kind: "harness", picked });
  // `scope: "harness"`: the app keeps it in its `harnesses` only (NewTabChoiceMemory).
  const params = { agent: harness, model, scope: "harness" };
  const direct = post ? undefined : window.cmuxAcpmuxActions?.["newTab.remember"];
  const send = post ?? ((method: string, body: typeof params) => (direct ? direct(body) : postNative(method, body)));
  void send("newTab.remember", params).catch(() => undefined);
}

/// The last pick in `folder`, else the last pick anywhere.
export function lastPick(folder?: string): LastPick | undefined {
  const stored = read();
  return (folder ? stored.folders?.[folder] : undefined) ?? stored.global;
}

/// The model last picked on `harness`: in `folder` first, then anywhere. A pick of the harness's
/// own default names none.
export function lastModel(harness: string, folder?: string): string | undefined {
  const model = storedModel(harness, folder);
  return model && !isDefaultChoice({ id: model }) ? model : undefined;
}

/// Of `harnesses`, the one picked last (``rememberPick``), if any was: the route a family tab with
/// several (Claude Code and a launch profile of it) opens on when the chat runs none of them.
export function lastHarnessOf(harnesses: readonly string[]): string | undefined {
  if (harnesses.length === 0) return undefined;
  const map = read().harnesses;
  if (!map) return undefined;
  let best: string | undefined;
  if (harnesses.length <= 4) {
    for (const key in map) {
      if (!Object.hasOwn(map, key)) continue;
      for (let i = 0; i < harnesses.length; i += 1) {
        if (harnesses[i] === key) {
          best = key;
          break;
        }
      }
    }
    return best;
  }
  const wanted = new Set(harnesses);
  for (const key in map) {
    if (Object.hasOwn(map, key) && wanted.has(key)) best = key;
  }
  return best;
}

/// `folder`'s last pick while it is on `harness`, else the last pick anywhere while it is, else the
/// model last picked on `harness` before another harness was picked.
function storedModel(harness: string, folder?: string): string | undefined {
  return storedModelIn(read(), harness, folder);
}
