// The harness and model picked last (Leo 2026-10-11): a New Tab, a new chat and a relaunch start on
// it instead of a harness's first model. Kept for every folder and for the folder it was picked in;
// in that folder its own pick wins. The app keeps it (`newTab.remember`): this page's storage ends
// with the launch (its web view's store is not persistent), so the New Tab context brings the app's
// copy back (`lastPicks`, seedLastPicks). A missing or blocked store only means the harness's own
// default.
import { useMemo, useState, useSyncExternalStore } from "react";
import { isDefaultChoice } from "./defaultChoice";
import { postNative } from "./native";

export type LastPick = { harness: string; model: string; effort?: string; fast?: string };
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

function parsePick(value: unknown): LastPick | undefined {
  const pick = value as Partial<LastPick> | null;
  if (typeof pick?.harness !== "string" || typeof pick.model !== "string" || pick.harness === "" || pick.model === "")
    return undefined;
  const effort =
    typeof pick.effort === "string" && pick.effort !== "" && pick.effort !== "default" && pick.effort.length <= 128
      ? pick.effort
      : undefined;
  const fast = typeof pick.fast === "string" && pick.fast !== "" && pick.fast.length <= 64 ? pick.fast : undefined;
  return {
    harness: pick.harness,
    model: pick.model,
    ...(effort ? { effort } : {}),
    ...(fast ? { fast } : {}),
  };
}

function isPick(value: unknown): value is LastPick {
  return parsePick(value) !== undefined;
}

type FolderPick = LastPick & { folder: string };

function isFolderPick(value: unknown): value is FolderPick {
  return (
    isPick(value) && typeof (value as Partial<FolderPick>).folder === "string" && (value as FolderPick).folder !== ""
  );
}

const listeners = new Set<() => void>();
function changed(): void {
  for (const listener of listeners) listener();
}

function write(stored: Stored): void {
  try {
    globalThis.localStorage?.setItem(STORAGE_KEY, JSON.stringify(stored));
  } catch {
    // Storage unavailable: the next new chat starts on the harness's own default.
  }
}

/// The app's copy (the New Tab context's `lastPicks`: `{global, folders: [{folder, harness, model}],
/// harnesses: [{harness, model}]}`, oldest first) replaces this page's until the page picks.
export function seedLastPicks(value: unknown): void {
  if (read().picked || !value || typeof value !== "object") return;
  const { global, folders, harnesses } = value as { global?: unknown; folders?: unknown; harnesses?: unknown };
  const kept = (Array.isArray(folders) ? folders.filter(isFolderPick) : []).slice(-MAX_FOLDERS);
  const perHarness = (Array.isArray(harnesses) ? harnesses.filter(isPick) : []).slice(-MAX_HARNESSES);
  write({
    ...(isPick(global) ? { global: { harness: global.harness, model: global.model } } : {}),
    folders: Object.fromEntries(kept.map((pick) => [pick.folder, { harness: pick.harness, model: pick.model }])),
    harnesses: withLast(
      Object.fromEntries(perHarness.map((pick) => [pick.harness, pick.model])),
      isPick(global) ? global : undefined,
    ),
  });
  changed();
}

/// Another page's pick (the chat the person is on, selectedChatPick.ts) reaches an open New Tab page
/// through the window's `storage` event, so its chips draw it before the next render asks.
function onStorage(event: StorageEvent): void {
  if (event.key === STORAGE_KEY || event.key === null) changed();
}

const subscribe = (listener: () => void) => {
  if (listeners.size === 0) globalThis.addEventListener?.("storage", onStorage);
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) globalThis.removeEventListener?.("storage", onStorage);
  };
};

