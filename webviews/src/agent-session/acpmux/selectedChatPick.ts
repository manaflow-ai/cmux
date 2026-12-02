// The chat the person last sent a message in is what the next new chat starts as (Austin 2026-12-01:
// "instead of cmd N doing it from the last selected workspace, maybe we just do the last used one
// instead ... we should do this for cloud and local stuff"). Cmd+N, Cmd+D and Cmd+Shift+D all open a
// New Tab page, which starts on the remembered agent and model (lastPick.ts for This Mac,
// cloudLastPick.ts for Cloud), the remembered place (lastNewChatPlace.ts) and the remembered folder
// (newtab/startedProject.ts: This Mac's started project, Cloud's repository pick). A started chat
// writes its own agent, model, place and folder there when the person sends in it
// (``announceChatSent``, from the composer's send), never when it merely takes focus or its workspace
// is shown: clicking through workspaces leaves the next new chat where the person last worked.
//
// Before (#71718), a chat wrote them when it took the keyboard or became visible, so Cmd+N followed the
// selected workspace. Before that, a pick in a started chat was that chat's only (#63966).
import { useEffect } from "react";
import { callNative } from "./callNative";
import { chatMachine, chatPlace } from "./chatMachine";
import { cloudLastPick, rememberCloudPick } from "./cloudLastPick";
import { isDefaultChoice } from "./defaultChoice";
import { type PickedPlace, lastNewChatPlace, rememberNewChatPlace } from "./lastNewChatPlace";
import { DEFAULT_PICK_MODEL, type LastPick, isLastPick, lastPick, rememberPick } from "./lastPick";
import type { AcpmuxSnapshot } from "./model";
import { newChatModeFor, rememberNewChatMode } from "./newChatMode";
import {
  cloudPickChoices,
  rememberCloudPick as rememberCloudFolder,
  rememberedStartedProject,
  rememberStartedProject,
} from "./newtab/startedProject";
import { cloudRepositoryPick } from "./sourcePickerModel";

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
  /// This Mac's started project (newtab/startedProject.ts): the folder a local New Tab starts in.
  startedProject: () => string | undefined;
  rememberStartedProject: (folder: string) => void;
  /// Cloud's folder pick (`github:owner/name`, `git:URL`): the folder a Cloud New Tab starts in.
  cloudFolder: () => string | undefined;
  rememberCloudFolder: (folder: string) => void;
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
  startedProject: () => rememberedStartedProject(),
  rememberStartedProject: (folder) => rememberStartedProject(folder, callNative),
  cloudFolder: () => cloudPickChoices()[0],
  rememberCloudFolder: (folder) => rememberCloudFolder(folder, callNative),
};

/// Remembers `chat` as the next new chat's start: This Mac's last pick (model, level, Fast, mode) and
/// started project for a chat here, Cloud's (model, level, mode) and repository for a Cloud chat (a
/// Cloud chat's own folder is the machine's: only a `github:`/`git:` pick is portable, so a chat on a
/// machine's checkout leaves Cloud's last repository), only the machine for a peer's chat (its models
/// and folders are that machine's).
/// What is already remembered is not written again: sending twice in the same chat sends the app nothing.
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
    const folder = chat.folder?.replace(/(.)\/+$/, "$1");
    if (folder && stores.startedProject() !== folder) stores.rememberStartedProject(folder);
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
    const repository = cloudRepositoryPick(chat.folder);
    if (repository && stores.cloudFolder() !== repository) stores.rememberCloudFolder(repository);
  }
  if (!samePlace(stores.lastNewChatPlace(), chat.place)) stores.rememberNewChatPlace(chat.place);
}

/// The composer's send in a started chat (`sessionId`): that chat becomes the next new chat's start.
const CHAT_SENT_EVENT = "cmux:selected-chat-sent";

/// The person sent a message in started chat `sessionId` (the composer's send, whichever way it is
/// delivered: at once, queued, held for trust or offline). Its picker notes it (``useSelectedChatPick``).
export function announceChatSent(sessionId: string): void {
  try {
    globalThis.dispatchEvent?.(new CustomEvent(CHAT_SENT_EVENT, { detail: { sessionId } }));
  } catch {
    // No event target (a test without a DOM): nothing listens either.
  }
}

/// `send` (the composer's `onSend`), announcing the chat `sessionId()` names at the press
/// (``announceChatSent``) once the send went: a result other than false, or a promise that resolved
/// (the host took it). False (the prompt stays) or a rejected promise (refused) announces nothing.
export function announcingSend<A extends unknown[], R>(
  sessionId: () => string | undefined,
  send: (...args: A) => R,
): (...args: A) => R {
  return (...args: A): R => {
    const chat = sessionId();
    const sent = send(...args);
    if (!chat) return sent;
    if (typeof (sent as { then?: unknown } | undefined)?.then === "function") {
      void (sent as PromiseLike<unknown>).then(
        () => announceChatSent(chat),
        () => undefined,
      );
    } else if (sent !== false) {
      announceChatSent(chat);
    }
    return sent;
  };
}

/// Notes `chat` (``noteSelectedChat``) when the person sends in it (``announceChatSent`` for
/// `sessionId`). Focusing the chat or showing its workspace notes nothing. Undefined (no started chat,
/// a harness still switching) notes nothing.
export function useSelectedChatPick(
  chat: SelectedChat | undefined,
  sessionId?: string,
  stores: SelectedChatStores = pageStores,
): void {
  // The chat as it is now, by value: the listener re-subscribes when it changes.
  const key = chat ? JSON.stringify(chat) : "";
  useEffect(() => {
    if (!sessionId || !key) return;
    const current = JSON.parse(key) as SelectedChat;
    const onSent = (event: Event) => {
      if ((event as CustomEvent<{ sessionId?: string }>).detail?.sessionId !== sessionId) return;
      noteSelectedChat(current, stores);
    };
    globalThis.addEventListener?.(CHAT_SENT_EVENT, onSent);
    return () => globalThis.removeEventListener?.(CHAT_SENT_EVENT, onSent);
  }, [key, sessionId, stores]);
}
