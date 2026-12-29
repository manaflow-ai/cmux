// Session Info's machine row: the top-right 1-click bidirectional machine dropdown (`Move to Cloud` /
// `Move to Local`), reusing the existing `pane.tabState` (`place`, `moves`, `moveReasons`, `moveTargets`),
// Cloud v2 bridge moves, and `pane.moveToMachine` RPCs.
import { useCallback, useEffect, useMemo, useState } from "react";
import { callNative } from "../callNative";
import { offloadReasonsOf } from "../environments";
import { useAutoCloudLab } from "../chatDisplay";
import { useCloudV2Place, type CloudV2Chat } from "../cloudV2Place";
import { setHeaderState, useHeaderState } from "../header/headerState";
import type { SessionInfoCloudControl } from "../hybrid/SessionInfoCloud";
import { MachineChipView, type MachineChooserLook } from "./MachineChip";
import { machineChipActions } from "./machineChipActions";
import {
  reconcilePendingMachineMove,
  syntheticMovingPlace,
  type MachineChipWhere,
  type PendingMachineMove,
} from "./machineChipModel";
import { offloadsOf, sessionMachineMoves, useSessionMoveAttempt } from "./sessionMachineMoves";

export function MachineRowMenu({
  session,
  visible,
  machine,
  localName,
  control,
  ownCloudV2,
  say,
  chooser,
}: {
  session: string;
  visible: boolean;
  machine: MachineChipWhere;
  localName?: string | undefined;
  /// The chat's place controls and plan gate (useSessionInfoCloud).
  control?: SessionInfoCloudControl | undefined;
  /// Whether this chat is on the Cloud v2 bridge and its moved metadata, so non-bridge remote chats never read as local.
  ownCloudV2?: CloudV2Chat | undefined;
  say?: ((text: string) => void) | undefined;
  /// Gallery-only chooser look.
  chooser?: MachineChooserLook | undefined;
}) {
  const header = useHeaderState();
  const { moves, moveReasons, moveTargets } = header;
  const [pending, setPending] = useState<PendingMachineMove | undefined>();
  const [inlineError, setInlineError] = useState<{ session: string; message: string } | undefined>();
  // Cloud v2 (cloudV2Place.ts): shared remote guard ensures non-bridge remote/Cloud/SSH chats keep header.place.
  const ownChat: CloudV2Chat | undefined = ownCloudV2?.onBridge
    ? ownCloudV2
    : machine.kind !== "local"
      ? { onBridge: false, remote: true }
      : undefined;
  const place = useCloudV2Place(header.place, session, useAutoCloudLab(), ownChat);
  const sessionPlace = place && (!place.move?.session || place.move.session === session) ? place : undefined;
  const activePending = reconcilePendingMachineMove(pending, session, machine, sessionPlace);
  const beginAttempt = useSessionMoveAttempt(Boolean(activePending));
  useEffect(() => {
    if (pending !== activePending) setPending(activePending);
  }, [pending, activePending]);
  const effectivePlace =
    activePending && sessionPlace?.move?.state !== "moving"
      ? syntheticMovingPlace(sessionPlace, session, activePending.direction, activePending.startedMs, machine)
      : sessionPlace;
  const offloads = useMemo(() => offloadsOf(moves), [moves]);
  const offloadReasons = useMemo(() => offloadReasonsOf(offloads, moveReasons), [offloads, moveReasons]);
  const effectiveSay = control?.say ?? say;
  const machineKind = machine.kind;
  const machineNameValue = machine.name;
  const actions = useMemo(() => {
    const moveActions = sessionMachineMoves(session, effectiveSay, callNative, {
      onStart: (direction) => {
        setInlineError(undefined);
        setPending({
          session,
          direction,
          startedMs: Date.now(),
          fromKind: machineKind,
          fromName: machineNameValue,
          sawHostMoving: false,
          priorMove: sessionPlace?.move,
          priorFailed: sessionPlace?.status?.phase === "move_failed",
        });
        return beginAttempt();
      },
      onSettled: () => setPending((current) => (current?.session === session ? undefined : current)),
      onError: (message) => setInlineError({ session, message }),
    });
    return machineChipActions(session, moveActions.move, moveActions.moveTo, effectiveSay);
  }, [session, effectiveSay, machineKind, machineNameValue, sessionPlace, beginAttempt]);
  const onRefresh = useCallback(() => {
    void callNative("pane.tabState", { refresh: true })
      .then(setHeaderState)
      .catch(() => undefined);
  }, []);
  const choices = control?.modes?.length
    ? {
        modes: control.modes,
        pin: control.view.pin,
        blocked: control.blocked,
        setPin: (pin: Parameters<typeof control.setPin>[0]) => {
          setInlineError(undefined);
          control.setPin(pin);
        },
        say: effectiveSay,
      }
    : undefined;
  if (!visible) return null;
  return (
    <MachineChipView
      trigger="row"
      machine={machine}
      localName={localName}
      place={effectivePlace}
      onRefresh={onRefresh}
      offloads={offloads}
      offloadReasons={offloadReasons}
      targets={moveTargets}
      actions={actions}
      choices={choices}
      chooser={chooser}
      moveError={inlineError?.session === session ? inlineError.message : undefined}
    />
  );
}