/// `lastPick(folder)`, drawn again when a pick is remembered or the app's copy arrives.
export function useLastPick(folder?: string): LastPick | undefined {
  const key = useSyncExternalStore(subscribe, () => JSON.stringify(lastPick(folder) ?? null));
  return useMemo(() => (JSON.parse(key) as LastPick | null) ?? undefined, [key]);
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

/// ``chipPick`` for this page, drawn again when a pick is remembered or the app's copy arrives.
export function useChipPick(folder?: string): LastPick | undefined {
  const inFolder = useLastPick(folder);
  const key = useSyncExternalStore(subscribe, () => {
    const stored = read();
    return JSON.stringify({ pick: stored.global ?? null, seq: stored.seq ?? 0 });
  });
  const [seqAtOpen] = useState(() => read().seq ?? 0);
  return useMemo(() => {
    const parsed = JSON.parse(key) as { pick: LastPick | null; seq: number };
    return chipPick(inFolder, { ...(parsed.pick ? { pick: parsed.pick } : {}), seq: parsed.seq }, seqAtOpen);
  }, [key, inFolder, seqAtOpen]);
}

/// `harnesses` with `pick` as its newest entry (a re-pick moves to the end), oldest dropped past the cap.
function withLast(harnesses: Record<string, string>, pick: LastPick | undefined): Record<string, string> {
  const next = { ...harnesses };
  if (pick) {
    delete next[pick.harness];
    next[pick.harness] = pick.model;
  }
  return Object.fromEntries(Object.entries(next).slice(-MAX_HARNESSES));
}

function read(): Stored {
  try {
    const parsed: unknown = JSON.parse(globalThis.localStorage?.getItem(STORAGE_KEY) ?? "{}");
    if (!parsed || typeof parsed !== "object") return {};
    const { global, folders, harnesses, picked, seq } = parsed as Stored;
    const globalPick = parsePick(global);
    return {
      ...(globalPick ? { global: globalPick } : {}),
      harnesses: Object.fromEntries(
        Object.entries(harnesses && typeof harnesses === "object" ? harnesses : {}).filter(
          (entry) => entry[0] !== "" && typeof entry[1] === "string" && entry[1] !== "",
        ),
      ),
      ...(picked === true ? { picked } : {}),
      ...(typeof seq === "number" && Number.isFinite(seq) ? { seq } : {}),
      folders: Object.fromEntries(
        Object.entries(folders ?? {}).flatMap(([key, entry]) => {
          const parsedEntry = parsePick(entry);
          return parsedEntry ? ([[key, parsedEntry]] as const) : [];
        }),
      ),
    };
  } catch {
    return {};
  }
}

/// The model a harness's own default is remembered as: a pick of the harness that names no model.
export const DEFAULT_PICK_MODEL = "default";

/// Remembers `pick` for every folder and for `folder`: the harness the next New Tab, new chat and
/// split starts on. Every harness choice is a pick, also one on the agent's own default model and
/// one that names no model (an account, a fork, a New Tab agent row): that one keeps the model of
/// the last pick while it is on the same harness, else names the harness's default.
/// `post` sends it to the app (a page's `callNative`); else the page's native bridge.
/// `exact`: `pick` is a whole chat's state (selectedChatPick.ts), so omitted effort/fast clear what
/// was remembered before and stale picks in other folders no longer override the selected chat.
export function rememberPick(
  pick: { harness: string; model?: string; effort?: string; fast?: string },
  folder?: string,
  post?: (method: string, params: Record<string, unknown>) => Promise<unknown>,
  exact = false,
): void {
  const { harness } = pick;
  // The app keeps what it can take (AgentPaneRequest+Decoding): a longer value is no pick.
  if (!harness || harness.length > 128 || (pick.model?.length ?? 0) > 256 || (folder?.length ?? 0) > 4096) return;
  const same = storedPick(harness, folder);
  const model = !pick.model
    ? exact
      ? DEFAULT_PICK_MODEL
      : (same?.model ?? DEFAULT_PICK_MODEL)
    : isDefaultChoice({ id: pick.model })
      ? DEFAULT_PICK_MODEL
      : pick.model;
  const rawEffort = exact ? pick.effort : (pick.effort ?? same?.effort);
  const effort =
    typeof rawEffort === "string" && rawEffort !== "" && rawEffort !== "default" && rawEffort.length <= 128
      ? rawEffort
      : undefined;
  const rawFast = exact ? pick.fast : (pick.fast ?? same?.fast);
  const fast = typeof rawFast === "string" && rawFast !== "" && rawFast.length <= 64 ? rawFast : undefined;
  const picked: LastPick = {
    harness,
    model,
    ...(effort ? { effort } : {}),
    ...(fast ? { fast } : {}),
  };
  const stored = read();
  const folders = exact ? {} : { ...stored.folders };
  if (folder) {
    delete folders[folder];
    folders[folder] = picked;
  }
  write({
    global: picked,
    folders: Object.fromEntries(Object.entries(folders).slice(-MAX_FOLDERS)),
    harnesses: withLast(stored.harnesses ?? {}, picked),
    picked: true,
    seq: (stored.seq ?? 0) + 1,
  });
  changed();
  const params = { agent: harness, model, ...(folder ? { folder } : {}) };
  const direct = post ? undefined : window.cmuxAcpmuxActions?.["newTab.remember"];
  const send = post ?? ((method: string, body: typeof params) => (direct ? direct(body) : postNative(method, body)));
  void send("newTab.remember", params).catch(() => undefined);
}

/// Whether `pick` is already the last pick anywhere and, given `folder`, in it: remembering it again
/// would change nothing but the count of picks.
export function isLastPick(pick: LastPick, folder?: string): boolean {
  const stored = read();
  const same = (kept: LastPick | undefined) =>
    kept?.harness === pick.harness &&
    kept.model === pick.model &&
    kept.effort === pick.effort &&
    kept.fast === pick.fast;
  return same(stored.global) && (!folder || same(stored.folders?.[folder]));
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
  const stored = read();
  const order = Object.keys(stored.harnesses ?? {});
  let best: string | undefined;
  let at = -1;
  for (const harness of harnesses) {
    const index = order.indexOf(harness);
    if (index > at) [best, at] = [harness, index];
  }
  return best;
}

/// `folder`'s last pick while it is on `harness`, else the last pick anywhere while it is, else the
/// model last picked on `harness` before another harness was picked.
function storedPick(harness: string, folder?: string): LastPick | undefined {
  const stored = read();
  const inFolder = folder ? stored.folders?.[folder] : undefined;
  if (inFolder?.harness === harness) return inFolder;
  if (stored.global?.harness === harness) return stored.global;
  const model = stored.harnesses?.[harness];
  return model ? { harness, model } : undefined;
}

function storedModel(harness: string, folder?: string): string | undefined {
  return storedPick(harness, folder)?.model;
}
