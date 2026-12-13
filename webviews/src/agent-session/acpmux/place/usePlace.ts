import { useMemo } from "react";
import { callNative } from "../callNative";
import { cloudV2Mover, cloudV2PlaceOf, cloudV2Retry, cloudV2SetMode } from "../cloudV2Place";
import { sayActionRefusal } from "../actionRefusal";
import { cloudReleaseAllowsMove, headerState, useHeaderState } from "../header/headerState";
import { translate } from "../i18n";
import type { PlaceMode } from "./placeModel";
import { releaseFlagOn } from "../../../experiments/releaseFlags";

/// What the place controls ask of the app. Drawing only: the app decides (chatPlace.set moves a local
/// chat to its Cloud VM, brings a Cloud one back, or sets Auto; the refusal's reason comes back as
/// a toast).
export interface PlaceActions {
  setMode(mode: PlaceMode): void;
  /// Keep Running on (`high`) or off (`normal`): `chatPriority.set`.
  setPriority(priority: "high" | "normal"): void;
  cancel(): void;
  retry(): void;
}

export interface EvacuateActions {
  /// Every chat on this Mac, or just `sessions`.
  evacuate(sessions?: readonly string[]): void;
  /// Bring the evacuated chats (or all Cloud chats; or just `sessions`) back to This Mac.
  bringBack(sessions?: readonly string[]): void;
  /// Stop the running Evacuate; chats already in Cloud stay there.
  cancelEvacuate(): void;
  /// A chat's place from the chat list.
  setMode(session: string, mode: PlaceMode): void;
}

const refusal = (say: ((text: string) => void) | undefined) =>
  say
    ? sayActionRefusal(say, () => translate("composer.offloadNotRun", { action: translate("place.label") }))
    : () => undefined;

/// What only the page knows of what a move carries: the prompts queued behind the turn and an unsent
/// draft. Read when the person picks, so the card's list is what is there then.
export interface PlaceClaims {
  readonly queued: number;
  readonly hasDraft: boolean;
}

function placeKind(place: ReturnType<typeof cloudV2PlaceOf>): "local" | "cloud" | undefined {
  return place?.at === "local" || place?.at === "cloud" ? place.at : undefined;
}

function modeKind(mode: PlaceMode): "local" | "cloud" | undefined {
  return mode === "local" || mode === "cloud" ? mode : undefined;
}

/// The calls bound to `session`: the app runs them only while its tab still shows that chat. A place
/// pick and a Retry send `claims()` (chatPlace.set, chatMove.retry take `queued` and `hasDraft`).
export function placeActions(session: string, say?: (text: string) => void, claims?: () => PlaceClaims): PlaceActions {
  const fail = refusal(say);
  const blocked = () => {
    say?.(translate("composer.offloadNotRun", { action: translate("place.label") }));
  };
  const run = (payload: Record<string, unknown>) => void callNative("action.run", { ...payload, session }).catch(fail);
  const carried = () => (claims ? { ...claims() } : {});
  const currentPlace = () => cloudV2PlaceOf(headerState().place, session, false);
  // Cloud v2 (cloudV2Place.ts): the bridge moves chats, so a pick or a Retry is asked of it first; one that is not
  // its own (Cloud v2 off, the app's own Cloud chat) is the app's as before.
  // `payload` is read at the pick (the queue and draft as they are then), and with Cloud v2 off the app is asked
  // at once, as before.
  const orApp = (v2: () => Promise<boolean>, payload: Record<string, unknown>) => {
    if (!cloudV2Mover()) return run(payload);
    void v2().then(
      (took) => {
        if (!took) run(payload);
      },
      (error: unknown) => say?.(error instanceof Error ? error.message : String(error)),
    );
  };
  return {
    setMode: (mode) => {
      if (!cloudReleaseAllowsMove(placeKind(currentPlace()), modeKind(mode), releaseFlagOn("cloudRelease"))) {
        blocked();
        return;
      }
      orApp(() => cloudV2SetMode(session, mode), { id: "chatPlace.set", mode, ...carried() });
    },
    setPriority: (priority) => run({ id: "chatPriority.set", priority }),
    cancel: () => run({ id: "chatMove.cancel" }),
    retry: () => {
      const move = currentPlace()?.move;
      if (!releaseFlagOn("cloudRelease") && (move?.direction === "toCloud" || move?.direction === "toLocal")) {
        blocked();
        return;
      }
      orApp(() => cloudV2Retry(session), { id: "chatMove.retry", ...carried() });
    },
  };
}

export function evacuateActions(say?: (text: string) => void): EvacuateActions {
  const fail = refusal(say);
  const blocked = () => {
    say?.(translate("composer.offloadNotRun", { action: translate("place.label") }));
  };
  const currentPlace = (session: string) => cloudV2PlaceOf(headerState().place, session, false);
  return {
    evacuate: (sessions) => {
      if (!releaseFlagOn("cloudRelease")) {
        blocked();
        return;
      }
      void callNative("action.run", { id: "cloudEvacuate", ...(sessions ? { sessions: [...sessions] } : {}) }).catch(
        fail,
      );
    },
    bringBack: (sessions) => {
      if (!releaseFlagOn("cloudRelease")) {
        blocked();
        return;
      }
      void callNative("action.run", {
        id: "cloudBringBackAll",
        ...(sessions ? { sessions: [...sessions] } : {}),
      }).catch(fail);
    },
    cancelEvacuate: () => void callNative("action.run", { id: "cloudEvacuate.cancel" }).catch(fail),
    // A row names its chat in `sessions`: `session` is the tab's own chat, which the app refuses once the tab shows another.
    setMode: (session, mode) => {
      const place = currentPlace(session);
      if (!cloudReleaseAllowsMove(placeKind(place), modeKind(mode), releaseFlagOn("cloudRelease"))) {
        blocked();
        return;
      }
      void callNative("action.run", { id: "chatPlace.set", mode, sessions: [session] }).catch(fail);
    },
  };
}

/// The chat's place from `pane.tabState`, and its actions.
export function usePlace(session: string | undefined, say?: (text: string) => void) {
  const { place, evacuate } = useHeaderState();
  const actions = useMemo(() => (session ? placeActions(session, say) : undefined), [session, say]);
  return { place, evacuate, actions };
}
