// Prewarmed spare page adopted by Cmd-T (plans/cmux-next/new-tab.md section 2.2). The spare loads and
// connects before any tab exists; the host gives it the Cmd-T context (NewTabSparePool) and dispatches
// the real one at the key (AgentPaneView.adoptNewTab), before any later key, so the screen gets every key.
import { useCallback, useEffect, useState } from "react";
import { flushSync } from "react-dom";
import { newTabHost, type NewTabHost } from "../newTabModel";
import { EMPTY_OMNIBAR, omnibarActions, omnibarContext } from "../omnibar";
import { lacksSharedPart, wholeNewTab } from "./sharedPart";
import { AGENT_TONES } from "../subagents/agentTones";
import { revealedSubagent } from "../subagents/subagentPanes";
import { keepHandedTail } from "../tailCache";
import { anchorSeq, type ScrollAnchor } from "../transcript/scrollAnchors";

export const NEW_TAB_ADOPT_EVENT = "acpmux-newtab-adopt";
/// Host's open tabs/workspaces changed while the page shows (AgentPaneView.refreshNewTabPlaces).
export const NEW_TAB_PLACES_EVENT = "acpmux-newtab-places";

/// A tab opening an existing chat adopted this prewarmed page (AgentPaneView.adoptSession): the page
/// leaves New Tab and switches to that chat in place.
export const SESSION_ADOPT_EVENT = "acpmux-session-adopt";

/// The adopted chat, the turn to show (a subagent's pane), the host's kept chat tail if any (as
/// `chat.tail.get` answers, tailCache.ts), and the reader's place (`chat.scrollAnchor.get`'s answer):
/// null for none kept (opens at latest message). Absent: the page asks (older host, no place store).
export type SessionAdoption = {
  sessionId: string;
  revealTurn?: string;
  subagentTone?: number;
  tail?: unknown;
  scrollAnchor?: ScrollAnchor | null;
};

/// The place an adopt event carries: a place, null for none kept, undefined when unusable.
function adoptedPlace(value: unknown): ScrollAnchor | null | undefined {
  if (value === null) return null;
  if (typeof value !== "object" || value === undefined) return undefined;
  const { rowId, offset, seq } = value as { rowId?: unknown; offset?: unknown; seq?: unknown };
  return typeof rowId === "string" && rowId && typeof offset === "number" && Number.isFinite(offset)
    ? { rowId, offset, ...anchorSeq(seq) }
    : undefined;
}

/// The adoption an event's detail names; undefined when it names no session.
export function sessionAdoption(detail: unknown): SessionAdoption | undefined {
  if (typeof detail !== "object" || detail === null) return undefined;
  const { sessionId, revealTurn, subagentTone, tail, scrollAnchor } = detail as {
    sessionId?: unknown;
    revealTurn?: unknown;
    subagentTone?: unknown;
    tail?: unknown;
    scrollAnchor?: unknown;
  };
  if (typeof sessionId !== "string" || !sessionId) return undefined;
  const place = adoptedPlace(scrollAnchor);
  const validTone =
    typeof subagentTone === "number" &&
    Number.isInteger(subagentTone) &&
    subagentTone >= 0 &&
    subagentTone < AGENT_TONES
      ? subagentTone
      : undefined;
  const adoption: SessionAdoption = { sessionId };
  if (typeof revealTurn === "string" && revealTurn) adoption.revealTurn = revealTurn;
  if (validTone !== undefined) adoption.subagentTone = validTone;
  if (typeof tail === "object" && tail !== null && !Array.isArray(tail)) adoption.tail = tail;
  if (place !== undefined) adoption.scrollAnchor = place;
  return adoption;
}

/// Keeps the tail an adopt event carries so the switch draws the chat in the event's own turn, with no
/// host round trip (`chat.tail.get` races a 250 ms limit a busy main thread loses, leaving the pane empty
/// until acpmux's attach answered). True when kept; a page that read the chat itself keeps its own.
export function keepAdoptedTail(adoption: SessionAdoption): boolean {
  return adoption.tail !== undefined && keepHandedTail(adoption.sessionId, adoption.tail);
}

