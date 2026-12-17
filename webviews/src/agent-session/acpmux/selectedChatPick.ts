// The chat the person is on is what the next new chat starts as (Austin 2026-12-01: "it should carry
// over whatever old chat that i had (whatever is currently selected) and it should take account cloud
// chats ... cmd d should be similar as well and cmd shift d as well.. it should take from what was
// selected or what was last selected"). Cmd+N, Cmd+D and Cmd+Shift+D all open a New Tab page, which
// starts on the remembered agent and model (lastPick.ts for This Mac, cloudLastPick.ts for Cloud) and
// the remembered place (lastNewChatPlace.ts). A started chat writes its own agent, model and place
// there while it has the keyboard: when it takes focus, and when its agent or model changes while it
// has it. The chat left last is then the "last selected" one, so a New Tab opened from a page that is
// no chat (a terminal, a browser) starts as that chat.
//
// Before, a pick in a started chat was that chat's only (#63966, Leo 2026-11-27: "it should purely
// just be new tab"), so Cmd+N from a chat on Fable 5.2 opened on Opus 5.5, New Tab's own last pick.
import { useEffect, useRef } from "react";
import { chatMachine, chatPlace } from "./chatMachine";
import { cloudLastPick, rememberCloudPick } from "./cloudLastPick";
import { isDefaultChoice } from "./defaultChoice";
import { type PickedPlace, lastNewChatPlace, rememberNewChatPlace } from "./lastNewChatPlace";
import { DEFAULT_PICK_MODEL, type LastPick, isLastPick, lastPick, rememberPick } from "./lastPick";
import type { AcpmuxSnapshot } from "./model";
import { newChatModeFor, rememberNewChatMode } from "./newChatMode";

/// A started chat as the next new chat would start: its agent, its model (none: the agent's own
/// default), its level, its Fast mode, its permission mode, its folder and where it runs.
/// `optionsLoaded`: false while the session has not yet reported its config options (so an absent
/// level or Fast value does not clear what was already remembered for the same agent).
export type SelectedChat = {
  harness: string;
  model?: string;
  effort?: string;
  fast?: string;
  mode?: string;
  optionsLoaded?: boolean;
  folder?: string;
  place: PickedPlace;
};

/// Where a started chat runs, as a new chat's place names it: Cloud for a chat on a Cloud machine (by
/// its summary or the page's own route to the person's Cloud machine), the peer for a chat acpmux runs
/// on another machine it lists, This Mac for one this Mac's acpmux runs. Undefined for a chat reached
/// over the app's wire to another machine: this Mac's New Tab names no such place.
export function selectedChatPlace(
  snapshot: Pick<AcpmuxSnapshot, "summary" | "origin" | "ownerCloud" | "peerKinds">,
): PickedPlace | undefined {
  const summary = snapshot.summary;
  const route = chatPlace(snapshot);
  if (chatMachine(summary, undefined, snapshot.peerKinds, route).kind === "cloud") return { kind: "cloud" };
  if (summary?.peer) return { kind: "machine", peer: summary.peer };
  if (route.origin === "remote" || route.origin === "peer" || (summary?.host && summary.hostKind !== "local"))
    return undefined;
  return { kind: "local" };
}

/// The model a pick remembers (lastPick.ts rememberPick): the agent's own default as "default".
function pickModel(model: string | undefined): string {
  return !model || isDefaultChoice({ id: model }) ? DEFAULT_PICK_MODEL : model;
}

function samePlace(a: PickedPlace | undefined, b: PickedPlace): boolean {
  return a?.kind === b.kind && (a.kind !== "machine" || (b.kind === "machine" && a.peer === b.peer));
}

export type SelectedChatStores = {
  rememberPick: typeof rememberPick;
  isLastPick: typeof isLastPick;
  lastPick: typeof lastPick;
  rememberCloudPick: typeof rememberCloudPick;
  cloudLastPick: typeof cloudLastPick;
  newChatModeFor: typeof newChatModeFor;
  rememberNewChatMode: typeof rememberNewChatMode;
  rememberNewChatPlace: (place: PickedPlace) => void;
  lastNewChatPlace: () => PickedPlace | undefined;
};

const pageStores: SelectedChatStores = {
  rememberPick,
  isLastPick,
  lastPick,
  rememberCloudPick,
  cloudLastPick,
  newChatModeFor,
  rememberNewChatMode,
  rememberNewChatPlace: (place) => rememberNewChatPlace(place),
  lastNewChatPlace: () => lastNewChatPlace(),
};

