// Session Info's machine row: the top-right 1-click bidirectional machine dropdown (`Move to Cloud` /
// `Move to Local`), reusing the existing `pane.tabState` (`place`, `moves`, `moveReasons`, `moveTargets`),
// Cloud v2 bridge moves, and `pane.moveToMachine` RPCs.
import { useMemo, useCallback, useState } from "react";
import { callNative } from "../callNative";
import { offloadReasonsOf } from "../environments";
import { useAutoCloudLab } from "../chatDisplay";
import { useCloudV2Place, type CloudV2Chat } from "../cloudV2Place";
import { setHeaderState, useHeaderState } from "../header/headerState";
import type { SessionInfoCloudControl } from "../hybrid/SessionInfoCloud";
import type { MoveView, PlaceState } from "../place/placeModel";
import { MachineChipView, type MachineChooserLook } from "./MachineChip";
import { machineChipActions } from "./machineChipActions";
import type { MachineChipWhere } from "./machineChipModel";
import { offloadsOf, sessionMachineMoves } from "./sessionMachineMoves";

function syntheticMovingPlace(
  base: PlaceState | undefined,
  session: string,
  direction: "toCloud" | "toLocal",
  startedMs: number,
  machine: MachineChipWhere,
): PlaceState {
  const move: MoveView = {
    session,
    direction,
    trigger: "person",
    from: machine.name ?? "",
    to: "",
    state: "moving",
    step: "sync",
    stepIndex: 3,
    stepCount: 8,
    startedMs,
    elapsedMs: 0,
    budgetMs: 0,
    overBudget: false,
    canCancel: false,
    finishing: false,
    runsAt: direction === "toCloud" ? "local" : "cloud",
    carries: [],
    interruptsTurn: false,
    canRetry: false,
  };
  return {
    mode: base?.mode ?? (machine.kind === "cloud" ? "cloud" : "local"),
    at: base?.at ?? (machine.kind === "cloud" ? "cloud" : "local"),
    ...(base?.cloudName ? { cloudName: base.cloudName } : {}),
    ...(base?.modes ? { modes: base.modes } : {}),
    ...(base?.blocked ? { blocked: base.blocked } : {}),
    move,
  };
}

export function MachineRowMenu({
  session,
  machine,
  localName,
  control,
  ownCloudV2,
  say,
  chooser,
}: {
  session: string;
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
  const [pending, setPending] = useState<
    { session: string; direction: "toCloud" | "toLocal"; startedMs: number } | undefined
  >();
  const [inlineError, setInlineError] = useState<{ session: string; message: string } | undefined>();
  // Cloud v2 (cloudV2Place.ts): applies to local chats and Cloud v2 bridge chats; non-bridge remote/cloud chats keep header.place.
  const v2Place = useCloudV2Place(header.place, session, useAutoCloudLab(), ownCloudV2);
  const place = machine.kind === "local" || ownCloudV2?.onBridge ? v2Place : header.place;
  const sessionPlace = place && (!place.move?.session || place.move.session === session) ? place : undefined;
  const activePending = pending?.session === session ? pending : undefined;
  const effectivePlace =
    activePending && sessionPlace?.move?.state !== "moving"
      ? syntheticMovingPlace(sessionPlace, session, activePending.direction, activePending.startedMs, machine)
      : sessionPlace;
  const offloads = useMemo(() => offloadsOf(moves), [moves]);
  const offloadReasons = useMemo(() => offloadReasonsOf(offloads, moveReasons), [offloads, moveReasons]);
  const effectiveSay = control?.say ?? say;
  const actions = useMemo(() => {
    const moveActions = sessionMachineMoves(session, effectiveSay, callNative, {
      onStart: (direction) => {
        setInlineError(undefined);
        setPending({ session, direction, startedMs: Date.now() });
      },
      onSettled: () => setPending((current) => (current?.session === session ? undefined : current)),
      onError: (message) => setInlineError({ session, message }),
    });
    return machineChipActions(session, moveActions.move, moveActions.moveTo, effectiveSay);
  }, [session, effectiveSay]);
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