/// What an adoption does before its switch. A subagent's pane reveals the subagent first
/// (`revealsFirst`, before the switch, so the chat's rows never draw) and reads no place (`readsAnchor`
/// false: `chat.scrollAnchor.get` is a host round trip). Other adoptions read the reader's place, then
/// show their turn once open; an event carrying `scrollAnchor` asks nothing and switches in its own turn.
export function adoptionPlan(adoption: SessionAdoption): { readsAnchor: boolean; revealsFirst: boolean } {
  const subagent = adoption.revealTurn !== undefined && revealedSubagent(adoption.revealTurn) !== undefined;
  return { readsAnchor: !subagent && adoption.scrollAnchor === undefined, revealsFirst: subagent };
}

/// The place an adoption opens at without asking the host: the event's own (none kept: undefined, latest
/// message). Only when `adoptionPlan` reads no anchor.
export function carriedAnchor(adoption: SessionAdoption): (ScrollAnchor & { sessionId: string }) | undefined {
  return adoption.scrollAnchor ? { sessionId: adoption.sessionId, ...adoption.scrollAnchor } : undefined;
}

/// Calls `onAdopt` with each session adopt event, rendered inside the event so the next frame never
/// draws New Tab again.
export function useSessionAdoption(onAdopt: (adoption: SessionAdoption) => void): void {
  useEffect(() => {
    const handle = (event: Event) => {
      const adoption = sessionAdoption((event as CustomEvent).detail);
      if (adoption) flushSync(() => onAdopt(adoption));
    };
    window.addEventListener(SESSION_ADOPT_EVENT, handle);
    return () => window.removeEventListener(SESSION_ADOPT_EVENT, handle);
  }, [onAdopt]);
}

/// Context the host gave as the document committed (AgentPaneNavigation), for first render with no
/// round trip (cx-z9kz0). Undefined if late or not a New Tab page; `useEarlyNewTabContext` asks then.
export function injectedNewTabContext(): NewTabHost | undefined {
  const injected = (window as { __cmuxNewTabContext?: unknown }).__cmuxNewTabContext;
  return injected === undefined ? undefined : newTabHost({ newTab: injected });
}

/// A cold New Tab page's context before the handshake (cx-0rpl.10): the host answers `newTab.context`
/// at once while `ready` waits for acpmux, so the frame draws at first render and rows fill in later.
/// Calls `onContext` once; `applied` turns true so the handshake keeps what the page did since. Pages
/// that rendered with the injected context don't ask. A reply with no New Tab and a refused read are the
/// same no-op, as the chat view is opt-in (App `optsIntoChat`) (ask-acaf57cddd).
export function useEarlyNewTabContext(
  callNative: (method: string) => Promise<unknown>,
  onContext: (host: NewTabHost) => void,
): { readonly current: boolean } {
  const [applied] = useState(() => ({ current: injectedNewTabContext() !== undefined }));
  useEffect(() => {
    if (applied.current) return;
    let cancelled = false;
    void callNative("newTab.context")
      .then((reply) => {
        const host = cancelled ? undefined : newTabHost({ newTab: (reply as { newTab?: unknown } | null)?.newTab });
        if (host && !applied.current) {
          applied.current = true;
          onContext(host);
        }
      })
      .catch(() => undefined);
    return () => {
      cancelled = true;
    };
  }, [callNative, onContext, applied]);
  return applied;
}

