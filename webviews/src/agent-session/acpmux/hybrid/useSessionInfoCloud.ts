import { useMemo } from "react";
import { useExperimentSwitch } from "../../../experiments/switches";
import { useHeaderState } from "../header/headerState";
import { placeActions } from "../place/usePlace";
import { CLOUD_TOGGLE_SWITCH, type HybridBlocked } from "./hybridModel";
import type { SessionInfoCloudControl } from "./SessionInfoCloud";

/// Session Info's cloud control for the tab's own chat: where it may run, and Keep Running with the plan's slots when the
/// app sends `keep` (a known plan) under Cloud Toggle; without it there is no `setLit`, so that row is not drawn.
/// With the app's offered choices (`place.modes`) the control carries `modes`: the machine row picks Local, AutoCloud or
/// Cloud (SessionInfoCloud.tsx `MachinePlace`). On for everyone, no setting (Leo, 2026-12-01: "this is not an experiment.
/// dont do off by default"); a person without a plan sees the choices with the gate's line (Rust `priority::control`'s
/// `blocked`). The chat's move (`place.move`) and its Cancel and Retry come along, the same state the composer's chip
/// reads. The app decides what a pick does (`chatPlace.set`); this hook only reads and forwards. Rust's account-wide
/// subscription gate (`priority::Control::gate`, `place.gate`) closes the same choices as `blocked` for every chat,
/// one already in Cloud too (Local stays open), and turns Keep Running off.
export function useSessionInfoCloud(
  session: string | undefined,
  say?: (text: string) => void,
): SessionInfoCloudControl | undefined {
  const toggle = useExperimentSwitch(CLOUD_TOGGLE_SWITCH);
  const { place } = useHeaderState();
  return useMemo(() => {
    if (!place || !session) return undefined;
    const modes = place.modes?.length ? place.modes : undefined;
    if (!toggle && !modes) return undefined;
    const actions = placeActions(session, say);
    const keep = toggle && !place.gate ? place.keep : undefined;
    const closed = place.gate ?? place.blocked;
    // The move is this chat's only: the header's place follows the tab, and a move names its own chat.
    const move = place.move && (!place.move.session || place.move.session === session) ? place.move : undefined;
    const shared = {
      setPin: actions.setMode,
      cancel: actions.cancel,
      retry: actions.retry,
      ...(modes ? { modes } : {}),
      ...(closed ? { blocked: closed } : {}),
      ...(move ? { move } : {}),
      ...(say ? { say } : {}),
    };
    if (!keep) return { view: { lit: false, pin: place.mode, at: place.at, used: 0, total: 0 }, ...shared };
    return {
      view: { lit: keep.lit, waiting: keep.waiting, pin: place.mode, at: place.at, used: keep.used, total: keep.total },
      setLit: (on: boolean) => actions.setPriority(on ? "high" : "normal"),
      ...shared,
    };
  }, [toggle, place, session, say]);
}

/// The subscription gate for the tab's chat (Rust `priority::Control::gate`, `place.gate`): set while the account is
/// signed out or has no cmux plan, so AutoCloud, Cloud and the AutoCloud share slider draw disabled with the gate's
/// one-line upsell. Every gated control reads this one source.
export function useCloudGate(): HybridBlocked | undefined {
  return useHeaderState().place?.gate;
}
