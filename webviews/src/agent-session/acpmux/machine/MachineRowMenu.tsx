// Session Info's machine row: the composer machine chip's own menu (MachineChip.tsx `MachineChipView`), opened from
// the row (Leo, 2026-12-01: "the device name section can be like either context menu where it's like the bottom center
// composer thing"). A menu, not a toggle: a move has more than two places to go (each device by name), takes time and
// can fail, which a switch cannot show. It reads the same state the chip reads (`pane.tabState`'s `place`, `moves`,
// `moveTargets`) and runs the same app actions; no state of its own.
import { useMemo } from "react";
import { useReleaseFlag } from "../../../experiments/releaseFlags";
import { offloadReasonsOf } from "../environments";
import { useAutoCloudLab } from "../chatDisplay";
import { useCloudV2Place } from "../cloudV2Place";
import { moveTargetsForCloudRelease, useHeaderState } from "../header/headerState";
import type { SessionInfoCloudControl } from "../hybrid/SessionInfoCloud";
import { MachineChipView } from "./MachineChip";
import { machineChipActions } from "./machineChipActions";
import type { MachineChooserLook } from "./MachineChip";
import type { MachineChipWhere } from "./machineChipModel";
import { offloadsOf, sessionMachineMoves } from "./sessionMachineMoves";

export function MachineRowMenu({
  session,
  machine,
  localName,
  control,
  say,
  chooser,
}: {
  session: string;
  machine: MachineChipWhere;
  localName?: string | undefined;
  /// The chat's place choices and the plan's gate (useSessionInfoCloud), at the menu's foot.
  control?: SessionInfoCloudControl | undefined;
  say?: ((text: string) => void) | undefined;
  /// The chooser's look (gallery-only alternates; `list` ships).
  chooser?: MachineChooserLook | undefined;
}) {
  const header = useHeaderState();
  const { moves, moveReasons, moveTargets } = header;
  const cloudOn = useReleaseFlag("cloudRelease");
  // Cloud v2 (cloudV2Place.ts): the row's place and move are the bridge's.
  const place = useCloudV2Place(header.place, session, useAutoCloudLab());
  const offloads = useMemo(() => offloadsOf(moves), [moves, cloudOn]);
  const offloadReasons = useMemo(() => offloadReasonsOf(offloads, moveReasons), [offloads, moveReasons]);
  const actions = useMemo(() => {
    const moves = sessionMachineMoves(session, say, undefined, machine.kind);
    return machineChipActions(session, moves.move, moves.moveTo, say);
  }, [session, say]);
  const choices = control?.modes?.length
    ? {
        modes: control.modes,
        pin: control.view.pin,
        blocked: control.blocked,
        setPin: control.setPin,
        say: control.say ?? say,
      }
    : undefined;
  return (
    <MachineChipView
      trigger="row"
      machine={machine}
      localName={localName}
      place={place && (!place.move?.session || place.move.session === session) ? place : undefined}
      offloads={offloads}
      offloadReasons={offloadReasons}
      targets={moveTargetsForCloudRelease(moveTargets, machine.kind, cloudOn)}
      actions={actions}
      choices={choices}
      chooser={chooser}
    />
  );
}