/// Handshake answer for a page that drew New Tab from an earlier context (injected, or
/// `newTab.context`'s): keeps the page's state and takes only what that lacked: the folder the handshake
/// filled in (seed, start folder) and the Commands palette actions. Those are listed after the page shows
/// (NewTabPage.fillPaletteActions) and on a cold page their `acpmux-newtab-places` event can precede
/// `useNewTabPlaces` listening, so the handshake carries them.
export function withHandshakeNewTab(
  current: NewTabHost | undefined,
  handshake: { newTab?: unknown; cwd?: unknown },
): NewTabHost | undefined {
  if (!current) return current;
  const cwd = !current.cwd && typeof handshake.cwd === "string" && handshake.cwd ? handshake.cwd : undefined;
  // Handshake's own part joined with the shared part, which holds the actions (sharedPart.ts).
  const newTab = wholeNewTab(handshake.newTab);
  const omnibar = typeof newTab === "object" && newTab !== null ? (newTab as { omnibar?: unknown }).omnibar : undefined;
  const actions =
    !current.omnibar?.actions?.length && typeof omnibar === "object" && omnibar !== null
      ? omnibarActions((omnibar as { actions?: unknown }).actions)
      : undefined;
  if (!cwd && !actions?.length) return current;
  const next: NewTabHost = { ...current };
  if (cwd) next.cwd = cwd;
  if (actions?.length) next.omnibar = { ...(current.omnibar ?? EMPTY_OMNIBAR), actions };
  return next;
}

/// `current` plus the shared part of `whole` (kinds' chords, project folders, design, bar lists except
/// open tabs), which a context carrying only the page's own part lacks. The own part stays.
export function withSharedPart(current: NewTabHost | undefined, whole: NewTabHost): NewTabHost | undefined {
  if (!current) return current;
  const { projects, omnibar } = whole;
  const next: NewTabHost = {
    ...current,
    hotkeys: whole.hotkeys,
    layout: whole.layout,
  };
  if (projects) next.projects = projects;
  if (omnibar) next.omnibar = { ...omnibar, tabs: current.omnibar?.tabs ?? omnibar.tabs };
  return next;
}

/// For a context that came as the page's own part with no shared part in the document
/// (`lacksSharedPart`: host mark and document differ): asks again, as `newTab.context` always carries it,
/// and `update` merges it in place (`withSharedPart`). Each adopt event is checked here; the returned
/// check serves contexts a reply carried (the handshake).
export function useLostSharedPart(
  callNative: (method: string) => Promise<unknown>,
  update: (apply: (host: NewTabHost | undefined) => NewTabHost | undefined) => void,
): (newTab: unknown) => void {
  const check = useCallback(
    (newTab: unknown) => {
      if (!lacksSharedPart(newTab)) return;
      void callNative("newTab.context").then(
        (reply) => {
          const whole = newTabHost({ newTab: (reply as { newTab?: unknown } | null)?.newTab });
          if (whole) update((host) => withSharedPart(host, whole));
        },
        () => {},
      );
    },
    [callNative, update],
  );
  useEffect(() => {
    const handle = (event: Event) => check((event as CustomEvent).detail);
    window.addEventListener(NEW_TAB_ADOPT_EVENT, handle);
    return () => window.removeEventListener(NEW_TAB_ADOPT_EVENT, handle);
  }, [check]);
  return check;
}

/// Two contexts draw the same screen if they differ at most in input token (per Cmd-T), the chat's start
/// folder, a split's inherited chat pick (`startAs`, applied in place when adopting a parked spare), and
/// the bar's places (open tabs, workspaces, actions; places events update them in place). A spare prepared
/// with the tab's context (NewTabSparePool) gets such an adopt on both Cmd-T and Cmd-D.
function isIgnoredAdoptField(key: string): boolean {
  return key === "inputToken" || key === "omnibar" || key === "start" || key === "startAs";
}