/// Remembers `chat` as the next new chat's start: This Mac's last pick (model, level, Fast, mode) for
/// a chat here, Cloud's (model, level, mode) for a Cloud chat, only the machine for a peer's chat
/// (its models are that machine's).
/// What is already remembered is not written again: focusing the same chat twice sends the app nothing.
export function noteSelectedChat(chat: SelectedChat, stores: SelectedChatStores = pageStores): void {
  if (!chat.harness) return;
  const exactOptions = chat.optionsLoaded !== false;
  const effort = chat.effort && chat.effort !== "default" ? chat.effort : undefined;
  const fast = chat.fast || undefined;
  if (chat.place.kind === "local") {
    const before = exactOptions ? undefined : stores.lastPick(chat.folder);
    const sameHarness = before?.harness === chat.harness;
    const keptEffort = effort ?? (sameHarness ? before.effort : undefined);
    const keptFast = fast ?? (sameHarness ? before.fast : undefined);
    const pick: LastPick = {
      harness: chat.harness,
      model: pickModel(chat.model),
      ...(keptEffort ? { effort: keptEffort } : {}),
      ...(keptFast ? { fast: keptFast } : {}),
    };
    if (!stores.isLastPick(pick, chat.folder)) stores.rememberPick(pick, chat.folder, undefined, true);
    if (chat.mode && stores.newChatModeFor("local", chat.harness) !== chat.mode)
      stores.rememberNewChatMode("local", chat.harness, chat.mode);
  } else if (chat.place.kind === "cloud") {
    const model = chat.model && !isDefaultChoice({ id: chat.model }) ? chat.model : undefined;
    const before = stores.cloudLastPick();
    const keptEffort = exactOptions
      ? effort
      : (effort ?? (before?.harness === chat.harness ? before.effort : undefined));
    // Exact: a chat back on its agent's default model or level makes the next Cloud chat start on it
    // too, not on the model or level remembered before.
    if (before?.harness !== chat.harness || before.model !== model || before.effort !== keptEffort)
      stores.rememberCloudPick(
        { harness: chat.harness, ...(model ? { model } : {}), ...(keptEffort ? { effort: keptEffort } : {}) },
        undefined,
        true,
      );
    if (chat.mode && stores.newChatModeFor("cloud", chat.harness) !== chat.mode)
      stores.rememberNewChatMode("cloud", chat.harness, chat.mode);
  }
  if (!samePlace(stores.lastNewChatPlace(), chat.place)) stores.rememberNewChatPlace(chat.place);
}

function pageHasFocus(): boolean {
  try {
    return globalThis.document?.hasFocus?.() === true;
  } catch {
    return false;
  }
}

function pageIsVisible(): boolean {
  try {
    return globalThis.document?.visibilityState === "visible";
  } catch {
    return false;
  }
}

/// Notes `chat` (``noteSelectedChat``) while its page is shown or has the keyboard: when it takes
/// focus, when its workspace/tab becomes visible (e.g. switching workspaces from the sidebar while
/// focus stays outside the chat WebView), when its agent, model, level, folder or place changes while
/// focused, or once its session/options load while already visible. Undefined (no started chat, a
/// harness still switching) notes nothing.
export function useSelectedChatPick(chat: SelectedChat | undefined, sessionId?: string): void {
  const key = chat ? JSON.stringify(chat) : "";
  const visibleKey = chat
    ? `${sessionId ?? ""}\u0000${chat.optionsLoaded !== false ? "1" : "0"}\u0000${chat.mode ? "1" : "0"}`
    : "";
  const notedVisible = useRef<string | undefined>(undefined);
  useEffect(() => {
    if (!key) return;
    const parsed = JSON.parse(key) as SelectedChat;
    const note = () => {
      if (pageIsVisible()) notedVisible.current = visibleKey;
      noteSelectedChat(parsed);
    };
    if (pageHasFocus()) {
      note();
    } else if (pageIsVisible() && notedVisible.current !== visibleKey) {
      note();
    }
    const onVisibility = () => {
      if (pageIsVisible()) {
        note();
      } else {
        notedVisible.current = undefined;
      }
    };
    globalThis.addEventListener?.("focus", note);
    globalThis.document?.addEventListener?.("visibilitychange", onVisibility);
    return () => {
      globalThis.removeEventListener?.("focus", note);
      globalThis.document?.removeEventListener?.("visibilitychange", onVisibility);
    };
  }, [key, visibleKey]);
}
