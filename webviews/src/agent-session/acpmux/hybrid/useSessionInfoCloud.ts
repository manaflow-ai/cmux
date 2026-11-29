import { useMemo } from "react";
import { useExperimentSwitch } from "../../../experiments/switches";
import { useHeaderState } from "../header/headerState";
import { placeActions } from "../place/usePlace";
import { CLOUD_TOGGLE_SWITCH, type HybridBlocked } from "./hybridModel";
import type { SessionInfoCloudControl } from "./SessionInfoCloud";

/// Session Info's cloud control for the tab's own chat: where it may run, and Keep Running with the plan's slots when the
/// app sends `keep` (a known plan); without it there is no `setLit`, so that row is not drawn.
export function useSessionInfoCloud(
  session: string | undefined,
  say?: (text: string) => void,
): SessionInfoCloudControl | undefined {
  const on = useExperimentSwitch(CLOUD_TOGGLE_SWITCH);
  const { place } = useHeaderState();
  return useMemo(() => {
    if (!on || !place || !session) return undefined;
    const actions = placeActions(session, say);
    const keep = place.keep;
    const gate = place.gate ? { gate: place.gate } : {};
    if (!keep)
      return {
        view: { lit: false, pin: place.mode, at: place.at, used: 0, total: 0 },
        setPin: actions.setMode,
        ...gate,
      };
    return {
      view: { lit: keep.lit, waiting: keep.waiting, pin: place.mode, at: place.at, used: keep.used, total: keep.total },
      setLit: (on: boolean) => actions.setPriority(on ? "high" : "normal"),
      setPin: actions.setMode,
      ...gate,
    };
  }, [on, place, session, say]);
}

/// The subscription gate for the tab's chat (Rust `priority::Control::gate`, `place.gate`): set while the account is
/// signed out or has no cmux plan, so AutoCloud, Cloud and the AutoCloud share slider draw disabled with the gate's
/// one-line upsell (`blockedAction(gate.why)` is the click). Every gated control reads this one source.
export function useCloudGate(): HybridBlocked | undefined {
  return useHeaderState().place?.gate;
}
