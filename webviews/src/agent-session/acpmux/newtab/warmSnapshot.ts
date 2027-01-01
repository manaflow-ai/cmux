// The recent chats a New Tab page draws on its first frame (Leo 2026-10-19: "there's still a split
// second flicker upon opening up new workspaces wrt the semi dynamic content on the recent chats
// and the recent project... it sometimes doesnt load fast enough"). A page that just mounted has no
// chat list until its own daemon connection answers, so its Chats list painted empty and then
// filled. Every local page posts its newest listed chats and device chats (`newTab.warm`); the host
// keeps the last (AgentPaneNewTab.warmed) and every opening's context carries it (`warm`): Cmd-T,
// the + button, a new workspace, a split and an adopted spare all start from that one snapshot.
// The page lists them until its own list arrives, which changes rows in place.
import { useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import type { AcpmuxSnapshot } from "../model";
import { activityTime } from "../sessionList";
import { deviceChats, setDeviceChats, subscribeDeviceChats, type DeviceChat } from "./deviceChats";

/// Enough of the newest chats for every template's cards and their folded children.
const KEPT = 100;
/// Coalesces a streaming turn's snapshots (one per row) into one post. The list only seeds the
/// next New Tab page's first frame (its own list replaces the rows in place), so a post every two
/// seconds while chats stream is enough: each post is up to 512 KB of text the host keeps, and at
/// 400 ms a few streaming chats made every New Tab page post 2.5 times a second (2026-11-21).
const POST_DELAY_MS = 2000;

type Sessions = AcpmuxSnapshot["sessions"];

const EMPTY_SESSIONS: Sessions = [];
let warm: Sessions = EMPTY_SESSIONS;
/// The page's own connection has listed the chats once: a carried list never shows again, not
/// after a reconnect (whose first snapshot lists nothing yet) or a later adoption.
let listedOnce = false;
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

/// Takes the context's `warm` (JSON text `{sessions, device}`) as the page's starting chats, and the
/// device chats when the host has pushed none yet. Anything malformed leaves what the page had.
export function seedWarmNewTab(value: unknown): void {
  if (typeof value !== "string" || !value) return;
  let parsed: { sessions?: unknown; device?: unknown };
  try {
    parsed = JSON.parse(value) as typeof parsed;
  } catch {
    return;
  }
  if (!parsed || typeof parsed !== "object") return;
  let sessions: Sessions[number][] | undefined;
  if (Array.isArray(parsed.sessions) && parsed.sessions.length > 0) {
    const rawSessions = parsed.sessions as unknown[];
    for (let i = 0; i < rawSessions.length; i += 1) {
      const entry = rawSessions[i];
      if (entry && typeof entry === "object" && typeof (entry as { sessionId?: unknown }).sessionId === "string") {
        if (!sessions) sessions = [entry as Sessions[number]];
        else sessions.push(entry as Sessions[number]);
      }
    }
  }
  if (deviceChats().length === 0 && Array.isArray(parsed.device)) setDeviceChats(parsed.device);
  if (!sessions || listedOnce) return;
  warm = sessions;
  notifyListeners();
}

/// The chats the context carried, newest first; empty when it carried none.
export function warmNewTabSessions(): Sessions {
  return warm;
}

export function useWarmNewTabSessions(): Sessions {
  return useSyncExternalStore(subscribe, warmNewTabSessions, warmNewTabSessions);
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/// The chats a page lists while its own list has not arrived: the context's, until then.
/// A page whose daemon is down shows that, not chats it cannot open (or that were deleted since).
export function shownNewTabSessions(
  snapshot: Pick<AcpmuxSnapshot, "listedSessions" | "sessions" | "connection">,
  carried: Sessions,
): Sessions | undefined {
  if (snapshot.connection === "disconnected" || snapshot.connection === "debug") return undefined;
  return !snapshot.listedSessions && snapshot.sessions.length === 0 && carried.length > 0 ? carried : undefined;
}

let listed: Sessions | undefined;
let posted: string | undefined;
let timer: ReturnType<typeof setTimeout> | undefined;
let pendingDueAt: number | undefined;
let stopVisibility: (() => void) | undefined;
let post: ((warm: string) => void) | undefined;
let unsubscribe: (() => void) | undefined;

function clearScheduled(): void {
  if (timer !== undefined) {
    clearTimeout(timer);
    timer = undefined;
  }
  pendingDueAt = undefined;
  if (stopVisibility) {
    stopVisibility();
    stopVisibility = undefined;
  }
}

function flush(): void {
  clearScheduled();
  if (!listed || !post) return;
  // The same chats the live list has (a peer's and Cloud's too), so its arrival changes no row.
  const sessions = listed.slice();
  if (sessions.length > 1) sessions.sort((a, b) => (activityTime(b) ?? 0) - (activityTime(a) ?? 0));
  if (sessions.length > KEPT) sessions.length = KEPT;
  const next: { sessions: Sessions; device: DeviceChat[] } = { sessions, device: deviceChats() };
  const text = JSON.stringify(next);
  if (text === posted) return;
  posted = text;
  post(text);
}

function armTimer(delayMs: number): void {
  if (timer !== undefined) return;
  // timeout: coalesce streaming session updates before serializing warm New Tab snapshot
  timer = setTimeout(() => {
    timer = undefined;
    if (pendingDueAt === undefined) return;
    if (isPageHidden()) return;
    const remaining = pendingDueAt - Date.now();
    if (remaining > 0) {
      armTimer(remaining);
      return;
    }
    flush();
  }, delayMs);
}

/// Each snapshot the page's connection makes. Once it has listed the chats, the carried ones are
/// done. A New Tab page (`posts`: one is always alive, the prewarmed spare) then posts the newest
/// chats of a list this Mac's daemon sent, for the next New Tab page, and again after each device
/// chats push; coalesced, and only when what would be posted changed. Chat pages post nothing, so
/// a streaming turn does not make every open page serialize the list. The post is the JSON text
/// (`{sessions, device}`) the page made to compare with the last one: the host keeps it as it is,
/// and never parses and writes it again on its main thread.
export function publishWarmNewTab(
  snapshot: Pick<AcpmuxSnapshot, "origin" | "listedSessions" | "sessions">,
  send: (warm: string) => void,
  posts = true,
): void {
  if (!snapshot.listedSessions) return;
  if (!listedOnce) {
    listedOnce = true;
    if (warm.length > 0) {
      warm = EMPTY_SESSIONS;
      notifyListeners();
    }
  }
  if (snapshot.origin !== "local" || !posts) return;
  post = send;
  if (!unsubscribe) unsubscribe = subscribeDeviceChats(schedule);
  if (snapshot.sessions === listed) return;
  listed = snapshot.sessions;
  schedule();
}

function schedule(): void {
  if (pendingDueAt !== undefined || !listed) return;
  const nowAt = Date.now();
  pendingDueAt = nowAt + POST_DELAY_MS;
  stopVisibility = onPageVisibilityChange((hidden) => {
    if (pendingDueAt === undefined) return;
    if (hidden) {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
      return;
    }
    const remaining = pendingDueAt - Date.now();
    if (remaining > 0) armTimer(remaining);
    else flush();
  });
  if (!isPageHidden()) armTimer(POST_DELAY_MS);
}

/// A new page's start (tests).
export function resetWarmNewTabForTests(): void {
  warm = EMPTY_SESSIONS;
  listedOnce = false;
  listed = undefined;
  posted = undefined;
  post = undefined;
  clearScheduled();
  unsubscribe?.();
  unsubscribe = undefined;
}
