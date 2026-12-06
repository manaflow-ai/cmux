import { useMemo } from "react";
import { useExperimentSwitch } from "../../../experiments/switches";
import { gatedPlaceModes } from "../autoCloudLab";
import { useAutoCloudLab } from "../chatDisplay";
import { useHeaderState } from "../header/headerState";
import { useCloudV2Place, type CloudV2Chat } from "../cloudV2Place";
import { placeActions } from "../place/usePlace";
import { CLOUD_TOGGLE_SWITCH } from "./hybridModel";
import type { SessionInfoCloudControl } from "./SessionInfoCloud";

/// Session Info's cloud control for the tab's own chat: where it may run, and Keep Running with the plan's slots when the
/// app sends `keep` (a known plan) under Cloud Toggle; without it there is no `setLit`, so that row is not drawn.
/// With the app's offered choices (`place.modes`) the control carries `modes`: the machine row picks Local, AutoCloud or
/// Cloud (SessionInfoCloud.tsx `MachinePlace`). On for everyone, no setting (Leo, 2026-12-01: "this is not an experiment.
/// dont do off by default"); a person without a plan sees the choices with the gate's line (Rust `priority::control`'s
/// `blocked`). The chat's move (`place.move`) and its Cancel and Retry come along, the same state the composer's chip
/// reads. The app decides what a pick does (`chatPlace.set`); this hook only reads and forwards.
export function useSessionInfoCloud(
  session: string | undefined,
  say?: (text: string) => void,
  own?: CloudV2Chat,
): SessionInfoCloudControl | undefined {
  const toggle = useExperimentSwitch(CLOUD_TOGGLE_SWITCH);
  const header = useHeaderState();
  const lab = useAutoCloudLab();
  // Cloud v2 (cloudV2Place.ts): the bridge's word of where the chat runs and the move the page runs for it.
  // `own`: the chat on screen as its summary says it, so a bridge chat never reads the app's place.
  const ownBridge = own?.onBridge === true;
  const ownPlace = own?.moved?.place;
  const ownPolicy = own?.moved?.policy;
  const ownChat = useMemo<CloudV2Chat | undefined>(
    () =>
      ownBridge
        ? { onBridge: true, ...(ownPlace && ownPolicy ? { moved: { place: ownPlace, policy: ownPolicy } } : {}) }
        : undefined,
    [ownBridge, ownPlace, ownPolicy],
  );
  const place = useCloudV2Place(header.place, session, lab, ownChat);
  return useMemo(() => {
    if (!place || !session) return undefined;
    // AutoCloud is behind its feature flag (`labs.autoCloud`, autoCloudLab.ts): off, its choice is not offered.
    const offered = place.modes?.length ? gatedPlaceModes(place.modes, lab) : [];
    const modes = offered.length ? offered : undefined;
    if (!toggle && !modes) return undefined;
    const actions = placeActions(session, say);
    const keep = toggle ? place.keep : undefined;
    // The move is this chat's only: the header's place follows the tab, and a move names its own chat.
    const move = place.move && (!place.move.session || place.move.session === session) ? place.move : undefined;
    const shared = {
      setPin: actions.setMode,
      cancel: actions.cancel,
      retry: actions.retry,
      ...(modes ? { modes } : {}),
      ...(place.blocked ? { blocked: place.blocked } : {}),
      ...(move ? { move } : {}),
      ...(say ? { say } : {}),
      ...(place.reserve ? { reserve: place.reserve, setReserve: actions.setReserve } : {}),
    };
    if (!keep) return { view: { lit: false, pin: place.mode, at: place.at, used: 0, total: 0 }, ...shared };
    return {
      view: { lit: keep.lit, waiting: keep.waiting, pin: place.mode, at: place.at, used: keep.used, total: keep.total },
      setLit: (on: boolean) => actions.setPriority(on ? "high" : "normal"),
      ...shared,
    };
  }, [toggle, lab, place, session, say]);
}
