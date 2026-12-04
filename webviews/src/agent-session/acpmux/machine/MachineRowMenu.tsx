// Session Info's machine row: the composer machine chip's own menu (MachineChip.tsx `MachineChipView`), opened from
// the row (Leo, 2026-12-01: "the device name section can be like either context menu where it's like the bottom center
// composer thing"). A menu, not a toggle: a move has more than two places to go (each device by name), takes time and
// can fail, which a switch cannot show. It reads the same state the chip reads (`pane.tabState`'s `place`, `moves`,
// `moveTargets`) and runs the same app actions; no state of its own.
import { useMemo } from "react";
import { offloadReasonsOf } from "../environments";
import { useChatStartMode, withHybridGate } from "../hybrid/chatStartMode";
import { useT } from "../i18n";
import { useHeaderState } from "../header/headerState";
import type { SessionInfoCloudControl } from "../hybrid/SessionInfoCloud";
import { MachineChipView } from "./MachineChip";
import { machineChipActions } from "./machineChipActions";
import type { MachineChipWhere } from "./machineChipModel";
import { offloadsOf, sessionMachineMoves } from "./sessionMachineMoves";

export function MachineRowMenu({
  session,
  machine,
  localName,
  control,
  say,
}: {
  session: string;
  machine: MachineChipWhere;
  localName?: string | undefined;
  /// The chat's place choices and the plan's gate (useSessionInfoCloud), at the menu's foot.
  control?: SessionInfoCloudControl | undefined;
  say?: ((text: string) => void) | undefined;
}) {
  const { place, moves, moveReasons, moveTargets } = useHeaderState();
  const offloads = useMemo(() => offloadsOf(moves), [moves]);
  const t = useT();
  // A This Mac chat's Move to Cloud says Hybrid chats only, as the composer's chip does (hybrid/chatStartMode.ts).
  const startMode = useChatStartMode(session);
  const offloadReasons = useMemo(
    () => withHybridGate(offloadReasonsOf(offloads, moveReasons), startMode, t),
    [offloads, moveReasons, startMode, t],
  );
  const actions = useMemo(() => {
    const moves = sessionMachineMoves(session, say);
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
      targets={moveTargets}
      actions={actions}
      choices={choices}
      startMode={startMode}
    />
  );
}