export function sameNewTabScreen(a: NewTabHost | undefined, b: NewTabHost): boolean {
  if (!a) return false;
  // Clearing or replacing an already-applied `startAs` (recycling a closed split tab at rest) still
  // remounts so runMode, machine, and folder picks reset cleanly.
  if (a.startAs !== undefined && !sameValue(a.startAs, b.startAs)) return false;
  // Start folder is the chat's: an adopt applies it in place (App adoptNewTab).
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  let leftCount = 0;
  for (const key in left) {
    if (!Object.prototype.hasOwnProperty.call(left, key) || isIgnoredAdoptField(key)) continue;
    const lv = left[key];
    if (lv === undefined) continue;
    leftCount += 1;
    if (!Object.prototype.hasOwnProperty.call(right, key)) return false;
    const rv = right[key];
    if (rv === undefined || !sameValue(lv, rv)) return false;
  }
  let rightCount = 0;
  for (const key in right) {
    if (!Object.prototype.hasOwnProperty.call(right, key) || isIgnoredAdoptField(key)) continue;
    if (right[key] !== undefined) rightCount += 1;
  }
  return leftCount === rightCount;
}

/// Deep equality of plain JSON values, key order ignored.
function sameValue(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  const aIsArray = Array.isArray(a);
  if (aIsArray !== Array.isArray(b)) return false;
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  let leftCount = 0;
  for (const key in left) {
    if (!Object.prototype.hasOwnProperty.call(left, key)) continue;
    const lv = left[key];
    if (lv === undefined) continue;
    leftCount += 1;
    if (!Object.prototype.hasOwnProperty.call(right, key)) return false;
    const rv = right[key];
    if (rv === undefined || !sameValue(lv, rv)) return false;
  }
  let rightCount = 0;
  for (const key in right) {
    if (!Object.prototype.hasOwnProperty.call(right, key)) continue;
    if (right[key] !== undefined) rightCount += 1;
  }
  return leftCount === rightCount;
}

/// Calls `onAdopt` with each adopt event's context; returns the adoption count, a key that remounts the
/// screen. If the context draws the screen `current()` shows (`sameNewTabScreen`), token and places apply
/// in place with no remount, so the spare's first frame after Cmd-T is final (SHORTCUT FRAMES F2: a
/// remount dropped the sign-in line and folder trust card for frames).
export function useNewTabAdoption(onAdopt: (host: NewTabHost) => void, current?: () => NewTabHost | undefined): number {
  const [generation, setGeneration] = useState(0);
  useEffect(() => {
    const handle = (event: Event) => {
      const host = newTabHost({ newTab: (event as CustomEvent).detail });
      if (!host) return;
      const remount = !sameNewTabScreen(current?.(), host);
      // Render inside this event, before WebKit delivers the next key; later rendering would drop keys typed
      // into the old field.
      flushSync(() => {
        onAdopt(host);
        if (remount) setGeneration((value) => value + 1);
      });
    };
    window.addEventListener(NEW_TAB_ADOPT_EVENT, handle);
    return () => window.removeEventListener(NEW_TAB_ADOPT_EVENT, handle);
  }, [onAdopt, current]);
  return generation;
}

/// Takes each places event's open tabs, workspaces (and palette actions if present) into the shown bar
/// in place, so typed text and caret stay (Leo 2026-10-11: rows for workspaces gone since stayed listed).
export function useNewTabPlaces(
  update: (apply: (host: NewTabHost | undefined) => NewTabHost | undefined) => void,
): void {
  useEffect(() => {
    const handle = (event: Event) => {
      const places = omnibarContext((event as CustomEvent).detail);
      if (!places) return;
      update((host) => {
        if (!host) return host;
        const omnibar = {
          ...(host.omnibar ?? places),
          tabs: places.tabs,
          workspaces: places.workspaces,
        };
        // Palette actions arrive after the page shows (AgentPaneView.refreshNewTabActions).
        if (places.actions?.length) omnibar.actions = places.actions;
        return { ...host, omnibar };
      });
    };
    window.addEventListener(NEW_TAB_PLACES_EVENT, handle);
    return () => window.removeEventListener(NEW_TAB_PLACES_EVENT, handle);
  }, [update]);
}
