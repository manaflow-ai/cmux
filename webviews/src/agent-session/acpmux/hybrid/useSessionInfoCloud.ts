import { useMemo } from "react";
import { useExperimentSwitch } from "../../../experiments/switches";
import { autoCloudOn } from "../autoCloud";
import { useAutoCloudKey } from "../../../chat/transcript/chatDisplay";
import { useCloudPlan } from "../../../chat/transcript/cloudMachines";
import { useHeaderState } from "../../../chat/transcript/header/headerState";
import { placeActions } from "../place/usePlace";
import { CLOUD_TOGGLE_SWITCH } from "../../../chat/transcript/hybrid/hybridModel";
import type { SessionInfoCloudControl } from "./SessionInfoCloud";

/// Session Info's cloud control for the tab's own chat: where it may run, and Keep Running with the plan's slots when the
/// app sends `keep` (a known plan) under Cloud Toggle; without it there is no `setLit`, so that row is not drawn.
/// With AutoCloud on (the `cloud.autoCloud` key, default off, and an active plan) and the app's offered choices
/// (`place.modes`), the control carries `modes`: the machine row picks Local, AutoCloud or Cloud (SessionInfoCloud.tsx
/// `MachinePlace`). The app decides what a pick does (`chatPlace.set`); this hook only reads and forwards.
export function useSessionInfoCloud(
  session: string | undefined,
  say?: (text: string) => void,
): SessionInfoCloudControl | undefined {
  const toggle = useExperimentSwitch(CLOUD_TOGGLE_SWITCH);
  const autoCloud = autoCloudOn({ key: useAutoCloudKey(), plan: useCloudPlan() });
  const { place } = useHeaderState();
  return useMemo(() => {
    if (!place || !session) return undefined;
    const modes = autoCloud && place.modes?.length ? place.modes : undefined;
    if (!toggle && !modes) return undefined;
    const actions = placeActions(session, say);
    const keep = toggle ? place.keep : undefined;
    const withModes = modes ? { modes } : {};
    if (!keep)
      return {
        view: { lit: false, pin: place.mode, at: place.at, used: 0, total: 0 },
        setPin: actions.setMode,
        ...withModes,
      };
    return {
      view: { lit: keep.lit, waiting: keep.waiting, pin: place.mode, at: place.at, used: keep.used, total: keep.total },
      setLit: (on: boolean) => actions.setPriority(on ? "high" : "normal"),
      setPin: actions.setMode,
      ...withModes,
    };
  }, [toggle, autoCloud, place, session, say]);
}
